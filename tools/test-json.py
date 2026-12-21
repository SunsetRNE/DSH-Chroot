#!/usr/bin/env python3
"""`status --json` / `diag --json` / `open` 的契约测试（字段见 docs/webui.md §5）。

为什么要有它：模块 WebUI 只认 JSON —— 解析失败就是整页空白，而「多打了一行标记」「少转义一个引号」
这类毛病在文本模式下看不出来。所以这里钉三件事：

  ① stdout 是**纯 JSON**：严格解析（不允许多余的尾巴、重复的键、NaN/Infinity），标记行走 stderr；
  ② 字段与文档一致，缺值是 null 不是空串，任何输出里都不出现 token；
  ③ 与文本输出**交叉核对**：同一现场，JSON 的证据 / 命中 / 签名与文本版逐项对得上
     （文本版一个字都没改，由 tools/test-diag.sh 钉着）。

真机的工具集是 toybox（service.sh 把 PATH 钉成 /system/bin），与 CI 的 GNU 工具行为不一定一致：
2026-12-19 就是它先红的 —— toybox 的 tr 不认八进制转义的范围，`tr -d '\000-\010\013\014\016-\036'`
把 JSON 字符串里的连字符也删了（0.3.0-rc.2 → 0.3.0rc.2），而 CI 的 GNU tr 没这毛病。
所以检测到 /system/bin 是 toybox 时，用**真机工具集**再跑一遍，并比三份输出逐字段一致。

`open` 单独钉：交给浏览器的 URL 里没有任何凭据（docs/webui.md §7.1 方案甲）。

用法: python3 tools/test-json.py        # 依次跑 dash / mksh（没有的跳过，至少要有一个）
"""

import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SVC = os.path.join(ROOT, "service.sh")
CTL = os.path.join(ROOT, "dsh-ctl")

NODE_SHA = "a82dfb83115450b515e9f4f1bc04b47ea1fe770790b465ed373513ec7ce24343"
DSH_SHA = "69acec060bb31aa1a0c083de17772e5d3ad9f8755b0249df7b31c72ec5678fdd"
SSH_SHA = "3333333333333333333333333333333333333333333333333333333333333333"
BRIDGE_SHA = "4444444444444444444444444444444444444444444444444444444444444444"
BRIDGE_PIN = "5555555555555555555555555555555555555555555555555555555555555555"  # 与层里的不一样 → match=false
TOOLS_SHA = "6666666666666666666666666666666666666666666666666666666666666666"
LAYER = "0.3.0-rc.2"
TOKEN = "SECRETTOKEN0123456789"
PORT = 12345
STARTED_AT = "2026-12-19 16:53:01"
INBOX_MTIME = 1795075980

# 公钥注释是自由文本：引号、反斜杠、尖括号、制表符、连续空格、中文都要原样回来
KEY1_B64 = "AAAAC3NzaC1lZDI1NTE5AAAAIabcdefghijklmnopqrstuvwxyz0123456789AB"
KEY1_COMMENT = '"quoted"  two\tspaces \\back<tag> 中文-注释'
KEY2_B64 = ("AAAAB3NzaC1yc2EAAAADAQABAAABgQxyz0123456789abcdefghijklmnopqrstuvwxyz"
            "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcd")
KEY2_COMMENT = "second-key@host-2"
FOREIGN = '/mnt/"q"\\外'

STATUS_KEYS = ["schema", "module", "root", "node", "layer", "manifest", "version", "dsh", "runtime",
               "workspace", "ssh", "bridge", "tools", "layersRw", "foreignMounts", "port", "dshJsonStale",
               "startedAt", "bootstrap", "mode", "active", "layers", "inbox"]
DIAG_KEYS = ["schema", "subject", "evidence", "hits", "signatures", "clean", "note"]
EVIDENCE_KEYS = ["payload", "dev/null", "devpts", "layers", "mounts", "version", "port", "tools"]
MARK_TEXT = {"ok": "✓", "bad": "✗", "na": "-"}


def w(path, text, mode=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)
    if mode is not None:
        os.chmod(path, mode)


def strict_json(text):
    """比 json.loads 严：拒绝重复的键与 NaN/Infinity；调用方另外检查「只有一行」。"""
    def no_dups(pairs):
        keys = [k for k, _ in pairs]
        if len(keys) != len(set(keys)):
            raise ValueError("重复的键: %r" % keys)
        return dict(pairs)

    def no_const(name):
        raise ValueError("非法的常量: " + name)

    return json.loads(text, object_pairs_hook=no_dups, parse_constant=no_const)


def has_token(obj):
    """对象里任何一层都不能有叫 token 的键，值里也不能出现 token 串。"""
    if isinstance(obj, dict):
        return any(k == "token" or has_token(v) for k, v in obj.items())
    if isinstance(obj, list):
        return any(has_token(v) for v in obj)
    return isinstance(obj, str) and TOKEN in obj


def scrub(obj, tmp):
    """跨 shell 比较前：把各自的临时目录路径抹成 <R>（两个 shell 的现场在不同目录里）。"""
    if isinstance(obj, dict):
        return {k: scrub(v, tmp) for k, v in obj.items()}
    if isinstance(obj, list):
        return [scrub(v, tmp) for v in obj]
    if isinstance(obj, str):
        return obj.replace(tmp, "<R>")
    return obj


def fingerprint(root):
    """目录树的内容指纹（路径 + 内容），用来证明只读动词没动过现场。"""
    out = []
    for base, dirs, files in os.walk(root):
        dirs.sort()
        for name in sorted(files):
            path = os.path.join(base, name)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                out.append(rel + " -> " + os.readlink(path))
                continue
            with open(path, "rb") as fh:
                out.append(rel + " " + hashlib.sha256(fh.read()).hexdigest())
    return "\n".join(out)


def parse_text_diag(out):
    """把文本版 diag 的输出解析成与 JSON 同形的结构（只解析，不判断）。"""
    ev, hits, sigs = [], [], []
    lines = out.split("\n")
    for i, line in enumerate(lines):
        m = re.match(r"^(\S+)\s+: ([✓✗-]) (.*)$", line)
        if m and m.group(1) in EVIDENCE_KEYS:
            mark = {v: k for k, v in MARK_TEXT.items()}[m.group(2)]
            ev.append({"key": m.group(1), "mark": mark, "text": m.group(3)})
            continue
        m = re.match(r"^(E-[A-Za-z0-9-]+) \[([^/]+)/([^\]]+)\]$", line)
        if m:
            hits.append({"code": m.group(1), "layer": m.group(2), "status": m.group(3),
                         "title": lines[i + 1][len("  症状 : "):],
                         "fix": lines[i + 2][len("  处置 : "):],
                         "probe": re.match(r"^  自证 : (.*)  → 期望 (.*)$", lines[i + 3]).group(1),
                         "expect": re.match(r"^  自证 : (.*)  → 期望 (.*)$", lines[i + 3]).group(2)})
            continue
        m = re.match(r"^(SIG-[A-Za-z0-9-]+)：(.*)$", line)
        if m:
            sigs.append({"id": m.group(1), "verdict": m.group(2), "next": lines[i + 1][len("下一步："):]})
    return ev, hits, sigs


def mk_good(root, dsh_json=True):
    """两层齐 + manifest 对齐 + rootfs 的 /dev/null 借 symlink 指向真字符设备。"""
    for d in ("base/node", "base/dsh-" + LAYER, "run", "log", "rootfs/dev/pts"):
        os.makedirs(os.path.join(root, d), exist_ok=True)
    # 层挂载点：只读判定现在问内核（test -w），测试里没有真挂载，就用目录权限模拟「只读层」
    # （非 root 下 555 ≡ 只读挂载；这套测试本来就按应用 uid 设计，root 下模式位挡不住 root）
    for d in ("rootfs/opt/dsh/node", "rootfs/opt/dsh/current"):
        os.makedirs(os.path.join(root, d), exist_ok=True)
    os.chmod(os.path.join(root, "rootfs/opt/dsh/current"), 0o555)
    w(os.path.join(root, "base/node/.layer"),
      '{"name":"node","version":"26.15.0","sha256":"%s"}\n' % NODE_SHA)
    w(os.path.join(root, "base/dsh-%s/.layer" % LAYER),
      '{"version":"%s","sha256":"%s"}\n' % (LAYER, DSH_SHA))
    w(os.path.join(root, "active"), LAYER + "\n")
    manifest = {
        "schema": 1,
        "module": {"id": "Zodiac-Quill-Saga", "name": "DSH Chroot", "author": "SunsetRNE",
                   "version": "1.4.0.3", "versionCode": 44},
        "baked": LAYER, "baked_seq": 3, "floor": LAYER, "node_floor": "26.13.1",
        "distro": {"name": "ubuntu", "release": "noble", "version": "24.04"},
        "paths": {"root": root, "container_rootfs": os.path.join(root, "rootfs")},
        "layers": {"base/node": NODE_SHA, "base/dsh-" + LAYER: DSH_SHA},
        "runtime": {"dsh_cmd": "dsh", "web_profile": "web", "port": 0, "ssh_port": 22},
        "guards": {"verify_layer_hashes": True},
    }
    w(os.path.join(root, "manifest.json"), json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
    os.symlink("/dev/null", os.path.join(root, "rootfs/dev/null"))
    os.symlink("/dev/null", os.path.join(root, "rootfs/dev/ptmx"))
    if dsh_json:
        w(os.path.join(root, "run/dsh.json"),
          '{"schema":1,"port":%d,"url":"http://127.0.0.1:%d/","token":"%s","pid":1,"layer":"%s",'
          '"runtime":"fake","started_at":"%s"}\n' % (PORT, PORT, TOKEN, LAYER, STARTED_AT))
    # 空挂载表：测试不许读真机的 /proc/mounts（真机上那上面真有容器的挂载，结果不可复现）
    w(os.path.join(root, "mounts"), "")


def own_mounts(root):
    rf = os.path.join(root, "rootfs")
    return "".join("%s\n" % line for line in (
        "tmpfs %s/opt/dsh/node tmpfs ro 0 0" % rf,
        "tmpfs %s/opt/dsh/current tmpfs ro 0 0" % rf,
        "tmpfs %s/root/.dsh tmpfs rw 0 0" % rf,
        "tmpfs %s/home/workspace tmpfs rw 0 0" % rf,
        "tmpfs %s/dev tmpfs rw 0 0" % rf,
        "devpts %s/dev/pts devpts rw 0 0" % rf,
        "proc %s/proc proc rw 0 0" % rf,
    ))


def tool_names(d):
    """工具目录里有哪些可执行文件。安卓上应用 uid 读不了 /system/bin 的目录（0711），
    但 toybox 自己报得出它有哪些 applet —— 真机工具集那一遍就靠它。"""
    try:
        return os.listdir(d)
    except OSError:
        pass
    if d == "/system/bin" and os.path.exists("/system/bin/toybox"):
        out = subprocess.run(["/system/bin/toybox"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             text=True).stdout
        # 清单是 `[ acpi base64 … ` 开头的一串名字（有的版本末尾有 ]、有的没有）：取 `[` 之后的所有名字
        names = [w for w in out.split("[", 1)[-1].split() if re.match(r"^[A-Za-z0-9_.+-]+$", w)]
        # toybox 的清单里没有 awk（安卓另带一个 awk）、也没有 sh；补几个常见的名字，下面按「存在才链」过滤
        return names + ["awk", "sh", "mksh", "bash", "sed", "grep", "tar", "gzip", "busybox"]
    return []


class Suite:
    def __init__(self, shell, tmp, label=None, tool_dirs=None):
        self.shell = shell
        self.tmp = tmp
        self.label = label or os.path.basename(shell)
        # 壳把 PATH 钉成 DSH_PATH_OVERRIDE：桩目录在前，后面是这套测试要用的工具集
        self.tool_dirs = tool_dirs or [d for d in os.environ.get("PATH", "/usr/bin:/bin").split(os.pathsep) if d]
        self.pass_n = 0
        self.fail_n = 0
        self.snap = {}
        self.started = []        # 起过假实例的现场，收尾时逐个停掉
        self.stub = os.path.join(tmp, "stub")
        os.makedirs(self.stub)
        self.am_log = os.path.join(tmp, "am.log")
        # am 桩：只记参数，不真的拉起浏览器。shebang 指向当前被测的 shell（安卓上没有 /bin/sh）
        w(os.path.join(self.stub, "am"),
          "#!%s\nprintf '%%s\\n' \"$*\" >>\"$AM_LOG\"\n[ \"${AM_FAIL:-0}\" = 1 ] && exit 1\nexit 0\n" % shell,
          0o755)
        self.base_path = self.stub + os.pathsep + os.pathsep.join(self.tool_dirs)
        # 「找不到 am」那一项要一条**没有 am 的 PATH**：把工具集里的可执行文件逐个链接过来（先见者胜，同 PATH），
        # 唯独不链 am —— 这样不依赖测试机的 PATH 里本来有没有 am（这台机器上就有 /system/bin/am）
        self.noam_path = os.path.join(tmp, "no-am")
        os.makedirs(self.noam_path)
        seen = set()
        for d in self.tool_dirs:
            for name in tool_names(d):
                if name == "am" or name in seen:
                    continue
                src = os.path.join(d, name)
                if not os.path.lexists(src) or os.path.isdir(src) or not os.access(src, os.X_OK):
                    continue
                seen.add(name)
                os.symlink(src, os.path.join(self.noam_path, name))

    # ---- 断言 ----
    def check(self, desc, cond, detail=""):
        if cond:
            self.pass_n += 1
            print("  ok   %s" % desc)
        else:
            self.fail_n += 1
            print("  FAIL %s" % desc)
            if detail:
                print("       %s" % detail)
        return bool(cond)

    def eq(self, desc, got, want):
        return self.check(desc, got == want, "期望 %r；实得 %r" % (want, got))

    # ---- 跑壳 ----
    def env(self, root, **extra):
        e = dict(os.environ)
        for k in ("DSH_CONTAINER_ROOTFS", "AM_FAIL", "DSH_FAULT", "DSH_ALLOW_ALPHA"):
            e.pop(k, None)
        e.update({"DSH_ROOT": root, "DSH_RUNTIME": "fake", "DSH_PATH_OVERRIDE": self.base_path,
                  "DSH_MOUNTS_FILE": os.path.join(root, "mounts"), "AM_LOG": self.am_log})
        e.update(extra)
        return e

    def run(self, script, args, root, **extra):
        p = subprocess.run([self.shell, script] + list(args), env=self.env(root, **extra),
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           timeout=60)
        return p.returncode, p.stdout.decode("utf-8"), p.stderr.decode("utf-8")

    def svc(self, args, root, **extra):
        return self.run(SVC, args, root, **extra)

    def ctl(self, args, root, **extra):
        return self.run(CTL, args, root, **extra)

    def start(self, root):
        self.svc(["start"], root)
        if os.path.exists(os.path.join(root, "run/dsh.pid")):
            self.started.append(root)

    def stop_all(self):
        for root in self.started:
            self.svc(["stop"], root)
            pid_file = os.path.join(root, "run/dsh.pid")
            try:
                with open(pid_file) as fh:
                    os.kill(int(fh.read().strip()), signal.SIGTERM)
            except (OSError, ValueError):
                pass
        self.started = []

    def pure_json(self, desc, rc, out, err, want_rc, want_marker, stderr_exact=True):
        """stdout 必须是「一行、严格合法、不含 token」的 JSON；stderr 以标记行收尾。

        stderr_exact=False 给 dsh-ctl status --json 用：那里 stderr 里还有 cgroup 搬家报告。
        """
        ok = self.check(desc + "：stdout 只有一行", out.endswith("\n") and out.count("\n") == 1,
                        "stdout=%r" % out[:300])
        try:
            obj = strict_json(out)
        except ValueError as exc:
            self.check(desc + "：严格 JSON 解析通过", False, "%s；stdout=%r" % (exc, out[:300]))
            return None
        if ok:
            self.check(desc + "：严格 JSON 解析通过", True)
        self.eq(desc + "：退出码", rc, want_rc)
        if stderr_exact:
            self.eq(desc + "：stderr 只有标记行", err, "DSH_SERVICE_%s\n" % want_marker)
        else:
            self.check(desc + "：stderr 以标记行收尾", err.endswith("DSH_SERVICE_%s\n" % want_marker), repr(err))
        self.check(desc + "：不含 token", not has_token(obj) and TOKEN not in out + err)
        return obj


def suite_status_rich(s):
    print("\n== 1) status --json：装齐、在跑（字段逐个对） ==")
    root = os.path.join(s.tmp, "rich")
    mk_good(root)
    # 可选层：ssh 装好但没起；bridge 装好
    w(os.path.join(root, "base/ssh/.layer"), '{"version":"1.0.0","sha256":"%s"}\n' % SSH_SHA)
    for rel in ("bin/dropbear", "bin/dropbearkey"):
        w(os.path.join(root, "base/ssh", rel), "#!/bin/sh\n", 0o755)
    for rel in ("bin/sftp-server", "lib/libtomcrypt.so.1", "lib/libtommath.so.1"):
        w(os.path.join(root, "base/ssh", rel), "x")
    w(os.path.join(root, "base/bridge/.layer"), '{"version":"1.0.1","sha256":"%s"}\n' % BRIDGE_SHA)
    w(os.path.join(root, "base/bridge/dsh-bridge"), "#!/bin/sh\n", 0o755)
    w(os.path.join(root, "base/bridge/lib/index.mjs"), "//\n")
    for pkg in ("@deepseek-ai/dsh-client-store", "zustand", "immer"):
        w(os.path.join(root, "base/bridge/node_modules", pkg, "package.json"), "{}\n")
    # tools 层（ADR-035）：层在，rootfs 里的戳与层一致 → 「已装进 rootfs」
    w(os.path.join(root, "base/tools/.layer"),
      '{"layer":"tools","version":"1.0.0","sha256":"%s"}\n' % TOOLS_SHA)
    w(os.path.join(root, "base/tools/packages.json"), '{"schema":1,"packages":[]}\n')
    w(os.path.join(root, "base/tools/install.sh"), "#!/bin/sh\n", 0o755)
    w(os.path.join(root, "base/tools/debs/git_2.43.0-1_arm64.deb"), "fake\n")
    w(os.path.join(root, "rootfs/etc/dsh-chroot/tools.stamp"), "1.0.0 %s\n" % TOOLS_SHA)
    # manifest 给可选层也钉了哈希：ssh 对得上，bridge 对不上
    with open(os.path.join(root, "manifest.json"), encoding="utf-8") as fh:
        manifest = json.load(fh)
    manifest["layers"]["base/ssh"] = SSH_SHA
    manifest["layers"]["base/bridge"] = BRIDGE_PIN
    manifest["layers"]["base/tools"] = TOOLS_SHA
    w(os.path.join(root, "manifest.json"), json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
    # 公钥：注释里有引号 / 反斜杠 / 尖括号 / 制表符 / 连续空格 / 中文；另有一行注释行和空行
    w(os.path.join(root, "ssh/authorized_keys"),
      "ssh-ed25519 %s %s\n# 注释行，不算\n\nssh-rsa %s %s\n" % (KEY1_B64, KEY1_COMMENT, KEY2_B64, KEY2_COMMENT))
    w(os.path.join(root, "run/layers-rw"), "")
    w(os.path.join(root, "run/bootstrap.json"),
      '{"state":"ready","stage":"done","progress":100,"error":"","payload":"x"}\n')
    w(os.path.join(root, "inbox/node-26.15.0.tar.gz"), "x")
    w(os.path.join(root, "inbox/\"odd name\" <1>.tar.gz"), "xxx")
    w(os.path.join(root, "inbox/中文 文件.tar.gz"), "xxxxx")
    for name in ("node-26.15.0.tar.gz", "\"odd name\" <1>.tar.gz", "中文 文件.tar.gz"):
        os.utime(os.path.join(root, "inbox", name), (INBOX_MTIME, INBOX_MTIME))
    os.makedirs(os.path.join(root, "workspace"))
    w(os.path.join(root, "mounts"), own_mounts(root) + "/dev/block/dm-0 %s%s ext4 rw 0 0\n"
      % (os.path.join(root, "rootfs"), FOREIGN))
    s.start(root)

    rc, out, err = s.svc(["status", "--json"], root)
    d = s.pure_json("status --json", rc, out, err, 0, "STATUS ok")
    if d is None:
        return
    s.snap["status"] = json.loads(json.dumps(d))
    s.eq("顶层字段与文档 §5.2 一致", list(d), STATUS_KEYS)
    s.eq("schema", d["schema"], 1)
    s.eq("module", d["module"], {"id": "Zodiac-Quill-Saga", "name": "DSH Chroot",
                                "version": "1.4.0.3", "versionCode": 44})
    s.eq("root", d["root"], root)
    s.eq("node", d["node"], {"state": "ok"})
    s.eq("layer", d["layer"], {"name": LAYER, "state": "ok"})
    s.eq("manifest", d["manifest"], os.path.join(root, "manifest.json"))
    s.eq("version", d["version"], {"kind": "", "verdict": "ok", "reason": "baked", "installed": LAYER,
                                  "floor": LAYER, "baked": LAYER, "safeMode": False, "node": "26.15.0",
                                  "nodeState": "ok", "note": "node=26.15.0"})
    s.check("dsh.running", d["dsh"]["running"] is True and isinstance(d["dsh"]["pid"], int)
            and d["dsh"]["pid"] > 0, repr(d["dsh"]))
    s.eq("runtime", d["runtime"], {"configured": "fake", "actual": "fake", "stale": False})
    s.eq("workspace", d["workspace"], {"exists": True, "host": os.path.join(root, "workspace"),
                                      "container": "/home/workspace"})
    s.eq("ssh.state（装好但没起）", d["ssh"]["state"], "stopped")
    s.eq("ssh.pid（没起）", d["ssh"]["pid"], None)
    s.eq("ssh.port", d["ssh"]["port"], 22)
    s.eq("ssh.keys（注释原样回来，id 是末 12 位）", d["ssh"]["keys"], [
        {"type": "ssh-ed25519", "comment": KEY1_COMMENT, "id": KEY1_B64[-12:]},
        {"type": "ssh-rsa", "comment": KEY2_COMMENT, "id": KEY2_B64[-12:]},
    ])
    s.eq("bridge.installed", d["bridge"]["installed"], True)
    s.eq("tools（层在、戳一致 → 已装进 rootfs）", d["tools"],
         {"installed": True, "version": "1.0.0", "applied": True})
    s.eq("layersRw", d["layersRw"], True)
    s.eq("foreignMounts（相对 rootfs，带引号与反斜杠）", d["foreignMounts"], [FOREIGN])
    s.eq("port", d["port"], PORT)
    s.eq("dshJsonStale", d["dshJsonStale"], False)
    s.eq("startedAt", d["startedAt"], STARTED_AT)
    s.eq("bootstrap", d["bootstrap"], "ready")
    s.eq("mode", d["mode"], "local")
    s.eq("active", d["active"], LAYER)
    s.eq("layers", d["layers"], [
        {"kind": "node", "dir": "node", "state": "ok", "version": "26.15.0", "sha256": NODE_SHA,
         "pinned": NODE_SHA, "match": True},
        {"kind": "dsh", "dir": "dsh-" + LAYER, "state": "ok", "version": LAYER, "sha256": DSH_SHA,
         "pinned": DSH_SHA, "match": True},
        {"kind": "ssh", "dir": "ssh", "state": "ok", "version": "1.0.0", "sha256": SSH_SHA,
         "pinned": SSH_SHA, "match": True},
        {"kind": "bridge", "dir": "bridge", "state": "ok", "version": "1.0.1", "sha256": BRIDGE_SHA,
         "pinned": BRIDGE_PIN, "match": False},
        {"kind": "tools", "dir": "tools", "state": "ok", "version": "1.0.0", "sha256": TOOLS_SHA,
         "pinned": TOOLS_SHA, "match": True},
    ])
    inbox = sorted(d["inbox"], key=lambda f: f["name"])
    s.eq("inbox（文件名带引号 / 空格 / 尖括号 / 中文，size 是字节数）", inbox, [
        {"name": "\"odd name\" <1>.tar.gz", "size": 3, "mtime": inbox[0]["mtime"]},
        {"name": "node-26.15.0.tar.gz", "size": 1, "mtime": inbox[1]["mtime"]},
        {"name": "中文 文件.tar.gz", "size": 5, "mtime": inbox[2]["mtime"]},
    ])
    s.eq("inbox[].mtime（本地时区的 YYYY-MM-DD HH:MM）", [f["mtime"] for f in inbox],
         [time.strftime("%Y-%m-%d %H:%M", time.localtime(INBOX_MTIME))] * 3)

    # 与文本版交叉核对：同一批事实，两种形态
    rc2, tout, terr = s.svc(["status"], root)
    s.eq("文本版 status 退出码", rc2, 0)
    s.check("文本版没被 --json 污染", tout.startswith("root      : ") and "DSH_SERVICE_STATUS ok\n" in tout
            and terr == "", repr(tout[:200]))
    for desc, needle in (
        ("node", "node      : ok"),
        ("layer", "layer     : %s (ok)" % LAYER),
        ("manifest", "manifest  : %s" % os.path.join(root, "manifest.json")),
        ("dsh", "dsh       : running pid "),
        ("workspace", "workspace : %s → /home/workspace" % os.path.join(root, "workspace")),
        ("ssh", "ssh       : stopped（port 22）"),
        ("bridge", "bridge    : 已装"),
        ("tools", "tools     : 已装（1.0.0；已装进 rootfs）"),
        ("layers", "layers    : rw"),
        ("mounts", "mounts    : ⚠️ rootfs 下有 1 条"),
        ("port", "port      : %d" % PORT),
        ("bootstrap", "bootstrap : ready"),
        ("mode", "mode      : local"),
    ):
        s.check("文本版含 %s 行" % desc, needle in tout, repr(tout))
    s.check("文本版没有 token", TOKEN not in tout + terr)


def suite_status_edge(s):
    print("\n== 2) status --json：什么都没装 / 旧记录 ==")
    root = os.path.join(s.tmp, "empty")
    os.makedirs(root)
    rc, out, err = s.svc(["status", "--json"], root, DSH_CONTAINER_ROOTFS=os.path.join(root, "nope"))
    d = s.pure_json("空目录", rc, out, err, 0, "STATUS ok")
    if d is not None:
        s.eq("顶层字段与文档 §5.2 一致", list(d), STATUS_KEYS)
        s.eq("module（没有 manifest）", d["module"], None)
        s.eq("manifest", d["manifest"], None)
        s.eq("node", d["node"], {"state": "missing"})
        s.eq("layer", d["layer"], {"name": None, "state": "none"})
        s.eq("active", d["active"], None)
        s.eq("version.kind（判不了的原因）", d["version"]["kind"], "manifest-missing")
        s.eq("version.verdict（判不了就是空）", d["version"]["verdict"], "")
        s.eq("dsh", d["dsh"], {"running": False, "pid": None})
        s.eq("runtime", d["runtime"], {"configured": "fake", "actual": None, "stale": False})
        s.eq("workspace.exists", d["workspace"]["exists"], False)
        s.eq("ssh", d["ssh"], {"state": "missing", "pid": None, "port": None, "keys": []})
        s.eq("bridge", d["bridge"], {"installed": False})
        s.eq("tools", d["tools"], {"installed": False, "version": None, "applied": False})
        s.eq("layersRw", d["layersRw"], False)
        s.eq("foreignMounts", d["foreignMounts"], [])
        s.eq("port", d["port"], None)
        s.eq("dshJsonStale", d["dshJsonStale"], False)
        s.eq("startedAt", d["startedAt"], None)
        s.eq("bootstrap", d["bootstrap"], "idle")
        s.eq("layers（缺的层：版本 / 哈希 / 钉值都是 null）", d["layers"], [
            {"kind": kind, "dir": ("dsh-" if kind == "dsh" else kind), "state": "missing",
             "version": None, "sha256": None, "pinned": None, "match": None}
            for kind in ("node", "dsh", "ssh", "bridge", "tools")])
        s.eq("inbox", d["inbox"], [])

    root = os.path.join(s.tmp, "stale")
    mk_good(root)          # dsh.json 在，进程没起
    rc, out, err = s.svc(["status", "--json"], root)
    d = s.pure_json("旧记录", rc, out, err, 0, "STATUS ok")
    if d is not None:
        s.eq("dsh.running", d["dsh"], {"running": False, "pid": None})
        s.eq("dshJsonStale", d["dshJsonStale"], True)
        s.eq("runtime.stale", d["runtime"], {"configured": "fake", "actual": "fake", "stale": True})
        s.eq("port（旧记录不算数）", d["port"], None)
        s.eq("startedAt", d["startedAt"], STARTED_AT)

    root = os.path.join(s.tmp, "badactive")
    mk_good(root)
    w(os.path.join(root, "active"), "../../etc\n")
    rc, out, err = s.svc(["status", "--json"], root)
    d = s.pure_json("active 指针不是版本号", rc, out, err, 0, "STATUS ok")
    if d is not None:
        s.eq("layer.state", d["layer"], {"name": "../../etc", "state": "invalid"})
        s.eq("active", d["active"], "../../etc")


def suite_diag(s):
    print("\n== 3) diag --json：干净 / 命中 / 缺表 / 只读 ==")
    # 干净：自己的挂载都在，端口报出来了
    root = os.path.join(s.tmp, "clean")
    mk_good(root)
    w(os.path.join(root, "mounts"), own_mounts(root))
    s.start(root)
    rc, out, err = s.svc(["diag", "--json"], root)
    d = s.pure_json("干净", rc, out, err, 0, "DIAG clean")
    if d is not None:
        s.snap["diag_clean"] = json.loads(json.dumps(d))
        s.eq("顶层字段与文档 §5.3 一致", list(d), DIAG_KEYS)
        s.eq("subject", d["subject"], {"root": root, "rootfs": os.path.join(root, "rootfs"),
                                       "runtime": {"configured": "fake", "actual": "fake", "stale": False}})
        s.eq("evidence 的键与顺序", [e["key"] for e in d["evidence"]],
             ["payload", "dev/null", "devpts", "layers", "mounts", "version", "port", "tools"])
        s.check("没有 bad 证据", all(e["mark"] != "bad" for e in d["evidence"]), repr(d["evidence"]))
        s.eq("hits", d["hits"], [])
        s.eq("signatures", d["signatures"], [])
        s.eq("clean", d["clean"], True)

    # 命中：壳没登记的挂载（单条、没有签名）
    root = os.path.join(s.tmp, "hit")
    mk_good(root)
    w(os.path.join(root, "mounts"), own_mounts(root) + "/dev/block/dm-0 %s/data ext4 rw 0 0\n"
      % os.path.join(root, "rootfs"))
    s.start(root)
    rc, out, err = s.svc(["diag", "--json"], root)
    d = s.pure_json("单条命中", rc, out, err, 1, "DIAG hit")
    if d is not None:
        s.snap["diag_hit"] = json.loads(json.dumps(d))
        s.eq("clean", d["clean"], False)
        s.eq("命中的码", [h["code"] for h in d["hits"]], ["E-L1C-MNT-002"])
        s.eq("命中字段齐全", sorted(d["hits"][0]),
             ["code", "expect", "fix", "layer", "probe", "status", "title"])
        s.eq("没有签名就不给", d["signatures"], [])
        s.check("note 提示「没登记就别硬凑」", "还没登记" in d["note"], repr(d["note"]))

    # 组合签名：什么都没装
    root = os.path.join(s.tmp, "missing")
    os.makedirs(root)
    rc, out, err = s.svc(["diag", "--json"], root, DSH_CONTAINER_ROOTFS=os.path.join(root, "nope"))
    d = s.pure_json("缺件", rc, out, err, 1, "DIAG hit")
    if d is not None:
        s.snap["diag_missing"] = json.loads(json.dumps(d))
        s.check("命中 E-L3S-PAY-001", "E-L3S-PAY-001" in [h["code"] for h in d["hits"]], repr(d["hits"]))
        s.check("给出 SIG-MISSING", "SIG-MISSING" in [x["id"] for x in d["signatures"]], repr(d["signatures"]))
        s.eq("subject.runtime", d["subject"]["runtime"],
             {"configured": "fake", "actual": None, "stale": False})

    # 旧记录：dsh.json 在、进程没了 → 端口那项必须报（文本版由 test-diag.sh 钉着，这里钉 JSON）
    root = os.path.join(s.tmp, "stale")
    if not os.path.isdir(root):
        mk_good(root)
    rc, out, err = s.svc(["diag", "--json"], root)
    d = s.pure_json("旧记录", rc, out, err, 1, "DIAG hit")
    if d is not None:
        s.snap["diag_stale"] = json.loads(json.dumps(d))
        s.check("命中 E-L2D-PORT-001", "E-L2D-PORT-001" in [h["code"] for h in d["hits"]], repr(d["hits"]))
        s.eq("port 证据是 bad", [e for e in d["evidence"] if e["key"] == "port"],
             [{"key": "port", "mark": "bad",
               "text": "run/dsh.json 在（port %d）但进程没了 —— 是上次运行留下的旧记录" % PORT}])
        s.eq("subject.runtime.stale", d["subject"]["runtime"],
             {"configured": "fake", "actual": "fake", "stale": True})

    # 与文本版逐项交叉核对（每种现场各对一遍）
    for name in ("clean", "hit", "missing", "stale"):
        root = os.path.join(s.tmp, name)
        extra = {"DSH_CONTAINER_ROOTFS": os.path.join(root, "nope")} if name == "missing" else {}
        rc_j, out_j, _ = s.svc(["diag", "--json"], root, **extra)
        rc_t, out_t, err_t = s.svc(["diag"], root, **extra)
        if not s.check("交叉核对 %s：两种形态退出码相同" % name, rc_j == rc_t,
                       "json=%s text=%s" % (rc_j, rc_t)):
            continue
        dj = strict_json(out_j)
        ev, hits, sigs = parse_text_diag(out_t)
        s.eq("交叉核对 %s：evidence 与文本逐项一致" % name, dj["evidence"], ev)
        s.eq("交叉核对 %s：hits 与文本逐项一致" % name, dj["hits"], hits)
        s.eq("交叉核对 %s：signatures 与文本逐项一致" % name, dj["signatures"], sigs)
        s.eq("交叉核对 %s：clean 与文本标记一致" % name, dj["clean"],
             "DSH_SERVICE_DIAG clean" in out_t)
        s.check("交叉核对 %s：文本版标记在 stdout" % name,
                ("DSH_SERVICE_DIAG clean\n" in out_t or "DSH_SERVICE_DIAG hit\n" in out_t) and err_t == "",
                repr(err_t))

    # 缺表：判读不了，stdout 是带 error 的对象
    root = os.path.join(s.tmp, "notable")
    os.makedirs(os.path.join(root, "bin"))
    os.makedirs(os.path.join(root, "root"))
    shutil.copy(SVC, os.path.join(root, "bin/service.sh"))
    rc, out, err = s.run(os.path.join(root, "bin/service.sh"), ["diag", "--json"], os.path.join(root, "root"))
    d = s.pure_json("缺表", rc, out, err, 2, "DIAG no-table")
    if d is not None:
        s.eq("只有 schema 与 error", d, {"schema": 1, "error": "diag: 找不到 lib/errors.sh（模块装坏了？）"})

    # 只读：跑完现场一个字节都不能变；DSH_ROOT 不存在时也不建目录
    root = os.path.join(s.tmp, "hit")
    before = fingerprint(root)
    s.svc(["diag", "--json"], root)
    s.eq("diag --json 不改现场", fingerprint(root), before)
    nope = os.path.join(s.tmp, "nope-root")
    s.svc(["diag", "--json"], nope, DSH_CONTAINER_ROOTFS=os.path.join(nope, "rootfs"))
    s.check("DSH_ROOT 不存在时 diag --json 不建目录", not os.path.exists(nope))


def suite_args_and_ctl(s):
    print("\n== 4) 参数不猜 / 公开入口透传 ==")
    root = os.path.join(s.tmp, "clean")
    for desc, args, want_rc in (
        ("status --foo", ["status", "--foo"], 2),
        ("status --json extra", ["status", "--json", "extra"], 2),
        ("status --json --json", ["status", "--json", "--json"], 2),
    ):
        rc, out, err = s.svc(args, root)
        s.check("%s → rc=2，且明说" % desc, rc == want_rc and "不认这个参数" in out
                and out.endswith("DSH_SERVICE_STATUS bad-arg\n") and err == "", "rc=%s out=%r err=%r" % (rc, out, err))
    rc, out, err = s.svc(["diag", "--foo"], root)
    s.check("diag --foo → rc=2（文本）", rc == 2 and "不认这个参数" in out
            and out.endswith("DSH_SERVICE_DIAG bad-arg\n") and err == "", "rc=%s out=%r" % (rc, out))
    rc, out, err = s.svc(["diag", "--json", "extra"], root)
    d = s.pure_json("diag --json extra", rc, out, err, 2, "DIAG bad-arg")
    if d is not None:
        s.eq("error 说明", d, {"schema": 1, "error": "diag: 不认这个参数: extra"})

    # 不带 --json 还是文本
    rc, out, _ = s.svc(["status"], root)
    s.check("status 不带 --json 仍是文本", rc == 0 and not out.startswith("{")
            and out.endswith("DSH_SERVICE_STATUS ok\n"))

    # dsh-ctl：status --json 的 stdout 是纯 JSON，cgroup 报告与标记走 stderr
    rich = os.path.join(s.tmp, "rich")
    rc, out, err = s.ctl(["status", "--json"], rich)
    d = s.pure_json("dsh-ctl status --json", rc, out, err, 0, "STATUS ok", stderr_exact=False)
    s.check("cgroup 报告仍在（stderr）", "cgroup" in err, repr(err))
    if d is not None:
        s.eq("与直调 service.sh 的结果一致", d, s.snap.get("status"))
    rc, out, err = s.ctl(["diag", "--json"], root)
    d = s.pure_json("dsh-ctl diag --json", rc, out, err, 0, "DIAG clean")
    s.check("diag 不搬 cgroup、不写审计", "cgroup" not in err, repr(err))
    nope = os.path.join(s.tmp, "nope-ctl")
    s.ctl(["diag", "--json"], nope, DSH_CONTAINER_ROOTFS=os.path.join(nope, "rootfs"))
    s.check("dsh-ctl diag --json 不建目录", not os.path.exists(nope))


def suite_open(s):
    print("\n== 5) open：交给浏览器的 URL 里没有凭据 ==")
    want = "start --user 0 -a android.intent.action.VIEW -d http://127.0.0.1:%d/" % PORT

    def am_calls():
        try:
            with open(s.am_log, encoding="utf-8") as fh:
                return [line for line in fh.read().split("\n") if line]
        except FileNotFoundError:
            return []

    def reset():
        if os.path.exists(s.am_log):
            os.remove(s.am_log)

    root = os.path.join(s.tmp, "open-ok")
    mk_good(root)
    s.start(root)
    reset()
    rc, out, err = s.svc(["open"], root)
    s.check("在跑：rc=0", rc == 0 and out.endswith("DSH_SERVICE_OPEN ok\n") and err == "",
            "rc=%s out=%r err=%r" % (rc, out, err))
    s.eq("am 只被调一次，参数里只有地址", am_calls(), [want])
    s.check("URL 里没有凭据", not re.search(r"token|login|@|\?|#", am_calls()[0] if am_calls() else "x"))
    s.check("open 的输出里没有 token", TOKEN not in out + err)

    reset()
    rc, out, _ = s.ctl(["open"], root)
    s.check("dsh-ctl open 透传", rc == 0 and out.endswith("DSH_SERVICE_OPEN ok\n") and am_calls() == [want],
            "rc=%s out=%r calls=%r" % (rc, out, am_calls()))
    audit = os.path.join(root, "log/ctl.log")
    with open(audit, encoding="utf-8") as fh:
        s.check("open 记了审计", 'verb="open' in fh.read())

    # 没在跑 / 旧记录 / 端口不对：一律不拉浏览器
    # 顺序是「有没有 dsh.json → 进程在不在 → 端口对不对」，所以端口不对的两种必须进程活着才走得到
    def neg_not_running(r):
        os.remove(os.path.join(r, "run/dsh.json"))

    def neg_stale(r):
        pass

    def neg_no_port(r):
        w(os.path.join(r, "run/dsh.json"), '{"token":"%s"}\n' % TOKEN)

    def neg_str_port(r):
        w(os.path.join(r, "run/dsh.json"), '{"port":"%d","token":"%s"}\n' % (PORT, TOKEN))

    for i, (desc, running, fix, want_rc, want_mark) in enumerate((
        ("没在跑（run/dsh.json 不在）", False, neg_not_running, 60, "not-running"),
        ("旧记录（进程没了）", False, neg_stale, 60, "stale"),
        ("run/dsh.json 里没有端口", True, neg_no_port, 30, "bad-port"),
        ("端口是字符串不是数字", True, neg_str_port, 30, "bad-port"),
    )):
        r2 = os.path.join(s.tmp, "open-neg%d" % i)
        mk_good(r2)
        if running:
            s.start(r2)
        fix(r2)
        reset()
        rc, out, _ = s.svc(["open"], r2)
        s.check("%s → rc=%d，不调 am，不吐 token" % (desc, want_rc),
                rc == want_rc and ("DSH_SERVICE_OPEN %s\n" % want_mark) in out and am_calls() == []
                and TOKEN not in out, "rc=%s out=%r calls=%r" % (rc, out, am_calls()))

    # am 失败 / 找不到 am
    reset()
    rc, out, _ = s.svc(["open"], root, AM_FAIL="1")
    s.check("am 报错 → rc=60，不假装成功", rc == 60 and "DSH_SERVICE_OPEN am-failed\n" in out
            and len(am_calls()) == 1, "rc=%s out=%r" % (rc, out))
    reset()
    rc, out, _ = s.svc(["open"], root, DSH_PATH_OVERRIDE=s.noam_path)
    s.check("找不到 am → rc=60", rc == 60 and "DSH_SERVICE_OPEN no-am\n" in out and am_calls() == [],
            "rc=%s out=%r" % (rc, out))


def run_suite(shell, label=None, tool_dirs=None):
    tmp = tempfile.mkdtemp(prefix="dsh-json-test.")
    s = Suite(shell, tmp, label, tool_dirs)
    print("\n########## %s（%s）##########" % (s.label, shell))
    try:
        suite_status_rich(s)
        suite_status_edge(s)
        suite_diag(s)
        suite_args_and_ctl(s)
        suite_open(s)
    finally:
        s.stop_all()
        shutil.rmtree(tmp, ignore_errors=True)
    print("\n  %s：通过 %d 条，失败 %d 条" % (s.label, s.pass_n, s.fail_n))
    return s


def main():
    shells = []
    seen = set()
    for name in ("dash", "mksh", "/system/bin/sh", "sh"):
        path = name if os.path.isabs(name) else shutil.which(name)
        if not path:
            continue
        key = os.path.realpath(path)
        if key in seen:
            continue
        seen.add(key)
        shells.append(path)
    if not shells:
        print("找不到任何 shell（dash / mksh / sh）")
        return 2

    jobs = [(sh, os.path.basename(sh), None) for sh in shells]
    # 真机工具集：/system/bin 是 toybox 时，用它再跑一遍（CI 上 /system/bin 只有 sh，没有 toybox，不会触发）
    if (os.path.exists("/system/bin/toybox") and os.path.exists("/system/bin/tr")
            and os.path.exists("/system/bin/sh")):
        jobs.append(("/system/bin/sh", "真机工具集 toybox", ["/system/bin"]))
    results = [run_suite(*job) for job in jobs]

    # 同一份 JSON，两种 shell 实现必须逐字段相同（pid 是进程号，不比）
    print("\n== 6) 跨 shell 一致性 ==")
    cross_fail = 0
    cross_total = 0
    for key in ("status", "diag_clean", "diag_hit", "diag_missing", "diag_stale"):
        objs = []
        for r in results:
            o = r.snap.get(key)
            if o is None:
                continue
            o = scrub(o, r.tmp)
            if key == "status":
                o = dict(o, dsh=dict(o["dsh"], pid=None))      # 进程号两边不同，不比
            objs.append(o)
        cross_total += 1
        if len(objs) == len(results) and all(o == objs[0] for o in objs[1:]):
            print("  ok   %s：%s 逐字段一致" % (key, " / ".join(r.label for r in results)))
        else:
            cross_fail += 1
            print("  FAIL %s：不同 shell 的输出不一致" % key)
            for r, o in zip(results, objs):
                print("       %s: %s" % (r.label, json.dumps(o, ensure_ascii=False)[:600]))

    total_fail = sum(r.fail_n for r in results) + cross_fail
    total_pass = sum(r.pass_n for r in results) + cross_total - cross_fail
    print("\n== 结论 ==")
    print("  通过 %d 条，失败 %d 条" % (total_pass, total_fail))
    if total_fail:
        print("  JSON 契约不可信：页面会空白或显示错的数据，先修壳。")
        return 1
    print("  status --json / diag --json / open 按 docs/webui.md §5 的约定工作。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
