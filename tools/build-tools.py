#!/usr/bin/env python3
"""tools/build-tools.py —— tools 层的打包器（ADR-035）：.deb 目录 → tools-<ver>.tar.gz + tools.json。

层里装的是 Ubuntu 24.04（noble）arm64 的 .deb —— 不是自包含的二进制树：
    debs/*.deb        apt --no-install-recommends 解出的完整依赖闭包（版本钉死）
    packages.json     每个包的 包名 / 版本 / 架构 / sha256 / 大小（给人看；--verify 时逐个对账）
    install.sh        tools/tools-install.sh 的原样拷贝（起容器时在容器里跑）
    tools.meta.json   由 build-payload.py 写：schema / layer / version / distro / components

用法:
    python3 tools/build-tools.py --debs DIR --version 1.0.0 [--expected FILE] [--out build]
    python3 tools/build-tools.py --verify build/tools-1.0.0.tar.gz --manifest build/tools.json
    python3 tools/build-tools.py --selftest

--expected 是 `apt-get install --print-uris` 的输出（tools/fetch-tools-debs.sh 顺手存下来的）：
每行 'URI' 文件名 大小 … SHA256:哈希。拿它对每个 .deb 的 sha256，才算与 apt 的签名索引对过账；
不给 --expected 就只认目录里的文件（自己下载的也行，但没和索引对账）。

为什么不自己下载：取包要在 Ubuntu 24.04 arm64 的环境里以 root 跑 apt（容器里或烘焙机上），
见 tools/fetch-tools-debs.sh。本脚本只做「校验 + 确定性打包」：不联网、不需要 root、不依赖 dpkg-deb
（.deb 的 control 用纯 Python 读：ar + tarfile）。
"""

import argparse
import gzip
import hashlib
import importlib.util
import io
import json
import os
import shutil
import sys
import tarfile
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)

# 确定性打包与校验的唯一实现（与其余四层共用同一份 tar 逻辑）。文件名带连字符，不能直接 import。
_SPEC = importlib.util.spec_from_file_location("build_payload", os.path.join(HERE, "build-payload.py"))
build_payload = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(build_payload)

DISTRO = {"name": "ubuntu", "release": "noble", "version": "24.04", "libc": "glibc"}
ARCH = "arm64"
# 用户 2026-12-21 定的工具集：五个基础（git ssh curl pip adb）+ 五个小的（unzip zip xz jq file）。
# 层里必须都有 —— 缺一个就是「层与清单说的不是一回事」，构建器直接拒绝。
REQUIRED = ("git", "curl", "openssh-client", "python3-pip", "python3-venv", "adb",
            "unzip", "zip", "xz-utils", "jq", "file")
INSTALLER = os.path.join(HERE, "tools-install.sh")
AR_MAGIC = b"!<arch>\n"


class BuildError(Exception):
    """构建被拒绝（main 里转成退出码 2）。"""


def die(msg):
    raise BuildError(msg)


# ---------- 读 .deb 的 control（纯 Python） ----------

def ar_members(data):
    """ar 归档的成员：(.deb 就是 ar：debian-binary / control.tar.* / data.tar.*)。"""
    if not data.startswith(AR_MAGIC):
        raise ValueError("不是 ar 归档（开头不是 !<arch>）")
    pos = len(AR_MAGIC)
    n = len(data)
    while pos + 60 <= n:
        header = data[pos:pos + 60]
        if header[58:60] != b"`\n":
            raise ValueError("ar 成员头没有结尾标记")
        name = header[0:16].decode("ascii", "replace").strip().rstrip("/")
        try:
            size = int(header[48:58].decode("ascii").strip())
        except ValueError:
            raise ValueError("ar 成员头里的长度不是数字")
        start = pos + 60
        end = start + size
        if end > n:
            raise ValueError("ar 成员被截断")
        yield name, data[start:end]
        pos = end + (size % 2)          # 成员按偶数字节对齐


def parse_control(text):
    """Debian control 的第一个段落 → {字段: 值}（只取第一段，空行之后的不管）。"""
    fields = {}
    key = None
    for line in text.splitlines():
        if not line.strip():
            break
        if line[0] in " \t":
            if key:
                fields[key] += "\n" + line.strip()
            continue
        if ":" not in line:
            continue
        key, value = line.split(":", 1)
        key = key.strip()
        fields[key] = value.strip()
    return fields


def read_control(path):
    """读 .deb 的 control 字段。zstd 压缩的 control.tar 需要 Python ≥ 3.14（tarfile 原生支持）。"""
    with open(path, "rb") as fh:
        data = fh.read()
    ctrl = None
    for name, blob in ar_members(data):
        if name.startswith("control.tar"):
            ctrl = (name, blob)
            break
    if ctrl is None:
        raise ValueError("里面没有 control.tar.*")
    name, blob = ctrl
    try:
        with tarfile.open(fileobj=io.BytesIO(blob), mode="r:*") as tar:
            member = None
            for m in tar.getmembers():
                if m.name.lstrip("./") == "control":
                    member = m
                    break
            if member is None:
                raise ValueError("control.tar 里没有 control")
            text = tar.extractfile(member).read().decode("utf-8", "replace")
    except tarfile.ReadError as exc:
        hint = "（zstd 需要 Python ≥ 3.14）" if name.endswith(".zst") else ""
        raise ValueError("解不开 %s%s：%s" % (name, hint, exc))
    return parse_control(text)


# ---------- 与 apt 的索引对账 ----------

def parse_expected(path):
    """`apt-get install --print-uris` 的输出 → {文件名: (大小, sha256)}。

    每行：'URI' 文件名 大小 [MD5Sum:…] [SHA1:…] SHA256:… [SHA512:…] —— 不同 apt 版本带的哈希个数不同，
    认 SHA256 那个；一行里没有 SHA256 就拒绝（不许拿别的哈希充数）。
    """
    want = {}
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line.startswith("'"):
                continue                    # apt 的说明行 / 警告行
            parts = line.split()
            if len(parts) < 4:
                continue
            name = parts[1]
            try:
                size = int(parts[2])
            except ValueError:
                continue
            sha = ""
            for tok in parts[3:]:
                if tok.startswith("SHA256:"):
                    sha = tok.split(":", 1)[1].lower()
            if not sha:
                die("--expected 里 %s 这一行没有 SHA256（apt 的输出格式变了？）" % name)
            if name in want:
                die("--expected 里 %s 出现了两次" % name)
            want[name] = (size, sha)
    if not want:
        die("--expected 里没有可用的行（不是 apt-get --print-uris 的输出？）")
    return want


# ---------- 打包 ----------

def build(debs_dir, version, out_dir, expected_path=None):
    if not os.path.isdir(debs_dir):
        die("找不到 .deb 目录: " + debs_dir)
    if not version:
        die("必须给 --version（这一层的打包版本，如 1.0.0）")
    if not os.path.isfile(INSTALLER):
        die("找不到安装脚本: " + INSTALLER)
    names = sorted(n for n in os.listdir(debs_dir) if n.endswith(".deb"))
    if not names:
        die("%s 里没有 .deb" % debs_dir)
    want = parse_expected(expected_path) if expected_path else None

    packages = []
    seen = {}
    for name in names:
        path = os.path.join(debs_dir, name)
        try:
            ctrl = read_control(path)
        except ValueError as exc:
            die("%s: %s" % (name, exc))
        pkg = ctrl.get("Package", "")
        ver = ctrl.get("Version", "")
        arch = ctrl.get("Architecture", "")
        if not pkg or not ver or not arch:
            die("%s: control 里缺 Package / Version / Architecture" % name)
        if arch not in (ARCH, "all"):
            die("%s: 架构是 %s，这一层只要 %s（与 all）" % (name, arch, ARCH))
        if pkg in seen:
            die("%s 与 %s 是同一个包 %s（一个包只能有一个版本）" % (seen[pkg], name, pkg))
        seen[pkg] = name
        digest = build_payload.sha256_of(path)
        size = os.path.getsize(path)
        if want is not None:
            if name not in want:
                die("%s 不在 --expected 里（索引里没有它：多出来的包？）" % name)
            wsize, wsha = want[name]
            if wsha != digest or wsize != size:
                die("%s 与索引对不上：索引 %s / %d 字节，实得 %s / %d 字节"
                    % (name, wsha, wsize, digest, size))
        packages.append({"package": pkg, "version": ver, "arch": arch,
                         "file": "debs/" + name, "size": size, "sha256": digest})
    if want is not None:
        missing = sorted(set(want) - set(names))
        if missing:
            die("--expected 里有 %d 个包不在目录里（如 %s）—— 依赖闭包不全" % (len(missing), missing[0]))
    missing_req = [p for p in REQUIRED if p not in seen]
    if missing_req:
        die("层里缺这些包：%s" % ", ".join(missing_req))
    packages.sort(key=lambda p: p["package"])
    version_of = {p["package"]: p["version"] for p in packages}

    stage = tempfile.mkdtemp(prefix="tools-stage.")
    try:
        os.makedirs(os.path.join(stage, "debs"))
        for name in names:
            dst = os.path.join(stage, "debs", name)
            shutil.copyfile(os.path.join(debs_dir, name), dst)
            os.chmod(dst, 0o644)            # 来源可能落在 sdcard 上（权限位不可靠）：钉死，tar 才可复现
        with open(os.path.join(stage, "packages.json"), "w", encoding="utf-8") as fh:
            fh.write(json.dumps({
                "schema": 1,
                "distro": dict(DISTRO, arch=ARCH),
                "requested": list(REQUIRED),
                "packages": packages,
            }, ensure_ascii=False, indent=2) + "\n")
        os.chmod(os.path.join(stage, "packages.json"), 0o644)
        shutil.copyfile(INSTALLER, os.path.join(stage, "install.sh"))
        os.chmod(os.path.join(stage, "install.sh"), 0o755)
        components = {p: version_of[p] for p in REQUIRED}
        tar_path, manifest_path, digest, size = build_payload.build(
            "tools", stage, out_dir, version, components=components)
    finally:
        shutil.rmtree(stage, ignore_errors=True)
    return tar_path, manifest_path, digest, size, len(packages)


def verify(tar_path, manifest_path, quiet=False):
    """先走 build-payload 的通用校验（旁挂清单 sha256 / size / 归档内 meta 对账），再逐个 .deb 对 packages.json。"""
    problems = []
    rc = build_payload.verify(tar_path, manifest_path, quiet=True)
    if rc != 0:
        problems.append("旁挂清单与归档对不上（sha256 / size / meta）")
    try:
        with tarfile.open(tar_path, "r:gz") as tar:
            names = tar.getnames()
            for req in ("packages.json", "install.sh"):
                if req not in names:
                    problems.append("归档里没有 " + req)
            debs = [n for n in names if n.startswith("debs/") and n.endswith(".deb")]
            if not debs:
                problems.append("归档里的 debs/ 是空的")
            if "packages.json" in names:
                pj = json.load(tar.extractfile("packages.json"))
                listed = {}
                for p in pj.get("packages", []):
                    listed[p.get("file")] = p
                for n in debs:
                    if n not in listed:
                        problems.append("%s 不在 packages.json 里" % n)
                for f, p in sorted(listed.items()):
                    if f not in names:
                        problems.append("packages.json 里的 %s 不在归档里" % f)
                        continue
                    blob = tar.extractfile(f).read()
                    if hashlib.sha256(blob).hexdigest() != p.get("sha256"):
                        problems.append("%s 的 sha256 与 packages.json 不符" % f)
                    elif len(blob) != p.get("size"):
                        problems.append("%s 的大小与 packages.json 不符" % f)
                have = {p.get("package") for p in pj.get("packages", [])}
                miss = [p for p in REQUIRED if p not in have]
                if miss:
                    problems.append("packages.json 里缺这些包：%s" % ", ".join(miss))
    except (tarfile.TarError, ValueError, KeyError) as exc:
        problems.append("归档读不了：%s" % exc)
    if problems:
        if not quiet:
            for p in problems:
                print("FAIL " + p, file=sys.stderr)
        return 1
    if not quiet:
        with open(manifest_path, encoding="utf-8") as fh:
            m = json.load(fh)
        print("一致: %s（version=%s sha256=%s… size=%d；%d 个包）"
              % (os.path.basename(tar_path), m.get("version"), m.get("sha256", "")[:12],
                 os.path.getsize(tar_path), len(debs)))
    return 0


# ---------- 自测（不联网、不需要 root、不需要 dpkg） ----------

def _ar_member(name, blob):
    if len(blob) % 2:
        blob += b"\n"
    header = ("%-16s%-12d%-6d%-6d%-8o%-10d`\n" % (name, 0, 0, 0, 0o100644, len(blob))).encode("ascii")
    return header + blob


def make_deb(path, package, version, arch="arm64", ctrl_mode="w:gz"):
    """造一个最小的假 .deb：ar(debian-binary, control.tar.*(control), data.tar.gz(./))。"""
    ctrl = ("Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: test <t@example.invalid>\n"
            "Description: fake deb for the tools layer selftest\n" % (package, version, arch)).encode()
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode=ctrl_mode) as tar:
        info = tarfile.TarInfo("control")
        info.size = len(ctrl)
        info.mode = 0o644
        tar.addfile(info, io.BytesIO(ctrl))
    cbuf = io.BytesIO()
    with tarfile.open(fileobj=cbuf, mode="w:gz") as tar:
        tar.addfile(tarfile.TarInfo("./"))
    with open(path, "wb") as fh:
        fh.write(AR_MAGIC)
        fh.write(_ar_member("debian-binary", b"2.0\n"))
        fh.write(_ar_member("control.tar." + ctrl_mode.split(":")[1], buf.getvalue()))
        fh.write(_ar_member("data.tar.gz", cbuf.getvalue()))
    return path


def _fake_debs(dirpath, extra=(), skip=(), arch="arm64", ctrl_mode="w:gz"):
    os.makedirs(dirpath, exist_ok=True)
    names = []
    for pkg in list(REQUIRED) + list(extra):
        if pkg in skip:
            continue
        a = "all" if pkg in ("adduser",) else arch
        p = make_deb(os.path.join(dirpath, "%s_1.0-1_%s.deb" % (pkg, a)), pkg, "1.0-1", a, ctrl_mode)
        names.append(os.path.basename(p))
    return names


def _write_expected(path, deb_names, deb_dir, sha_override=None):
    with open(path, "w", encoding="utf-8") as fh:
        for n in deb_names:
            full = os.path.join(deb_dir, n)
            sha = build_payload.sha256_of(full)
            if sha_override and n == sha_override[0]:
                sha = sha_override[1]
            fh.write("'http://example.invalid/pool/%s' %s %d MD5Sum:%s SHA256:%s SHA512:%s\n"
                     % (n, n, os.path.getsize(full), "0" * 32, sha, "0" * 128))


def selftest():
    tmp = tempfile.mkdtemp(prefix="tools-selftest.")
    ok = True

    def check(desc, cond, detail=""):
        nonlocal ok
        if cond:
            print("  ok   " + desc)
        else:
            ok = False
            print("  FAIL %s%s" % (desc, ("\n       " + detail) if detail else ""))

    try:
        debs = os.path.join(tmp, "debs")
        names = _fake_debs(debs, extra=("adduser", "libfoo"))
        expected = os.path.join(tmp, "expected.txt")
        _write_expected(expected, names, debs)

        def fresh():
            """每个拒绝用例一张干净的现场：前面的用例会改 .deb / expected。"""
            shutil.rmtree(debs, ignore_errors=True)
            nm = _fake_debs(debs, extra=("adduser", "libfoo"))
            _write_expected(expected, nm, debs)

        def rejected(desc, needle, fn):
            """必须被拒绝，且理由里要有 needle —— 否则「因为别的原因被拒」也会算过。"""
            try:
                fn()
            except BuildError as exc:
                check("%s（%s）" % (desc, exc), needle in str(exc), "理由不对，要 %r" % needle)
                return
            check(desc, False, "没有被拒绝")

        # 1) 两次构建字节相同；校验通过；层里是「包 + 清单 + 安装脚本」
        o1, o2 = os.path.join(tmp, "o1"), os.path.join(tmp, "o2")
        t1, m1, d1, _, n1 = build(debs, "1.0.0", o1, expected)
        t2, _, d2, _, _ = build(debs, "1.0.0", o2, expected)
        check("两次构建 sha256 相同（确定性）", d1 == d2, "%s vs %s" % (d1[:16], d2[:16]))
        check("校验通过", verify(t1, m1, quiet=True) == 0)
        check("包里是 %d 个 .deb（11 个必需 + 2 个依赖）" % len(names), n1 == len(names))
        with tarfile.open(t1, "r:gz") as tar:
            members = set(tar.getnames())
            pj = json.load(tar.extractfile("packages.json"))
            inst = tar.extractfile("install.sh").read()
        check("归档里有 packages.json / install.sh / tools.meta.json / debs/",
              {"packages.json", "install.sh", "tools.meta.json"} <= members
              and any(m.startswith("debs/") for m in members))
        check("install.sh 与仓库里的 tools/tools-install.sh 逐字节相同",
              inst == open(INSTALLER, "rb").read())
        check("packages.json 按包名排序、每个包带 sha256 与大小",
              [p["package"] for p in pj["packages"]] == sorted(p["package"] for p in pj["packages"])
              and all(len(p["sha256"]) == 64 and p["size"] > 0 and p["file"].startswith("debs/")
                      for p in pj["packages"]))
        with open(m1, encoding="utf-8") as fh:
            m = json.load(fh)
        check("旁挂清单：layer=tools、version、distro、components（11 个必需包的版本）",
              m["layer"] == "tools" and m["version"] == "1.0.0"
              and m["distro"]["release"] == "noble" and set(m["components"]) == set(REQUIRED))

        # 2) 篡改：整包多一个字节 → 校验不过
        with open(t1, "ab") as fh:
            fh.write(b"tamper")
        check("整包被篡改 → 校验不过", verify(t1, m1, quiet=True) != 0)

        # 3) 篡改：包里的 .deb 换了、旁挂清单跟着重算（外层对得上）→ packages.json 的逐包对账要拦住
        t3, m3, _, _, _ = build(debs, "1.0.0", os.path.join(tmp, "o3"), expected)
        with tarfile.open(t3, "r:gz") as tar:
            blobs = [(i, tar.extractfile(i).read() if i.isfile() else None) for i in tar.getmembers()]
        t4 = os.path.join(tmp, "o3", "tools-1.0.0-tampered.tar.gz")
        with open(t4, "wb") as fh:
            with gzip.GzipFile(fileobj=fh, mode="wb", compresslevel=9, mtime=0) as gz:
                with tarfile.open(fileobj=gz, mode="w", format=tarfile.GNU_FORMAT) as tar:
                    for info, blob in blobs:
                        if blob is None:           # 目录条目（debs/）
                            tar.addfile(info)
                            continue
                        if info.name.startswith("debs/git_"):
                            blob = blob + b"evil"
                            info.size = len(blob)
                        tar.addfile(info, io.BytesIO(blob))
        with open(m3, encoding="utf-8") as fh:
            m4 = json.load(fh)
        m4["sha256"] = build_payload.sha256_of(t4)
        m4["size"] = os.path.getsize(t4)
        m4_path = os.path.join(tmp, "o3", "tools-tampered.json")
        with open(m4_path, "w", encoding="utf-8") as fh:
            json.dump(m4, fh)
        _err = io.StringIO()
        _old = sys.stderr
        sys.stderr = _err
        try:
            rc4 = verify(t4, m4_path)            # 不 quiet：要看它报的是哪一条
        finally:
            sys.stderr = _old
        check("包里的 .deb 被换（外层哈希也对得上）→ packages.json 的逐包对账拦住",
              rc4 != 0 and "debs/git_" in _err.getvalue() and "packages.json 不符" in _err.getvalue(),
              _err.getvalue())

        # 4) 该拒绝的都要拒绝 —— 每个用例一张干净的现场，并核对拒绝的理由
        bad_arch = os.path.join(tmp, "bad-arch")
        _fake_debs(bad_arch, arch="amd64")
        rejected("架构不是 arm64", "架构是 amd64",
                 lambda: build(bad_arch, "1.0.0", os.path.join(tmp, "x1")))
        miss = os.path.join(tmp, "missing")
        _fake_debs(miss, skip=("git",))
        rejected("缺必需包", "层里缺这些包：git", lambda: build(miss, "1.0.0", os.path.join(tmp, "x2")))

        fresh()
        with open(os.path.join(debs, "git_1.0-1_arm64.deb"), "ab") as fh:
            fh.write(b"x")
        rejected("与 --expected 的索引哈希对不上", "与索引对不上",
                 lambda: build(debs, "1.0.0", os.path.join(tmp, "x3"), expected))

        fresh()
        make_deb(os.path.join(debs, "libbar_9.9_all.deb"), "libbar", "9.9", "all")
        rejected("多出一个索引里没有的包", "不在 --expected 里",
                 lambda: build(debs, "1.0.0", os.path.join(tmp, "x4"), expected))

        fresh()
        os.remove(os.path.join(debs, "libfoo_1.0-1_arm64.deb"))
        rejected("--expected 里有包不在目录里（闭包不全）", "依赖闭包不全",
                 lambda: build(debs, "1.0.0", os.path.join(tmp, "x5"), expected))

        fresh()
        with open(os.path.join(debs, "notdeb_1.0_all.deb"), "wb") as fh:
            fh.write(b"this is not an ar archive\n")
        rejected("假 .deb（不是 ar 归档）", "不是 ar 归档",
                 lambda: build(debs, "1.0.0", os.path.join(tmp, "x6"), expected))

        fresh()
        make_deb(os.path.join(debs, "git_2.0-1_arm64.deb"), "git", "2.0-1", "arm64")
        rejected("同一个包两个版本", "同一个包 git",
                 lambda: build(debs, "1.0.0", os.path.join(tmp, "x7"), expected))

        fresh()
        rejected("没给 --version", "必须给 --version", lambda: build(debs, "", os.path.join(tmp, "x8")))
        rejected("目录里没有 .deb", "找不到 .deb 目录",
                 lambda: build(os.path.join(tmp, "nope"), "1.0.0", os.path.join(tmp, "x9")))
        with open(expected, "w", encoding="utf-8") as fh:
            fh.write("E: 没有可用的行\n")
        rejected("--expected 不是 --print-uris 的输出", "没有可用的行",
                 lambda: build(debs, "1.0.0", os.path.join(tmp, "x10"), expected))

        # 5) control.tar.xz 也认（Ubuntu 24.04 的 .deb 用它）
        xz_debs = os.path.join(tmp, "xz")
        _fake_debs(xz_debs, ctrl_mode="w:xz")
        t5, m5, _, _, n5 = build(xz_debs, "1.0.0", os.path.join(tmp, "o5"))
        check("control.tar.xz 的 .deb 也能读、也能打包", n5 == len(REQUIRED)
              and verify(t5, m5, quiet=True) == 0)

        if ok:
            print("自测通过：确定性构建 + 校验 + 逐包对账 + 篡改检测 + 十种该拒绝的输入")
        return 0 if ok else 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main(argv):
    ap = argparse.ArgumentParser(add_help=True)
    ap.add_argument("--debs", help="放 .deb 的目录")
    ap.add_argument("--version", help="这一层的打包版本（如 1.0.0）")
    ap.add_argument("--expected", help="apt-get install --print-uris 的输出（与索引对账）")
    ap.add_argument("--out", default=os.path.join(ROOT, "build"))
    ap.add_argument("--verify")
    ap.add_argument("--manifest")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args(argv)

    if args.selftest:
        return selftest()
    if args.verify:
        if not args.manifest:
            die("--verify 必须同时给 --manifest")
        return verify(args.verify, args.manifest)
    if not args.debs:
        die("需要 --debs 与 --version（或 --verify / --manifest、--selftest）")
    try:
        tar_path, manifest_path, digest, size, n = build(args.debs, args.version, args.out, args.expected)
    except BuildError as exc:
        print("错误: " + str(exc), file=sys.stderr)
        return 2
    print("写入 %s（%d 字节，%d 个包，sha256 %s…）" % (tar_path, size, n, digest[:12]))
    print("写入 %s" % manifest_path)
    print("layer=tools version=%s" % args.version)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except BuildError as exc:
        print("错误: " + str(exc), file=sys.stderr)
        sys.exit(2)
