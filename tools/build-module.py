#!/usr/bin/env python3
"""打模块 zip：确定性、可自测（ADR-024：模块包 < 1 MB，只装"引导器"）。

模块包不是 payload 包：zip 里只有壳（service.sh / dsh-ctl / lib）+ manifest + 安装钩子。
payload（Node 层 + DSH 层）永远不进 zip，首启由 service.sh bootstrap 负责（ADR-024）。

变体（2026-12-21）：同一个模块 id 的两个互斥产物 —— approval（默认审批）与 fullaccess（默认不审批）。
两个包只差 module.prop 的 updateJson 与 manifest.json 的 runtime.permission_mode；
文件名与更新渠道各带后缀（DSH-Chroot-<version>-fullaccess.zip / update-fullaccess.json）。

用法:
    python3 tools/build-module.py            # 生成 build/ 下两个变体的 zip
    python3 tools/build-module.py --variant fullaccess   # 只打一个变体（approval / fullaccess）
    python3 tools/build-module.py --check    # 与磁盘上的包逐字节比对（CI 用），漂移 exit 1
    python3 tools/build-module.py --selftest # 布局 / 权限 / 占位符 / 安装模拟 / 降级拒绝 / 换版拒绝 / 确定性

前置：先跑 python3 tools/gen-version.py（发布模式；需要 build/module.prop 与 build/manifest.json）。

退出码: 0 成功；1 漂移（--check）或自测失败；2 输入不合规
"""

import hashlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)

from variants import VARIANTS  # noqa: E402  变体表，与 gen-version.py 共用

BUILD = os.path.join(ROOT, "build")
TPL = os.path.join(ROOT, "baseline", "module")
LEDGER = os.path.join(ROOT, "baseline", "bake-ledger.json")
UPDATE_JSON = os.path.join(ROOT, "update.json")

FIXED_DT = (1980, 1, 1, 0, 0, 0)      # 固定时间戳 -> 同样输入永远同一个 sha256
MAX_BYTES = 1024 * 1024               # ADR-024：模块包 < 1 MB

# (包内路径, 源文件, 权限)；module.prop / manifest.json 的源按变体替换（见 entries_for）
ENTRIES = [
    ("module.prop", None, 0o644),
    ("manifest.json", None, 0o644),
    ("service.sh", os.path.join(TPL, "service.sh"), 0o755),
    ("uninstall.sh", os.path.join(TPL, "uninstall.sh"), 0o755),
    ("customize.sh", os.path.join(TPL, "customize.sh"), 0o755),
    ("META-INF/com/google/android/update-binary", os.path.join(TPL, "update-binary"), 0o755),
    ("META-INF/com/google/android/updater-script", os.path.join(TPL, "updater-script"), 0o644),
    ("bin/service.sh", os.path.join(ROOT, "service.sh"), 0o755),
    ("bin/dsh-ctl", os.path.join(ROOT, "dsh-ctl"), 0o755),
    ("bin/chroot-distro", os.path.join(ROOT, "vendor", "chroot-distro", "chroot-distro"), 0o755),
    ("lib/semver-gate.sh", os.path.join(ROOT, "lib", "semver-gate.sh"), 0o644),
    ("lib/errors.sh", os.path.join(ROOT, "lib", "errors.sh"), 0o644),
    ("licenses/chroot-distro/LICENSE", os.path.join(ROOT, "vendor", "chroot-distro", "LICENSE"), 0o644),
    ("licenses/chroot-distro/SOURCE.json", os.path.join(ROOT, "vendor", "chroot-distro", "SOURCE.json"), 0o644),
    # Root 管理器的 WebUI（KernelSU：模块目录里有 webroot/index.html 就显示 WebUI 按钮）。单文件，见 docs/webui.md
    ("webroot/index.html", os.path.join(ROOT, "webroot", "index.html"), 0o644),
]

EXECUTABLES = [arc for arc, _, mode in ENTRIES if mode == 0o755]


def die(msg):
    print("错误: " + msg, file=sys.stderr)
    sys.exit(2)


def read_text(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def read_json(path):
    with open(path, encoding="utf-8") as fh:
        return json.load(fh)


def read_prop(path):
    data = {}
    for line in read_text(path).splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        data[key.strip()] = value.strip()
    return data


def ledger_baked():
    data = read_json(LEDGER)
    bakes = data.get("bakes") or []
    if not bakes:
        die("烘焙台账 bakes 为空")
    return bakes[-1].get("baked")


def variant_paths(variant):
    """变体的三个路径：module.prop、manifest.json（生成物）与它的更新渠道 json。"""
    out = BUILD if not variant["suffix"] else os.path.join(BUILD, variant["key"])
    stem, ext = os.path.splitext(UPDATE_JSON)
    return (os.path.join(out, "module.prop"), os.path.join(out, "manifest.json"), stem + variant["suffix"] + ext)


def entries_for(variant):
    prop, manifest, _ = variant_paths(variant)
    out = []
    for arc, src, mode in ENTRIES:
        if arc == "module.prop":
            src = prop
        elif arc == "manifest.json":
            src = manifest
        out.append((arc, src, mode))
    return out


def target_name(version, variant):
    """资产名不另立真源：从该变体 update json 的 zipUrl 反推，既省一个字段也防止两处漂移。"""
    update = variant_paths(variant)[2]
    if not os.path.exists(update):
        die("找不到 " + os.path.relpath(update, ROOT))
    data = read_json(update)
    base = str(data.get("zipUrl", "")).rsplit("/", 1)[-1]
    if not base.endswith("-" + version + variant["suffix"] + ".zip"):
        die(os.path.basename(update) + " 的 zipUrl 文件名（" + base + "）与 version（" + version
            + "）加变体后缀（'" + variant["suffix"] + "'）对不上")
    if str(data.get("version")) != version:
        die(os.path.basename(update) + " 的 version(" + str(data.get("version")) + ") 与 module.prop（" + version + "）不一致")
    return base


def build(variant):
    entries = entries_for(variant)
    for path in [src for _, src, _ in entries]:
        if not os.path.exists(path):
            die("缺少文件: " + os.path.relpath(path, ROOT) + "（先跑 tools/gen-version.py）")

    prop = read_prop(variant_paths(variant)[0])
    for key in ("id", "name", "version", "versionCode"):
        if not prop.get(key):
            die("module.prop 缺字段: " + key)
    version = prop["version"]

    manifest = read_json(variant_paths(variant)[1])
    if str(manifest.get("module", {}).get("version")) != version:
        die("manifest.module.version 与 module.prop 的 version 不一致")
    baked = ledger_baked()
    if manifest.get("baked") != baked:
        die("manifest.baked(" + str(manifest.get("baked")) + ") 与烘焙台账最后一条（" + str(baked) + "）不一致")

    # pitfalls A23：包根一旦出现 install.sh，Magisk/KernelSU 会判成 legacy 模块，只解压几个文件
    if any(arc == "install.sh" for arc, _, _ in entries):
        die("包根不能有 install.sh：安装器会把它判成 legacy 模块（docs/pitfalls.md A23）")

    files = []
    total = 0
    for arc, src, mode in entries:
        raw = open(src, "rb").read()
        if b"@@{" in raw:
            die(arc + " 里还有未展开的 @@{...} 占位符（入口脚本曾因此真机报 parameter not set）")
        total += len(raw)
        files.append((arc, raw, mode))
    if total > MAX_BYTES:
        die("模块包解压后 " + str(total) + " 字节，超过 1 MB（ADR-024 只装引导器）")

    files.sort(key=lambda item: item[0])
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        for arc, raw, mode in files:
            info = zipfile.ZipInfo(arc, FIXED_DT)
            info.create_system = 3
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = (0o100000 | mode) << 16
            zf.writestr(info, raw)
    return target_name(version, variant), buf.getvalue(), total


def selected_variants(argv):
    if "--variant" not in argv:
        return list(VARIANTS)
    i = argv.index("--variant")
    keys = " / ".join(v["key"] for v in VARIANTS)
    if i + 1 >= len(argv):
        die("--variant 后面要跟变体名: " + keys)
    for v in VARIANTS:
        if v["key"] == argv[i + 1]:
            return [v]
    die("未知变体: " + argv[i + 1] + "（可选: " + keys + "）")


def main(argv):
    if "--selftest" in argv:
        return selftest()

    rc = 0
    for variant in selected_variants(argv):
        name, data, raw_total = build(variant)
        out = os.path.join(BUILD, name)
        digest = hashlib.sha256(data).hexdigest()

        if "--check" in argv:
            old = b""
            if os.path.exists(out):
                old = open(out, "rb").read()
            if old != data:
                print("漂移: " + os.path.relpath(out, ROOT) + " 与当前源码不一致，请重新打包", file=sys.stderr)
                rc = 1
            else:
                print("一致: " + os.path.relpath(out, ROOT) + "（" + str(len(data)) + " 字节，sha256 " + digest[:12] + "…）")
            continue

        with open(out, "wb") as fh:
            fh.write(data)
        print("写入 " + os.path.relpath(out, ROOT) + "（" + str(len(data)) + " 字节）")
        print("sha256 " + digest)
        print("条目 " + str(len(ENTRIES)) + " 个 · 解压后 " + str(raw_total) + " 字节（上限 " + str(MAX_BYTES) + "）")
        if "REPLACE_ME" in read_text(variant_paths(variant)[1]):
            print("注意: manifest.layers 还是 REPLACE_ME —— 这是开发包；payload 打好后要用真实哈希重打。", file=sys.stderr)
    return rc


def extract_with_modes(zpath, dest):
    """按真实安装器的方式解包：有 unzip 就用它（会恢复 Unix 权限），否则手动补。"""
    unzip = shutil.which("unzip")
    if unzip:
        subprocess.run([unzip, "-q", "-o", zpath, "-d", dest], check=True)
        return
    with zipfile.ZipFile(zpath) as zf:
        for info in zf.infolist():
            target = os.path.join(dest, info.filename)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with open(target, "wb") as fh:
                fh.write(zf.read(info))
            mode = (info.external_attr >> 16) & 0o777
            if mode:
                os.chmod(target, mode)


def install_env(mod, droot, mdir):
    env = dict(os.environ)
    env.update({
        "MODPATH": mod,
        "DSH_ROOT": droot,
        "DSH_MODULES_DIR": mdir,
        "DSH_PATH_OVERRIDE": os.environ.get("PATH", "/usr/bin:/bin"),
    })
    return env


def run_customize(mod, droot, mdir):
    sh = shutil.which("sh") or "/bin/sh"
    return subprocess.run([sh, os.path.join(mod, "customize.sh")], env=install_env(mod, droot, mdir),
                          capture_output=True, text=True)


def write_installed(mdir, module_id, version_code=None, update_json=None):
    """伪造一个「已装模块」：安装器眼里它就在 DSH_MODULES_DIR/<id>/module.prop。"""
    fake = os.path.join(mdir, module_id)
    os.makedirs(fake, exist_ok=True)
    lines = ["id=" + module_id]
    if version_code is not None:
        lines.append("versionCode=" + str(version_code))
    if update_json is not None:
        lines.append("updateJson=" + update_json)
    with open(os.path.join(fake, "module.prop"), "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + "\n")


def selftest():
    builds = {}
    fails = []
    stats = {"ok": 0, "fail": 0}

    def chk(desc, cond, extra=""):
        print(("ok   " if cond else "FAIL ") + desc + ((" -- " + extra) if (extra and not cond) else ""))
        if cond:
            stats["ok"] += 1
        else:
            stats["fail"] += 1
            fails.append(desc)

    for variant in VARIANTS:
        name, data, _ = build(variant)
        builds[variant["key"]] = (name, data)
        tag = "[" + variant["key"] + "] "

        chk(tag + "模块包 < 1 MB", len(data) < MAX_BYTES, str(len(data)))
        chk(tag + "文件名来自 update json", name.endswith(variant["suffix"] + ".zip") and "DSH-Chroot" in name, name)

        required = {arc for arc, _, _ in ENTRIES}
        with zipfile.ZipFile(io.BytesIO(data)) as zf:
            names = set(zf.namelist())
            missing = sorted(required - names)
            chk(tag + "必需条目齐全", not missing, ", ".join(missing))
            chk(tag + "包根没有 install.sh（legacy 陷阱 A23）", "install.sh" not in names)
            webroot = sorted(n for n in names if n.startswith("webroot/"))
            chk(tag + "webroot 下只有 index.html（页面是单文件）", webroot == ["webroot/index.html"], ", ".join(webroot))
            chk(tag + "webroot/index.html 权限 644",
                ((zf.getinfo("webroot/index.html").external_attr >> 16) & 0o777) == 0o644)
            bad_modes = []
            for arc in EXECUTABLES:
                info = zf.getinfo(arc)
                if ((info.external_attr >> 16) & 0o777) != 0o755:
                    bad_modes.append(arc)
            chk(tag + "可执行位 = 755", not bad_modes, ", ".join(bad_modes))
            leftovers = [n for n in sorted(names) if b"@@{" in zf.read(n)]
            chk(tag + "没有未展开的 @@{...}", not leftovers, ", ".join(leftovers))
            prop_line = zf.read("module.prop").decode("utf-8")
            chk(tag + "module.prop 带 updateJson", "updateJson=https://" in prop_line)
            chk(tag + "module.prop 的 updateJson 指向本变体的渠道",
                ("update" + variant["suffix"] + ".json") in prop_line, prop_line)
            manifest = json.loads(zf.read("manifest.json").decode("utf-8"))
            chk(tag + "manifest 的 runtime.permission_mode = " + variant["permission_mode"],
                manifest.get("runtime", {}).get("permission_mode") == variant["permission_mode"],
                json.dumps(manifest.get("runtime", {}), ensure_ascii=False))

        tmp = tempfile.mkdtemp(prefix="dsh-module-")
        try:
            zpath = os.path.join(tmp, name)
            with open(zpath, "wb") as fh:
                fh.write(data)
            mod = os.path.join(tmp, "mod")
            extract_with_modes(zpath, mod)
            chk(tag + "解包后 bin/service.sh 可执行",
                (os.stat(os.path.join(mod, "bin", "service.sh")).st_mode & 0o777) == 0o755)

            droot = os.path.join(tmp, "dsh")
            mdir = os.path.join(tmp, "modules")
            os.makedirs(mdir)
            env = install_env(mod, droot, mdir)
            r = run_customize(mod, droot, mdir)
            chk(tag + "安装模拟：customize.sh rc=0", r.returncode == 0,
                (r.stdout + r.stderr).strip()[:200])
            for rel in ("service.sh", "dsh-ctl", "manifest.json", "lib/semver-gate.sh",
                        "lib/errors.sh", "bin/chroot-distro", "licenses/chroot-distro/LICENSE"):
                chk(tag + "安装后存在 " + rel, os.path.exists(os.path.join(droot, rel)))

            r = subprocess.run([shutil.which("sh") or "/bin/sh", os.path.join(droot, "service.sh"), "status"], env=env,
                               capture_output=True, text=True)
            chk(tag + "安装后 status rc=0", r.returncode == 0, (r.stdout + r.stderr).strip()[:200])
            chk(tag + "status 报 node missing", "node      : missing" in r.stdout)
            chk(tag + "闸门识别空层（deny invalid-installed）",
                "deny (invalid-installed)" in r.stdout, r.stdout.strip()[:300])

            # 包必须自带 errors 表：否则真机上 diag 只会 rc=2 说“判不了”
            r = subprocess.run([shutil.which("sh") or "/bin/sh", os.path.join(droot, "service.sh"), "diag"], env=env,
                               capture_output=True, text=True)
            chk(tag + "安装后 diag 能判读（errors 表随包）",
                r.returncode == 1 and "SIG-MISSING" in r.stdout, r.stdout.strip()[:200])

            env_no_seam = dict(env)
            env_no_seam.pop("DSH_PATH_OVERRIDE", None)
            r = subprocess.run([shutil.which("sh") or "/bin/sh", os.path.join(droot, "service.sh"), "help"], env=env_no_seam,
                               capture_output=True, text=True)
            chk(tag + "help 不依赖 DSH_PATH_OVERRIDE",
                r.returncode == 0 and "DSH_SERVICE_HELP" in r.stdout, (r.stdout + r.stderr)[:200])

            prop = read_prop(variant_paths(variant)[0])
            write_installed(mdir, prop["id"], version_code=999999)
            r = run_customize(mod, droot, mdir)
            chk(tag + "拒绝降级：旧 versionCode 更高时必须失败",
                r.returncode != 0 and "拒绝降级" in (r.stdout + r.stderr),
                (r.stdout + r.stderr).strip()[:200])
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

        _, data2, _ = build(variant)
        chk(tag + "确定性：两次构建字节相同", data == data2)
        chk(tag + "sha256 可复现", hashlib.sha256(data).hexdigest() == hashlib.sha256(data2).hexdigest())

    # ---- 两个变体之间 ----
    a_name, a_data = builds["approval"]
    f_name, f_data = builds["fullaccess"]
    with zipfile.ZipFile(io.BytesIO(a_data)) as za, zipfile.ZipFile(io.BytesIO(f_data)) as zf:
        diff = sorted(n for n in za.namelist() if za.read(n) != zf.read(n))
        chk("两个变体的包只有 module.prop 与 manifest.json 不同", diff == ["manifest.json", "module.prop"], ", ".join(diff))
    chk("两个变体的包名只差后缀", f_name == a_name[:-len(".zip")] + "-fullaccess.zip", a_name + " / " + f_name)

    tmp = tempfile.mkdtemp(prefix="dsh-module-switch-")
    try:
        droot = os.path.join(tmp, "dsh")
        mdir = os.path.join(tmp, "modules")
        os.makedirs(mdir)
        mods = {}
        for key, (name, data) in builds.items():
            zpath = os.path.join(tmp, name)
            with open(zpath, "wb") as fh:
                fh.write(data)
            mod = os.path.join(tmp, "mod-" + key)
            extract_with_modes(zpath, mod)
            mods[key] = mod
        prop = read_prop(os.path.join(mods["approval"], "module.prop"))
        vc = int(prop["versionCode"])
        ch_a = read_prop(os.path.join(mods["approval"], "module.prop"))["updateJson"]
        ch_f = read_prop(os.path.join(mods["fullaccess"], "module.prop"))["updateJson"]
        mpath = os.path.join(droot, "manifest.json")

        def mode():
            with open(mpath, encoding="utf-8") as fh:
                return json.load(fh).get("runtime", {}).get("permission_mode")

        def refused(r, word):
            return r.returncode != 0 and word in (r.stdout + r.stderr)

        # 1) 没有已装模块：正常装
        r = run_customize(mods["approval"], droot, mdir)
        chk("换版：没有已装模块时正常安装", r.returncode == 0, (r.stdout + r.stderr).strip()[:200])
        chk("换版：装完 approval，DSH_ROOT 的 manifest 是 workspace-write", mode() == "workspace-write", str(mode()))

        # 2) 已装 approval（同版本号）→ 装 fullaccess：拒绝，DSH_ROOT 不动
        write_installed(mdir, prop["id"], vc, ch_a)
        r = run_customize(mods["fullaccess"], droot, mdir)
        chk("换版：已装 approval 时装 fullaccess 被拒绝", refused(r, "拒绝换版"), (r.stdout + r.stderr).strip()[:200])
        chk("换版：被拒绝后 DSH_ROOT 的 manifest 没动", mode() == "workspace-write", str(mode()))

        # 3) 同渠道、同版本号重装：放行
        r = run_customize(mods["approval"], droot, mdir)
        chk("换版：同渠道同版本号重装放行", r.returncode == 0, (r.stdout + r.stderr).strip()[:200])

        # 4) 已装 fullaccess：装 fullaccess 放行，装 approval 拒绝
        write_installed(mdir, prop["id"], vc, ch_f)
        r = run_customize(mods["fullaccess"], droot, mdir)
        chk("换版：已装 fullaccess 时装 fullaccess 放行", r.returncode == 0, (r.stdout + r.stderr).strip()[:200])
        chk("换版：装完 fullaccess，DSH_ROOT 的 manifest 是 danger-full-access", mode() == "danger-full-access", str(mode()))
        r = run_customize(mods["approval"], droot, mdir)
        chk("换版：已装 fullaccess 时装 approval 被拒绝", refused(r, "拒绝换版"), (r.stdout + r.stderr).strip()[:200])
        chk("换版：被拒绝后 DSH_ROOT 的 manifest 没动", mode() == "danger-full-access", str(mode()))

        # 5) 同渠道但已装版本更高：仍是拒绝降级
        write_installed(mdir, prop["id"], vc + 1, ch_f)
        r = run_customize(mods["fullaccess"], droot, mdir)
        chk("换版：同渠道但已装版本更高 → 仍是拒绝降级", refused(r, "拒绝降级"), (r.stdout + r.stderr).strip()[:200])

        # 6) 很旧的已装模块（没有 updateJson）：无从判断，放行
        write_installed(mdir, prop["id"], vc)
        r = run_customize(mods["approval"], droot, mdir)
        chk("换版：已装模块没有 updateJson 时放行", r.returncode == 0, (r.stdout + r.stderr).strip()[:200])
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    print()
    if fails:
        print("%d/%d 失败" % (stats["fail"], stats["ok"] + stats["fail"]), file=sys.stderr)
        return 1
    print("OK %d/%d 自测通过：布局 / 权限 / 占位符 / 安装模拟 / 降级拒绝 / 换版拒绝 / 确定性"
          % (stats["ok"], stats["ok"]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
