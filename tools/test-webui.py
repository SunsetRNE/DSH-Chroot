#!/usr/bin/env python3
"""模块 WebUI（webroot/index.html）的静态检查 + 纯函数契约测试。

为什么不靠浏览器：白名单是页面的安全边界，而它回归了**不报错**——按钮只是「按了没反应」。
2026-12-19 真壳联调就抓到过一次：白名单把 `(start|stop|restart|open)` 的捕获组当成了公钥临时文件的路径，
于是 open / start / stop / restart 与日志的「审计」「DSH 输出」两页全被页面自己拒了。
所以把页面里的「纯函数区」原样抽出来在 Node 里跑，逐条钉住谁放行、谁拒绝。

静态部分钉「单文件、无外链、不联网」：装好的模块里这个页面不依赖任何别的文件。

用法: python3 tools/test-webui.py
"""

import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
PAGE = os.path.join(ROOT, "webroot", "index.html")
BEGIN = "/* ═════════ 纯函数区（"
END = "/* ═════════ 纯函数区结束"

PASS = 0
FAIL = 0


def check(desc, cond, detail=""):
    global PASS, FAIL
    if cond:
        PASS += 1
        print("  ok   %s" % desc)
    else:
        FAIL += 1
        print("  FAIL %s" % desc)
        if detail:
            print("       %s" % detail)
    return bool(cond)


def eq(desc, got, want):
    return check(desc, got == want, "期望 %r；实得 %r" % (want, got))


# 在 Node 里跑页面的纯函数区：返回 { allowed: {命令: bool}, redact: {输入: 输出}, … }
HARNESS = r"""
const fs = require('fs');
const html = fs.readFileSync(process.argv[1], 'utf8');
const a = html.indexOf(process.argv[2]);
const b = html.indexOf(process.argv[3]);
if (a < 0 || b < 0) { console.log(JSON.stringify({ error: '找不到纯函数区标记' })); process.exit(0); }
const api = new Function(html.slice(a, b) + '\nreturn { allowed, setTmpKey, redact, splitOut, parseWhen, num, fmtSize };')();
const out = { allowed: {}, allowedNoKey: {}, redact: {}, splitOut: {}, parseWhen: {}, num: [], fmtSize: [] };
const tmp = "'/data/local/dsh/run/tmp/webui-key.abc123.pub'";
api.setTmpKey(tmp);
for (const c of JSON.parse(process.argv[4])) out.allowed[c] = api.allowed(c);
api.setTmpKey('');
for (const c of JSON.parse(process.argv[5])) out.allowedNoKey[c] = api.allowed(c);
for (const s of JSON.parse(process.argv[6])) out.redact[s] = api.redact(s);
for (const s of JSON.parse(process.argv[7])) { const r = api.splitOut(s); out.splitOut[s] = { lines: r.lines, mark: r.mark }; }
for (const s of JSON.parse(process.argv[8])) { const t = api.parseWhen(s); out.parseWhen[s] = Number.isNaN(t) ? null : t; }
out.num = JSON.parse(process.argv[9]).map((n) => api.num(n));       // 数组：数字 4096 与字符串 "4096" 做键会撞
out.fmtSize = JSON.parse(process.argv[10]).map((n) => api.fmtSize(n));
console.log(JSON.stringify(out));
"""

CTL = "/data/local/dsh/dsh-ctl"
DSH = "/data/local/dsh"
TMP = "'/data/local/dsh/run/tmp/webui-key.abc123.pub'"

ALLOW = [
    CTL + " status --json",
    CTL + " diag --json",
    CTL + " logs --tail 40",
    CTL + " logs --tail 200",
    CTL + " logs --tail 1000",
    "tail -n 40 %s/log/ctl.log" % DSH,
    "tail -n 200 %s/log/dsh.log" % DSH,
    "tail -n 1000 %s/log/ctl.log" % DSH,
    "cat %s/manifest.json" % DSH,
    CTL + " start",
    CTL + " stop",
    CTL + " restart",
    CTL + " open",
    "printf '%s' 'QUJDREVGRw==' | base64 -d > " + TMP,
    "%s ssh authorize %s" % (CTL, TMP),
    "rm -f %s" % TMP,
]

DENY = [
    # 壳的别的动词 / 别的参数
    CTL + " status", CTL + " status --json extra", CTL + " boot", CTL + " bootstrap", CTL + " install x.tar.gz",
    CTL + " help", CTL + " purge", CTL + " ssh", CTL + " ssh authorize", CTL + " ssh authorize /etc/passwd",
    CTL + " logs", CTL + " logs --tail 41", CTL + " logs --tail 0", CTL + " logs --tail 40 extra",
    CTL + " status --json; rm -rf /", CTL + " status --json\nrm -rf /", CTL + " status --json && id",
    " " + CTL + " status --json", CTL + " status --json ", CTL.upper() + " status --json",
    # 日志：别的文件、别的行数、钻目录
    "tail -n 41 %s/log/ctl.log" % DSH, "tail -n 40 %s/log/service.log" % DSH, "tail -n 40 %s/log/../manifest.json" % DSH,
    "tail -n 40 /etc/passwd", "tail -n 40 %s/log/ctl.log; id" % DSH, "tail -f %s/log/ctl.log" % DSH,
    # 读别的文件（token 在 run/dsh.json 里；公钥在 ssh/authorized_keys 里）
    "cat %s/run/dsh.json" % DSH, "cat %s/ssh/authorized_keys" % DSH, "cat %s/manifest.json; id" % DSH,
    "cat %s/manifest.json /etc/passwd" % DSH, "cat %s/../dsh/manifest.json" % DSH,
    # 写：只许往登记过的临时文件里写
    "printf '%s' 'QUJDREVGRw==' | base64 -d > '/data/local/dsh/run/tmp/webui-key.other.pub'",
    "printf '%s' 'QUJDREVGRw==' | base64 -d > '/data/local/dsh/ssh/authorized_keys'",
    "printf '%s' 'QUJDREVGRw==' | base64 -d > '/data/local/dsh/run/tmp/../ssh/authorized_keys'",
    "printf '%s' 'QUJDREVGRw==' | base64 -d > " + TMP + "; id",
    "printf '%s' 'QUJD REVGRw==' | base64 -d > " + TMP,
    "printf '%s' \"QUJDREVGRw==\" | base64 -d > " + TMP,
    "printf '%s' '' | base64 -d > " + TMP,
    "printf '%s' 'QUJDREVGRw==' | base64 -d > /data/local/dsh/run/tmp/webui-key.abc123.pub",
    "echo QUJDREVGRw== | base64 -d > " + TMP,
    "rm -f '/data/local/dsh/ssh/authorized_keys'", "rm -rf %s" % TMP, "rm -f %s %s" % (TMP, TMP),
    "%s ssh authorize '/data/local/dsh/ssh/authorized_keys'" % CTL,
    "%s ssh authorize %s; id" % (CTL, TMP),
]

REDACT = [
    "dsh web: http://127.0.0.1:40575/?token=abcDEF123456",
    "GET /?token=abc&x=1",
    '{"schema":1,"port":40575,"token":"s3cret"}',
    "Authorization: Bearer eyJhbGciOi",
    "token 只进 run/dsh.json，不进日志",
    "dsh web: http://127.0.0.1:<port>/?token=…",
]

SPLIT = [
    "cgroup memory   : 已搬到 /apps\ncgroup: 搬成功 2，无需搬 1\nstarted (pid 1, dsh=dsh-0.3.0-rc.2)\nDSH_SERVICE_START ok\n",
    "open: 已交给浏览器 http://127.0.0.1:40575/\nDSH_SERVICE_OPEN ok\n",
    "\n\nstopped\n\n\nDSH_SERVICE_STOP ok\n",
    "DSH_SERVICE_LOGS ok\n",
    "",
    "ssh authorize: 拒绝 —— 共 2 行\nDSH_SERVICE_SSH bad-key",
]

WHEN = ["2026-12-19 17:41:03", "2026-12-19T09:41:03Z", "", None, "昨天"]

NUMS = [0, 40575, -1, 1.5, None, "40575", True]
SIZES = [0, 512, 4096, 1048576, 1572864, None, "4096"]


def jk(v):
    """JSON 对象的键在 Node 里是字符串：None 落到 JSON 里是 null。"""
    return "null" if v is None else str(v)


def main():
    print("== 1) 静态：单文件、无外链、不联网 ==")
    if not check("webroot/index.html 在", os.path.isfile(PAGE)):
        return 1
    with open(PAGE, "rb") as fh:
        raw = fh.read()
    try:
        html = raw.decode("utf-8")
        check("UTF-8", True)
    except UnicodeDecodeError as exc:
        return 0 if not check("UTF-8", False, str(exc)) else 1
    check("大小合理（< 256 KB）", len(raw) < 256 * 1024, "%d 字节" % len(raw))
    scripts = re.findall(r"<script\b[^>]*>", html)
    eq("只有一个内联 <script>（没有 src）", scripts, ["<script>"])
    for pat, desc in (
        (r"<link\b", "<link>"), (r"<img\b", "<img>"), (r"<iframe\b", "<iframe>"), (r"<object\b", "<object>"),
        (r"<embed\b", "<embed>"), (r"@import", "@import"), (r"url\(", "CSS url()"),
        (r"\bfetch\(", "fetch()"), (r"XMLHttpRequest", "XMLHttpRequest"), (r"WebSocket", "WebSocket"),
        (r"EventSource", "EventSource"), (r"sendBeacon", "sendBeacon"), (r"\bimport\(", "import()"),
        (r"\beval\(", "eval()"), (r"new Function", "new Function"), (r"https?://", "http(s):// 绝对地址"),
    ):
        hits = re.findall(pat, html)
        check("没有 %s" % desc, not hits, "命中 %d 处：%s" % (len(hits), hits[:3]))
    check("有 no-referrer", '<meta name="referrer" content="no-referrer">' in html)
    check("走 ksu.exec", "ksu.exec(" in html)
    check("没有 ksu 就显示提示、不回退示例数据",
          "viewNoManager" in html and "window.__DSH_MOCK__" in html and "?mock" in html)
    # 卡顿 / 白屏（2026-12-20）：ksu.exec 同步占住 JS 线程 —— 调用期间页面不能画、不能点。
    # 所以：① 每次调它之前先让出一帧（否则首屏白到命令跑完）；② 翻页走缓存，不每次重读；③ 刷新与动作后强制重读。
    # 这几条回归了同样不报错，只是又变卡，所以在这里钉住（行为本身由无头浏览器联调验，不在门禁里；见 docs/webui.md §6）。
    check("调 ksu.exec 之前先让出一帧", "if (REAL) { await paint(); return ksuExec(cmd); }" in html)
    check("load() 带 force 参数", "async function load(page, force = false)" in html)
    # go / back / goHome / 读的过程中翻页 / 日志两处 / 标签页跳转 / 切场景 / hash 变化 / 启动
    check("翻页 / 返回 / 切日志 / 启动 / 切场景不强制重读（10 处）",
          len(re.findall(r"load\((?:cur\(\)|page|'home'|'logs')\);", html)) == 10,
          "%d 处" % len(re.findall(r"load\((?:cur\(\)|page|'home'|'logs')\);", html)))
    check("刷新 / 动作 / 回到前台强制重读",
          html.count("load(cur(), true)") == 3 and html.count("load('ssh', true)") == 1,
          "cur=%d ssh=%d" % (html.count("load(cur(), true)"), html.count("load('ssh', true)")))
    check("缓存窗口 5 秒、回到前台 10 秒", "const FRESH_MS = 5000, RESUME_MS = 10000;" in html)
    check("关于页有自检数字（往返 / 调用内 / 最大帧间隔）",
          "probe.last" in html and "最大帧间隔" in html and "callMs" in html and "maxGapMs" in html)
    check("读取中显示骨架，不是空白", "skeleton()" in html and ".skel" in html)
    eq("纯函数区标记各一处", (html.count(BEGIN), html.count(END)), (1, 1))
    # 多出来的 --> 会当成正文显示在页面最上面（生成生产版时真出过一回，截图里才看见）
    eq("HTML 注释成对（没有露出来的 -->）", (html.count("<!--"), html.count("-->")), (1, 1))
    body = html.split("<body>", 1)[1] if "<body>" in html else ""
    first = body.lstrip().split(None, 1)[0] if body.strip() else ""
    check("<body> 里第一个东西是标签，不是裸文本", first.startswith("<"), repr(first[:40]))

    print("\n== 2) 纯函数区（在 Node 里原样执行）==")
    node = subprocess.run(["node", "-e", HARNESS, PAGE, BEGIN, END]
                          + [json.dumps(v, ensure_ascii=False) for v in
                             (ALLOW + DENY, ALLOW, REDACT, SPLIT, WHEN, NUMS, SIZES)],
                          capture_output=True, text=True, timeout=60)
    if not check("Node 跑通了纯函数区", node.returncode == 0 and node.stdout.strip(), node.stderr[:600]):
        return 1
    out = json.loads(node.stdout)
    if "error" in out:
        check("抽到了纯函数区", False, out["error"])
        return 1

    print("\n== 3) 命令白名单（docs/webui.md §5.1）==")
    bad = [c for c in ALLOW if not out["allowed"].get(c)]
    check("白名单里的 %d 条全部放行" % len(ALLOW), not bad, "被拒：%r" % bad)
    bad = [c for c in DENY if out["allowed"].get(c)]
    check("白名单外的 %d 条全部拒绝" % len(DENY), not bad, "被放行：%r" % bad)
    # 没登记临时文件时，连「写临时文件 / 授权 / 删临时文件」这三条也不放行
    key_cmds = [c for c in ALLOW if "webui-key" in c]
    bad = [c for c in key_cmds if out["allowedNoKey"].get(c)]
    check("没登记临时公钥文件时，涉及它的 %d 条全部拒绝" % len(key_cmds), not bad, "被放行：%r" % bad)

    print("\n== 4) token 打码 / 文本清洗 / 时间与数字 ==")
    r = out["redact"]
    eq("启动行里的 token", r[REDACT[0]], "dsh web: http://127.0.0.1:40575/?token=•••")
    eq("查询串里的 token（后面的参数留着）", r[REDACT[1]], "GET /?token=•••&x=1")
    eq("JSON 里的 token", r[REDACT[2]], '{"schema":1,"port":40575,"token":"•••"}')
    eq("Authorization: Bearer", r[REDACT[3]], "Authorization: Bearer •••")
    eq("不含 token 的文本不动", r[REDACT[4]], REDACT[4])
    eq("文档里的占位符 token=… 也照样打码（不泄漏，也不会被误当成真 token）", r[REDACT[5]],
       "dsh web: http://127.0.0.1:<port>/?token=•••")

    s = out["splitOut"]
    eq("去掉 cgroup 前导行与标记行", s[SPLIT[0]], {"lines": ["started (pid 1, dsh=dsh-0.3.0-rc.2)"], "mark": "START ok"})
    eq("open 的输出", s[SPLIT[1]], {"lines": ["open: 已交给浏览器 http://127.0.0.1:40575/"], "mark": "OPEN ok"})
    eq("首尾空行去掉", s[SPLIT[2]], {"lines": ["stopped"], "mark": "STOP ok"})
    eq("只有标记行", s[SPLIT[3]], {"lines": [], "mark": "LOGS ok"})
    eq("空输出", s[SPLIT[4]], {"lines": [], "mark": ""})
    eq("标记后面带结果", s[SPLIT[5]], {"lines": ["ssh authorize: 拒绝 —— 共 2 行"], "mark": "SSH bad-key"})

    w = out["parseWhen"]
    import datetime
    want = datetime.datetime(2026, 12, 19, 17, 41, 3)
    got = w[WHEN[0]]
    check("壳写的本地时间按本地时区解析",
          got is not None and datetime.datetime.fromtimestamp(got / 1000).replace(microsecond=0) == want,
          "%r -> %r" % (WHEN[0], got))
    check("ISO 8601 交给引擎", w[WHEN[1]] is not None, repr(w[WHEN[1]]))
    for k in WHEN[2:]:
        check("解析不了就是 NaN：%r" % (k,), w[jk(k)] is None, repr(w[jk(k)]))

    eq("数字（不是有限数字一律 —，不把 null / 字符串 / 布尔冒充成数字）", out["num"],
       ["0", "40575", "-1", "1.5", "—", "—", "—"])
    eq("大小", out["fmtSize"], ["0 B", "512 B", "4 KB", "1.0 MB", "1.5 MB", "—", "—"])

    print("\n== 结论 ==")
    print("  通过 %d 条，失败 %d 条" % (PASS, FAIL))
    if FAIL:
        print("  WebUI 的白名单或清洗不可信：先修 webroot/index.html。")
        return 1
    print("  页面单文件、无外链；白名单、打码、清洗按约定工作。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
