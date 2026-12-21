#!/bin/sh
# tools/test-service.sh —— service.sh 的**契约测试**（dash 与 mksh 两端都该过）
#
# 覆盖：六条契约（非交互 / 环境钉死 / 幂等 / 先停后换 / 默认离线 / 状态+退出码）
#       + 两层布局（node 层复用、dsh 层切换、指针原子性）
#       + 版本闸门（ADR-026：回落 baked / 50 / invalid-installed / 非 rc 预发布默认拒 / 缺 manifest）
#       + 退出码 0/10/20/30/40/50
#
# 用法: sh tools/test-service.sh

set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SH_BIN=$(command -v sh)
ROOT=$(dirname "$HERE")
SVC="$ROOT/service.sh"

PASS=0
FAIL=0
_ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
_no() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }

run() {
    _desc=$1; _want=$2; shift 2
    _out=$("$@" 2>&1); _rc=$?
    if [ "$_rc" -eq "$_want" ]; then _ok "$_desc (rc=$_rc)"
    else _no "$_desc" "期望 rc=$_want 实得 rc=$_rc；输出: $_out"; fi
}

run_has() {
    _desc=$1; _want=$2; _needle=$3; shift 3
    _out=$("$@" 2>&1); _rc=$?
    if [ "$_rc" -eq "$_want" ] && printf '%s' "$_out" | grep -q -- "$_needle"; then
        _ok "$_desc (rc=$_rc)"
    else
        _no "$_desc" "期望 rc=$_want 且含 '$_needle'；实得 rc=$_rc；输出: $_out"
    fi
}

T=$(mktemp -d /tmp/dsh-svc-test.XXXXXX)
export DSH_ROOT="$T"
export DSH_RUNTIME=fake
# 本容器同时能看见 /system/bin，不覆盖则每条命令都走 Android toybox（慢且带 linker 噪声）
export DSH_PATH_OVERRIDE=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
SVC_RUN() { sh "$SVC" "$@"; }

# 造一个最小层：目录树 -> tar.gz -> 旁挂 json（含 sha256）
make_layer() { # $1=kind(node|dsh) $2=version $3=outdir —— 按 payload 规范：归档内 <kind>.meta.json + 旁挂清单
    _k=$1; _v=$2; _o=$3
    _tmp=$(mktemp -d)
    mkdir -p "$_tmp/bin"
    printf '#!/bin/sh\necho stub-%s\n' "$_k" >"$_tmp/bin/stub"
    chmod +x "$_tmp/bin/stub"
    if [ "$_k" = "node" ]; then
        printf '{"schema":1,"layer":"node","created_at":1704067200,"version":"%s","pnpm":"11.28.5"}\n' "$_v" >"$_tmp/node.meta.json"
    else
        printf '{"schema":1,"layer":"dsh","created_at":1704067200,"baked":"%s","distro":{"name":"ubuntu","release":"noble","version":"24.04","libc":"glibc"}}\n' "$_v" >"$_tmp/dsh.meta.json"
    fi
    (cd "$_tmp" && tar -czf "$_o/$_k-$_v.tar.gz" .)
    _sum=$(sha256sum "$_o/$_k-$_v.tar.gz" | cut -d' ' -f1)
    if [ "$_k" = "node" ]; then
        printf '{"schema":1,"layer":"node","version":"%s","pnpm":"11.28.5","sha256":"%s"}\n' "$_v" "$_sum" >"$_o/node.json"
    else
        printf '{"schema":1,"layer":"dsh","baked":"%s","sha256":"%s"}\n' "$_v" "$_sum" >"$_o/dsh.json"
    fi
    rm -rf "$_tmp"
}

echo "== 0) 准备"
PKG=$(mktemp -d /tmp/dsh-pkg.XXXXXX)
make_layer node 24.19.0 "$PKG"
make_layer dsh 0.2.0-rc.2 "$PKG"
ls "$PKG" | sed 's/^/   /'

echo
echo "== 1) 空环境：status 正常、start 因层缺失被拒"
run_has "status 报 bootstrap: idle" 0 "bootstrap : idle" SVC_RUN status
run_has "status 报 node: missing" 0 "node      : missing" SVC_RUN status
run_has "无层时 start -> 30" 30 "未就绪" SVC_RUN start
run "install 无参数 -> 30" 30 SVC_RUN install
run "未知动词 -> 2" 2 SVC_RUN 不存在
# 只读动词与未知动词：一个目录都不建（diag 的只读契约，审计 #11）
_ro="$T/RO"
for _v in status diag logs help 不存在; do
    DSH_ROOT="$_ro" sh "$SVC" "$_v" >/dev/null 2>&1
done
if [ ! -e "$_ro" ]; then
    _ok "status / diag / logs / help / 未知动词都不建目录"
else
    _no "只读动词建出了目录" "$(cd "$_ro" && find . | sort | tr '\n' ' ')"
fi
# 生产默认：不传 DSH_RUNTIME 时必须是 real（开机钩子就不传）
_out=$( ( unset DSH_RUNTIME; sh "$SVC" status ) 2>&1 )
if printf '%s' "$_out" | grep -q 'runtime   : real'; then
    _ok "不传 DSH_RUNTIME 时默认 real"
else
    _no "默认运行时应为 real" "$_out"
fi
# 回归：测试缝变量在真机上不存在，set -u 下也必须能跑（曾把 ${DSH_PATH_OVERRIDE:-} 写成字面量 @@{...}）
_out=$( ( unset DSH_PATH_OVERRIDE; "$SH_BIN" "$SVC" help ) 2>&1 ); _rc=$?
if [ "$_rc" -eq 0 ] && printf '%s' "$_out" | grep -q 'DSH_SERVICE_HELP'; then
    _ok "help 不依赖 DSH_PATH_OVERRIDE（set -u 安全）"
else
    _no "help 不依赖 DSH_PATH_OVERRIDE" "rc=$_rc: $_out"
fi

echo
echo "== 2) 投递两层（离线路径）"
run "install node 层 -> 0" 0 SVC_RUN install "$PKG/node-24.19.0.tar.gz"
run "install node 清单 -> 0" 0 SVC_RUN install "$PKG/node.json"
run "install dsh 层 -> 0" 0 SVC_RUN install "$PKG/dsh-0.2.0-rc.2.tar.gz"
run "install dsh 清单 -> 0" 0 SVC_RUN install "$PKG/dsh.json"
run "bootstrap --offline -> 0" 0 SVC_RUN bootstrap --offline
if [ -f "$T/base/node/.layer" ] && [ -f "$T/base/dsh-0.2.0-rc.2/.layer" ]; then
    _ok "两层目录都就位（base/node · base/dsh-0.2.0-rc.2）"
else
    _no "两层目录" "$(ls "$T/base" 2>/dev/null)"
fi
if [ "$(cat "$T/active" 2>/dev/null)" = "0.2.0-rc.2" ]; then
    _ok "active 指针 = 0.2.0-rc.2"
else
    _no "active 指针" "实得: $(cat "$T/active" 2>/dev/null || echo 无)"
fi
run_has "bootstrap 第二次 -> 10" 10 "already ready" SVC_RUN bootstrap --offline
# 回归：注释行丢了 # 就变成一条找不到的命令（真机 2026-12-18：mksh 报「相同: inaccessible or not found」，
# 开机自举每次都打一行噪声，测试却只看 rc 与关键字、照样全绿）。壳的输出必须干净。
_stray() { printf '%s' "$1" | grep -E 'not found|inaccessible'; }
_out=$(sh "$SVC" bootstrap --offline 2>&1); _rc=$?
if [ "$_rc" -eq 10 ] && [ -z "$(_stray "$_out")" ]; then
    _ok "已就绪时再自举：输出里没有「找不到命令」"
else
    _no "自举输出里有「找不到命令」" "rc=$_rc；$_out"
fi

echo
echo "== 2.1) install：只看文件名；先拷后轮换，拷失败 inbox 不动（审计 #18） =="
mkdir -p "$PKG/node-stuff"
cp "$PKG/dsh-0.2.0-rc.2.tar.gz" "$PKG/node-stuff/dsh-0.2.0-rc.2.tar.gz"
printf '{}\n' >"$PKG/whatever.json"
run "随便一个 json -> 30" 30 SVC_RUN install "$PKG/whatever.json"
run_has "路径里带 node- 的 dsh 层 -> 按文件名认作 dsh" 0 "dsh-0.2.0-rc.2.tar.gz -> inbox" SVC_RUN install "$PKG/node-stuff/dsh-0.2.0-rc.2.tar.gz"
if [ -f "$T/inbox/node-24.19.0.tar.gz" ]; then
    _ok "装 dsh 层没有误删 inbox 里的 node 层"
else
    _no "node 层被误删" "$(ls -A "$T/inbox" | tr '\n' ' ')"
fi
_out=$(DSH_FAULT=copy sh "$SVC" install "$PKG/node-24.19.0.tar.gz" 2>&1); _rc=$?
if [ "$_rc" -eq 30 ] && [ -f "$T/inbox/node-24.19.0.tar.gz" ] && [ -z "$(ls "$T/inbox"/.incoming-* 2>/dev/null)" ]; then
    _ok "拷贝失败 -> 30，inbox 里的旧 tarball 原封不动"
else
    _no "拷贝失败后 inbox 被清空" "rc=$_rc；inbox: $(ls -A "$T/inbox" | tr '\n' ' ')"
fi

echo
echo "== 2.2) 校验链：旁挂清单、归档内 meta、manifest.layers 缺一不可 =="
chain_setup() {
    CHAIN_T=$(mktemp -d /tmp/dsh-chain.XXXXXX)
    CHAIN_P=$(mktemp -d /tmp/dsh-chainpkg.XXXXXX)
    make_layer node 24.19.0 "$CHAIN_P"
    make_layer dsh 0.2.0-rc.2 "$CHAIN_P"
    printf '{"schema":1,"baked":"0.2.0-rc.2","floor":"0.2.0-rc.2"}\n' >"$CHAIN_T/manifest.json"
    for f in node-24.19.0.tar.gz node.json dsh-0.2.0-rc.2.tar.gz dsh.json; do
        DSH_ROOT="$CHAIN_T" sh "$SVC" install "$CHAIN_P/$f" >/dev/null 2>&1
    done
}
chain_run() { _co=$(DSH_ROOT="$CHAIN_T" sh "$SVC" bootstrap --offline 2>&1); _crc=$?; }
chain_expect() { # $1=描述 $2=期望rc $3=期望串
    if [ "$_crc" -eq "$2" ] && printf '%s' "$_co" | grep -q -- "$3"; then
        _ok "$1 (rc=$_crc)"
    else
        _no "$1" "期望 rc=$2 且含 '$3'；实得 rc=$_crc；$_co"
    fi
    rm -rf "$CHAIN_T" "$CHAIN_P" 2>/dev/null || true
}
chain_layers_manifest() { # $1=dsh 层在清单里的哈希（测试里可故意写错）
    _ns=$(sha256sum "$CHAIN_P/node-24.19.0.tar.gz" | cut -d' ' -f1)
    printf '{"schema":1,"baked":"0.2.0-rc.2","floor":"0.2.0-rc.2","layers":{"base/node":"sha256:%s","base/dsh-0.2.0-rc.2":"sha256:%s"}}\n' \
        "$_ns" "$1" >"$CHAIN_T/manifest.json"
}

chain_setup; chain_run; chain_expect "四个文件齐全 -> 0" 0 "bootstrap 完成"
chain_setup; rm -f "$CHAIN_T/inbox/node.json"; chain_run; chain_expect "缺 node.json -> 30" 30 "缺旁挂清单"
chain_setup; rm -f "$CHAIN_T/inbox/dsh.json"; chain_run; chain_expect "缺 dsh.json -> 30" 30 "缺旁挂清单"
chain_setup
sed -i 's/"sha256":"[0-9a-f]*"/"sha256":"0000000000000000000000000000000000000000000000000000000000000000"/' "$CHAIN_T/inbox/dsh.json"
chain_run; chain_expect "旁挂 sha256 不符 -> 30" 30 "校验失败"
chain_setup
sed -i 's/"schema":1/"schema":2/' "$CHAIN_T/inbox/node.json"
chain_run; chain_expect "旁挂 schema 不认识 -> 30" 30 "不认识"
# 归档里没有 meta.json（旁挂清单按新 tarball 重算，① 过得去，卡在 ②）
chain_setup
_ct=$(mktemp -d); mkdir -p "$_ct/bin"; echo stub >"$_ct/bin/stub"
(cd "$_ct" && tar -czf "$CHAIN_T/inbox/node-24.19.0.tar.gz" .); rm -rf "$_ct"
printf '{"schema":1,"layer":"node","version":"24.19.0","pnpm":"11.28.5","sha256":"%s"}\n' \
    "$(sha256sum "$CHAIN_T/inbox/node-24.19.0.tar.gz" | cut -d' ' -f1)" >"$CHAIN_T/inbox/node.json"
chain_run; chain_expect "归档里没有 node.meta.json -> 30" 30 "meta.json"
# 归档内 meta 与旁挂清单不一致（同一个 tarball，清单里的版本被改过）
chain_setup
sed -i 's/"version":"24.19.0"/"version":"24.19.1"/' "$CHAIN_T/inbox/node.json"
chain_run; chain_expect "meta 与清单不一致 -> 30" 30 "不一致"
# manifest.layers
chain_setup
chain_layers_manifest "$(sha256sum "$CHAIN_P/dsh-0.2.0-rc.2.tar.gz" | cut -d' ' -f1)"
chain_run; chain_expect "manifest.layers 对得上 -> 0" 0 "manifest.layers 一致"
chain_setup
chain_layers_manifest "1111111111111111111111111111111111111111111111111111111111111111"
chain_run; chain_expect "manifest.layers 不符 -> 30" 30 "manifest.layers 不符"
chain_setup
printf '{"schema":1,"baked":"0.2.0-rc.2","floor":"0.2.0-rc.2","layers":{"base/node":"REPLACE_ME","base/dsh-0.2.0-rc.2":"REPLACE_ME"}}\n' >"$CHAIN_T/manifest.json"
chain_run; chain_expect "manifest.layers 是 REPLACE_ME -> 0（跳过并明说）" 0 "跳过清单比对"
chain_setup
chain_layers_manifest "1111111111111111111111111111111111111111111111111111111111111111"
sed -i 's/"layers":{/"guards":{"verify_layer_hashes":false},"layers":{/' "$CHAIN_T/manifest.json"
chain_run; chain_expect "guards.verify_layer_hashes=false -> 0" 0 "bootstrap 完成"

echo
echo "== 2.3) 版本号要拼进路径：带 / 的一律不认（审计 #16） =="
# 把归档内 meta 与旁挂清单一起改成坏版本（② 对得上，放行到版本号校验这一步）
chain_bad_ver() { # $1=kind(node|dsh) $2=坏版本
    _bv=$2
    _ct=$(mktemp -d); mkdir -p "$_ct/bin"; echo stub >"$_ct/bin/stub"
    if [ "$1" = node ]; then
        printf '{"schema":1,"layer":"node","created_at":1704067200,"version":"%s","pnpm":"11.28.5"}\n' "$_bv" >"$_ct/node.meta.json"
        _tar="$CHAIN_T/inbox/node-24.19.0.tar.gz"; _j="$CHAIN_T/inbox/node.json"; _k='"version"'
    else
        printf '{"schema":1,"layer":"dsh","created_at":1704067200,"baked":"%s","distro":{"name":"ubuntu","release":"noble","version":"24.04","libc":"glibc"}}\n' "$_bv" >"$_ct/dsh.meta.json"
        _tar="$CHAIN_T/inbox/dsh-0.2.0-rc.2.tar.gz"; _j="$CHAIN_T/inbox/dsh.json"; _k='"baked"'
    fi
    (cd "$_ct" && tar -czf "$_tar" .); rm -rf "$_ct"
    sed -i "s#$_k:\"[^\"]*\"#$_k:\"$_bv\"#" "$_j"
    sed -i "s#\"sha256\":\"[0-9a-f]*\"#\"sha256\":\"$(sha256sum "$_tar" | cut -d' ' -f1)\"#" "$_j"
}
chain_setup; chain_bad_ver dsh '0.2.0-rc.2/../../evil'; chain_run
if [ "$_crc" -eq 30 ] && [ ! -e "$CHAIN_T/evil" ] && printf '%s' "$_co" | grep -q 'baked 不是合法版本号'; then
    _ok "dsh.json 的 baked 带 ../ -> 30，DSH_ROOT 外面没多出东西"
else
    _no "baked 带 ../" "rc=$_crc；evil 存在=$([ -e "$CHAIN_T/evil" ] && echo yes || echo no)；$_co"
fi
rm -rf "$CHAIN_T" "$CHAIN_P" 2>/dev/null || true
# 更坏的一种：旧层在的时候，promote_layer 会把 base/dsh-<前缀> 整个 mv 到 DSH_ROOT 外面去
chain_setup; chain_run        # 先正常装上，base/dsh-0.2.0-rc.2 存在
chain_bad_ver dsh '0.2.0-rc.2/../../evil'; chain_run
if [ "$_crc" -eq 30 ] && [ -d "$CHAIN_T/base/dsh-0.2.0-rc.2" ] && [ ! -e "$CHAIN_T/evil.old" ] && [ ! -e "$CHAIN_T/evil" ]; then
    _ok "旧层在 + baked 带 ../ -> 30，旧层原封不动、没被 mv 走"
else
    _no "旧层被 mv 走" "rc=$_crc；旧层在=$([ -d "$CHAIN_T/base/dsh-0.2.0-rc.2" ] && echo yes || echo no)；evil.old 存在=$([ -e "$CHAIN_T/evil.old" ] && echo yes || echo no)；$_co"
fi
rm -rf "$CHAIN_T" "$CHAIN_P" 2>/dev/null || true
chain_setup; chain_bad_ver node 'x/y'; chain_run; chain_expect "node.json 的 version 带 / -> 30" 30 "version 不是合法版本号"
chain_setup; chain_bad_ver dsh ''; chain_run; chain_expect "dsh.json 没有 baked -> 30（不再拿文件名猜）" 30 "baked 不是合法版本号"

echo "== 2.4) active 指针里不是版本号：start 拒绝、status 说清楚 =="
printf '../../etc\n' >"$T/active"
run_has "active 指针带 ../ -> start 30" 30 "不是版本号" SVC_RUN start
run_has "status 报 invalid（不是版本号）" 0 "invalid（不是版本号）" SVC_RUN status
printf '%s\n' "0.2.0-rc.2" >"$T/active"      # 装回去，后面的小节还要用

echo
echo "== 2.5) 版本闸门：放一份 manifest（baked = 当前 active）"
cat >"$T/manifest.json" <<EOF
{"schema":1,"baked":"0.2.0-rc.2","baked_seq":1,"floor":"0.2.0-rc.2"}
EOF
run_has "status 报版本闸门 ok" 0 "ok (baked)" SVC_RUN status

echo
echo "== 3) 幂等矩阵（契约③）"
run "start -> 0" 0 SVC_RUN start
if [ -s "$T/run/dsh.pid.stamp" ] && [ "$(cat "$T/run/dsh.pid.stamp")" = "$(awk '{print $22}' "/proc/$(cat "$T/run/dsh.pid")/stat" 2>/dev/null)" ]; then
    _ok "落盘的进程启动时刻与进程一致"
else
    _no "启动时刻 stamp" "$(cat "$T/run/dsh.pid.stamp" 2>/dev/null || echo 无)"
fi
run_has "start 第二次 -> 10" 10 "already running" SVC_RUN start
run_has "status 报 running + node ok" 0 "node      : ok" SVC_RUN status
run "stop -> 0" 0 SVC_RUN stop
if [ ! -e "$T/run/dsh.pid" ] && [ ! -e "$T/run/dsh.pid.stamp" ]; then
    _ok "stop 清掉 pid 与 stamp"
else
    _no "stop 清理" "$(ls "$T/run")"
fi
run_has "stop 第二次 -> 10" 10 "already stopped" SVC_RUN stop
run "restart -> 0" 0 SVC_RUN restart
run "restart 第二次 -> 0（幂等）" 0 SVC_RUN restart
SVC_RUN stop >/dev/null 2>&1

echo
echo "== 3.5) PID 文件必须验身份：PID 被复用 / 跨重启残留时，不许误判、不许杀错 =="
# 一个无关进程（自己的进程组）：把它的 pid 写进 dsh.pid，stamp 故意对不上
setsid sleep 300 >/dev/null 2>&1 &
_VICTIM=$!
sleep 1
printf '%s\n' "$_VICTIM" >"$T/run/dsh.pid"
printf '1\n' >"$T/run/dsh.pid.stamp"
run_has "PID 被复用：start 不该报 already running" 0 "started" SVC_RUN start
if kill -0 "$_VICTIM" 2>/dev/null; then
    _ok "start 没有碰无关进程"
else
    _no "start 杀了无关进程" "pid=$_VICTIM"
fi
SVC_RUN stop >/dev/null 2>&1
# 再把 dsh.pid 换成那个无关进程，模拟「stop 时 PID 已被复用」
printf '%s\n' "$_VICTIM" >"$T/run/dsh.pid"
printf '1\n' >"$T/run/dsh.pid.stamp"
SVC_RUN stop >/dev/null 2>&1
if kill -0 "$_VICTIM" 2>/dev/null; then
    _ok "stop 没有杀无关进程"
else
    _no "stop 杀了无关进程" "pid=$_VICTIM"
fi
kill "$_VICTIM" 2>/dev/null || true
# 指向已死进程的旧记录（崩溃 / 重启后）：start 正常起
printf '999999\n' >"$T/run/dsh.pid"
printf '1\n' >"$T/run/dsh.pid.stamp"
run "PID 文件指向已死进程：start -> 0" 0 SVC_RUN start
SVC_RUN stop >/dev/null 2>&1

echo
echo "== 3.6) 进程自己没了之后 stop：运行态文件照样要清（token 不能留在盘上）=="
SVC_RUN start >/dev/null 2>&1
kill -9 "$(cat "$T/run/dsh.pid")" 2>/dev/null
sleep 1
printf '{"schema":1,"port":45037,"token":"SECRET","pid":1,"runtime":"fake"}\n' >"$T/run/dsh.json"
run_has "进程已死：stop -> 10" 10 "already stopped" SVC_RUN stop
if [ ! -e "$T/run/dsh.json" ] && [ ! -e "$T/run/dsh.pid" ] && [ ! -e "$T/run/dsh.pid.stamp" ]; then
    _ok "stop 清掉 dsh.json（含 token）与 pid 文件"
else
    _no "stop 清理" "$(ls "$T/run")"
fi
# real 运行时同理：没有进程时也要走卸载（这里没有真挂载，umount 失败被吞掉，回 10）
_out=$(DSH_RUNTIME=real DSH_CONTAINER_ROOTFS="$T/notroot" sh "$SVC" stop 2>&1); _rc=$?
if [ "$_rc" -eq 10 ]; then
    _ok "real 运行时无进程：stop -> 10（走卸载路径）"
else
    _no "real 运行时无进程 stop" "rc=$_rc: $_out"
fi

echo
echo "== 4) 环境钉死（契约②）"
_out=$(HOME=/bogus PATH=/nonexistent "$SH_BIN" "$SVC" status 2>&1)
if printf '%s' "$_out" | grep -q 'path      : /usr/local/sbin\|path      : /system/bin' \
   && ! printf '%s' "$_out" | grep -q '/nonexistent'; then
    _ok "PATH 不继承调用者"
else
    _no "PATH 钉死" "$_out"
fi
if printf '%s' "$_out" | grep -q "home      : $T/run"; then
    _ok "HOME 指向模块域"
else
    _no "HOME 钉死" "$_out"
fi

echo
echo "== 5) 非交互（契约①）：stdin 挂着不动的管道也不该阻塞"
( sleep 30 | timeout 5 sh "$SVC" status >/dev/null 2>&1 )
if [ $? -eq 0 ]; then _ok "stdin 被钉住时不阻塞"; else _no "非交互" "超时或被读走"; fi

echo
echo "== 6) 两层复用：换 DSH 版本时 Node 层不该重装（不删 bootstrap.json 也得换得动）"
_node_layer=$(cat "$T/base/node/.layer" 2>/dev/null)
make_layer dsh 0.2.1-rc.2 "$PKG"
SVC_RUN install "$PKG/dsh-0.2.1-rc.2.tar.gz" >/dev/null 2>&1
SVC_RUN install "$PKG/dsh.json" >/dev/null 2>&1
# 不删 run/bootstrap.json：state 还是 ready，靠 inbox 与已装层的哈希对账判断「有新版本待自举」
_out=$(sh "$SVC" bootstrap --offline 2>&1); _rc=$?
if [ "$_rc" -eq 0 ] && printf '%s' "$_out" | grep -q '复用'; then
    _ok "Node 层被复用（两层的收益）"
else
    _no "Node 层复用" "rc=$_rc；$_out"
fi
if [ -z "$(_stray "$_out")" ]; then
    _ok "重新自举（inbox 与已装层不同）：输出里没有「找不到命令」"
else
    _no "重新自举输出里有「找不到命令」" "$_out"
fi
if [ "$(cat "$T/base/node/.layer" 2>/dev/null)" = "$_node_layer" ]; then
    _ok "Node 层的 .layer 一个字节都没被改写（复用不重写）"
else
    _no "Node 层标记" ".layer 被改写：$_node_layer → $(cat "$T/base/node/.layer" 2>/dev/null)"
fi
if [ "$(cat "$T/active" 2>/dev/null)" = "0.2.1-rc.2" ]; then
    _ok "active 切到 0.2.1-rc.2"
else
    _no "active 切换" "实得 $(cat "$T/active" 2>/dev/null)"
fi

echo
echo "== 6.1) Node 层复用要看内容：同版本、不同哈希 → 重装（不是复用）=="
# 真机 2026-12-17：1.0.27.3 给 node 层加了 libatomic.so.1，版本号没动。旧实现只看版本号就「复用」，
# 还把 .layer 的 sha256 改写成新 tarball 的哈希 —— 新层永远换不上，之后永远 already ready，
# 已装旧 node 层的设备刷 1.0.28.3 后容器因缺 libatomic 起不来。
PKG6=$(mktemp -d /tmp/dsh-pkg6.XXXXXX)
_t6=$(mktemp -d)
mkdir -p "$_t6/bin" "$_t6/lib"
printf '#!/bin/sh\necho stub-node\n' >"$_t6/bin/stub"
chmod +x "$_t6/bin/stub"
printf 'fake libatomic\n' >"$_t6/lib/libatomic.so.1"
printf '{"schema":1,"layer":"node","created_at":1704067200,"version":"24.19.0","pnpm":"11.28.5"}\n' >"$_t6/node.meta.json"
(cd "$_t6" && tar -czf "$PKG6/node-24.19.0.tar.gz" .)
printf '{"schema":1,"layer":"node","version":"24.19.0","pnpm":"11.28.5","sha256":"%s"}\n' \
    "$(sha256sum "$PKG6/node-24.19.0.tar.gz" | cut -d' ' -f1)" >"$PKG6/node.json"
rm -rf "$_t6"
_layer_sha() { sed -n 's/.*"sha256":"\([0-9a-f]*\)".*/\1/p' "$T/base/node/.layer" 2>/dev/null; }
SVC_RUN install "$PKG6/node-24.19.0.tar.gz" >/dev/null 2>&1
SVC_RUN install "$PKG6/node.json" >/dev/null 2>&1
_out=$(sh "$SVC" bootstrap --offline 2>&1); _rc=$?
if [ "$_rc" -eq 0 ] && printf '%s' "$_out" | grep -q '重装' && ! printf '%s' "$_out" | grep -q '复用'; then
    _ok "同版本、不同哈希：Node 层重装（没有复用）"
else
    _no "同版本不同哈希没重装" "rc=$_rc；$_out"
fi
if [ -f "$T/base/node/lib/libatomic.so.1" ] \
   && [ "$(_layer_sha)" = "$(sha256sum "$PKG6/node-24.19.0.tar.gz" | cut -d' ' -f1)" ]; then
    _ok "装上的是 inbox 里那份新层（lib/ 在、.layer 的 sha256 = 新 tarball）"
else
    _no "新层没装上" ".layer: $(cat "$T/base/node/.layer" 2>/dev/null)；base/node: $(ls "$T/base/node" 2>/dev/null | tr '\n' ' ')"
fi
run_has "再自举一次 -> 10（新层已对账）" 10 "already ready" SVC_RUN bootstrap --offline
# 换回原来那份（版本还是 24.19.0，哈希又不同）：照样重装，lib/ 不该留在层里
SVC_RUN install "$PKG/node-24.19.0.tar.gz" >/dev/null 2>&1
SVC_RUN install "$PKG/node.json" >/dev/null 2>&1
_out=$(sh "$SVC" bootstrap --offline 2>&1); _rc=$?
if [ "$_rc" -eq 0 ] && [ ! -e "$T/base/node/lib/libatomic.so.1" ] \
   && [ "$(_layer_sha)" = "$(sha256sum "$PKG/node-24.19.0.tar.gz" | cut -d' ' -f1)" ]; then
    _ok "换回原来的 tarball：哈希不同，照样重装"
else
    _no "换回原层没重装" "rc=$_rc；$_out"
fi
run_has "恢复后幂等 -> 10" 10 "already ready" SVC_RUN bootstrap --offline
rm -rf "$PKG6" 2>/dev/null || true

echo
echo "== 6.2) ssh 层是可选的：inbox 里有就按同一套校验链装（版本 + 哈希都对得上才复用），没有就不算缺件 =="
# ADR-033：sshd 单独一层（dropbear + sftp-server + 两个 libtom*）。老设备上没有这一层，DSH 照常跑。
T11=$(mktemp -d /tmp/dsh-sshboot.XXXXXX)
PKG11=$(mktemp -d /tmp/dsh-sshpkg.XXXXXX)
PKG11B=$(mktemp -d /tmp/dsh-sshpkgb.XXXXXX)
PKG11C=$(mktemp -d /tmp/dsh-sshpkgc.XXXXXX)
ssh_layer() { # $1=outdir $2=版本 $3=多余文件的内容（用来换一个哈希）
    _sl=$(mktemp -d)
    mkdir -p "$_sl/bin" "$_sl/lib"
    for _f in bin/dropbear bin/dropbearkey; do printf '#!/bin/sh\necho stub\n' >"$_sl/$_f"; chmod +x "$_sl/$_f"; done
    printf 'stub\n' >"$_sl/bin/sftp-server"
    printf 'stub\n' >"$_sl/lib/libtomcrypt.so.1"; printf 'stub\n' >"$_sl/lib/libtommath.so.1"
    printf '{"schema":1,"layer":"ssh","created_at":1704067200,"version":"%s"}\n' "$2" >"$_sl/ssh.meta.json"
    [ -n "${3:-}" ] && printf '%s\n' "$3" >"$_sl/EXTRA"
    (cd "$_sl" && tar -czf "$1/ssh-$2.tar.gz" .)
    printf '{"schema":1,"layer":"ssh","version":"%s","sha256":"%s"}\n' "$2" "$(sha256sum "$1/ssh-$2.tar.gz" | cut -d' ' -f1)" >"$1/ssh.json"
    rm -rf "$_sl"
}
_ssh_sha_of() { sed -n 's/.*"sha256":"\([0-9a-f]*\)".*/\1/p' "$T11/base/ssh/.layer" 2>/dev/null; }
B11() { DSH_ROOT="$T11" sh "$SVC" bootstrap --offline 2>&1; }
make_layer node 24.19.0 "$PKG11"; make_layer dsh 0.2.0-rc.2 "$PKG11"
ssh_layer "$PKG11" 1.0.0 ""; ssh_layer "$PKG11B" 1.0.0 "另一个内容"; ssh_layer "$PKG11C" 1.0.0 "第三个内容"
printf '{"schema":1,"baked":"0.2.0-rc.2","baked_seq":1,"floor":"0.2.0-rc.2"}\n' >"$T11/manifest.json"
for _f in node-24.19.0.tar.gz node.json dsh-0.2.0-rc.2.tar.gz dsh.json; do
    DSH_ROOT="$T11" sh "$SVC" install "$PKG11/$_f" >/dev/null 2>&1
done
# (a) 没有 ssh 层：照常自举成功，明说 sshd 不会起
_out=$(B11); _rc=$?
if [ "$_rc" -eq 0 ] && printf '%s' "$_out" | grep -q 'sshd 不会起' && [ ! -e "$T11/base/ssh" ]; then
    _ok "inbox 里没有 ssh 层：bootstrap 照样 0，base/ssh 不建"
else
    _no "没有 ssh 层时自举不对" "rc=$_rc: $_out"
fi
# (b) 投递 ssh 层（tarball + 旁挂清单）：装上，.layer 记版本与 sha256
DSH_ROOT="$T11" sh "$SVC" install "$PKG11/ssh-1.0.0.tar.gz" >/dev/null 2>&1
DSH_ROOT="$T11" sh "$SVC" install "$PKG11/ssh.json" >/dev/null 2>&1
_sha_a=$(sha256sum "$PKG11/ssh-1.0.0.tar.gz" | cut -d' ' -f1)
_out=$(B11); _rc=$?
if [ "$_rc" -eq 0 ] && [ -x "$T11/base/ssh/bin/dropbear" ] && [ "$(_ssh_sha_of)" = "$_sha_a" ] \
   && [ "$(sed -n 's/.*"version":"\([^"]*\)".*/\1/p' "$T11/base/ssh/.layer")" = "1.0.0" ] \
   && printf '%s' "$_out" | grep -q 'ssh=1.0.0'; then
    _ok "投递 ssh 层后：装进 base/ssh，.layer 记版本与 sha256"
else
    _no "ssh 层没装上" "rc=$_rc: $_out"
fi
# (c) 再自举：inbox 与已装一致 → already-ready（10）
_out=$(B11); _rc=$?
if [ "$_rc" -eq 10 ]; then _ok "再自举：already-ready（10）"; else _no "再自举不是 10" "rc=$_rc: $_out"; fi
# (d) 同版本、不同哈希 → 重装（与 Node 层同一个规矩）
DSH_ROOT="$T11" sh "$SVC" install "$PKG11B/ssh-1.0.0.tar.gz" >/dev/null 2>&1
DSH_ROOT="$T11" sh "$SVC" install "$PKG11B/ssh.json" >/dev/null 2>&1
_sha_b=$(sha256sum "$PKG11B/ssh-1.0.0.tar.gz" | cut -d' ' -f1)
_out=$(B11); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$_sha_b" != "$_sha_a" ] && [ "$(_ssh_sha_of)" = "$_sha_b" ] && [ -f "$T11/base/ssh/EXTRA" ]; then
    _ok "同版本、不同哈希：重装（.layer 换成新哈希，层里是新内容）"
else
    _no "同版本不同哈希没重装" "rc=$_rc a=$_sha_a b=$_sha_b: $_out"
fi
# (e) 旁挂清单的 sha256 对不上 → 30。tarball 得先换成没装过的那份（否则与已装层一致，直接 already-ready）
DSH_ROOT="$T11" sh "$SVC" install "$PKG11C/ssh-1.0.0.tar.gz" >/dev/null 2>&1
sed 's/"sha256":"[0-9a-f]*"/"sha256":"0000"/' "$PKG11C/ssh.json" >"$T11/inbox/ssh.json"
_out=$(B11); _rc=$?
if [ "$_rc" -eq 30 ] && printf '%s' "$_out" | grep -q 'ssh 层校验失败' && [ "$(_ssh_sha_of)" = "$_sha_b" ]; then
    _ok "ssh 旁挂清单的 sha256 对不上 → 30，已装层没动"
else
    _no "ssh 旁挂清单对不上却没拒" "rc=$_rc: $_out"
fi
DSH_ROOT="$T11" sh "$SVC" install "$PKG11C/ssh.json" >/dev/null 2>&1
_sha_c=$(sha256sum "$PKG11C/ssh-1.0.0.tar.gz" | cut -d' ' -f1)
# (f) manifest.layers 写了 base/ssh：对不上 → 30；对得上 → 装上并明说一致；没写 → 跳过并明说
printf '{"schema":1,"baked":"0.2.0-rc.2","baked_seq":1,"floor":"0.2.0-rc.2","layers":{"base/ssh":"deadbeef"}}\n' >"$T11/manifest.json"
_out=$(B11); _rc=$?
if [ "$_rc" -eq 30 ] && printf '%s' "$_out" | grep -q 'ssh 层与 manifest.layers 不符'; then
    _ok "manifest.layers 的 base/ssh 对不上 → 30"
else
    _no "manifest.layers 的 base/ssh 对不上却没拒" "rc=$_rc: $_out"
fi
printf '{"schema":1,"baked":"0.2.0-rc.2","baked_seq":1,"floor":"0.2.0-rc.2","layers":{"base/ssh":"%s"}}\n' "$_sha_c" >"$T11/manifest.json"
_out=$(B11); _rc=$?
if [ "$_rc" -eq 0 ] && printf '%s' "$_out" | grep -q 'ssh 层 sha256 与 manifest.layers 一致' && [ "$(_ssh_sha_of)" = "$_sha_c" ]; then
    _ok "manifest.layers 的 base/ssh 对得上 → 0，装上并明说一致"
else
    _no "manifest.layers 的 base/ssh 对得上却没通过" "rc=$_rc: $_out"
fi
printf '{"schema":1,"baked":"0.2.0-rc.2","baked_seq":1,"floor":"0.2.0-rc.2"}\n' >"$T11/manifest.json"
DSH_ROOT="$T11" sh "$SVC" install "$PKG11B/ssh-1.0.0.tar.gz" >/dev/null 2>&1
DSH_ROOT="$T11" sh "$SVC" install "$PKG11B/ssh.json" >/dev/null 2>&1
_out=$(B11); _rc=$?
if [ "$_rc" -eq 0 ] && printf '%s' "$_out" | grep -q '没有 base/ssh' && [ "$(_ssh_sha_of)" = "$_sha_b" ]; then
    _ok "manifest.layers 里没有 base/ssh：跳过比对并明说，ssh 层照装"
else
    _no "manifest.layers 没有 base/ssh 时不对" "rc=$_rc: $_out"
fi
# (g) 装完把 tarball 拿走（省空间）：已装 ssh 层保留
rm -f "$T11/inbox/ssh-1.0.0.tar.gz"
_out=$(B11); _rc=$?
if [ "$_rc" -eq 10 ] && [ -x "$T11/base/ssh/bin/dropbear" ]; then
    _ok "inbox 里没有 ssh tarball：已装层保留，仍是 already-ready"
else
    _no "inbox 没有 ssh tarball 时不对" "rc=$_rc: $_out"
fi
# (h) 只剩 ssh 层（node / dsh 的 tarball 装完就删了）：node / dsh 一律不动，ssh 层单独装
rm -f "$T11/inbox"/node-*.tar.gz "$T11/inbox"/dsh-*.tar.gz
DSH_ROOT="$T11" sh "$SVC" install "$PKG11C/ssh-1.0.0.tar.gz" >/dev/null 2>&1
DSH_ROOT="$T11" sh "$SVC" install "$PKG11C/ssh.json" >/dev/null 2>&1
_nf=$(sha256sum "$T11/base/node/.layer" | cut -d' ' -f1)
_df=$(sha256sum "$T11/base/dsh-0.2.0-rc.2/.layer" | cut -d' ' -f1)
_out=$(B11); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$(_ssh_sha_of)" = "$_sha_c" ] && [ "$(cat "$T11/base/ssh/EXTRA" 2>/dev/null)" = "第三个内容" ] \
   && printf '%s' "$_out" | grep -q '只装了可选层' \
   && [ "$_nf" = "$(sha256sum "$T11/base/node/.layer" | cut -d' ' -f1)" ] \
   && [ "$_df" = "$(sha256sum "$T11/base/dsh-0.2.0-rc.2/.layer" | cut -d' ' -f1)" ]; then
    _ok "inbox 里只有 ssh 层：只装 ssh 层（0），node / dsh 两层没动"
else
    _no "inbox 里只有 ssh 层时不对" "rc=$_rc: $_out"
fi
# 换层成功后旧层（promote_layer 挪到 .old 的那份）当场清掉：这条链没有 prune_layers 收尾
if [ ! -e "$T11/base/ssh.old" ]; then
    _ok "只有可选层那条链换层后：旧层 base/ssh.old 不留"
else
    _no "换层后旧层还在" "$(ls -ld "$T11/base/ssh.old" 2>&1)"
fi
# (i) 再自举：ssh 层与 inbox 一致、node / dsh 不在 inbox → 10
_out=$(B11); _rc=$?
if [ "$_rc" -eq 10 ]; then _ok "只有 ssh 层且已一致：already-ready（10）"; else _no "只有 ssh 层且已一致时不是 10" "rc=$_rc: $_out"; fi
# (j) 只有 ssh 层、旁挂清单对不上 → 30；已装层与 bootstrap.json（node / dsh 的状态）都不动
DSH_ROOT="$T11" sh "$SVC" install "$PKG11/ssh-1.0.0.tar.gz" >/dev/null 2>&1
sed 's/"sha256":"[0-9a-f]*"/"sha256":"0000"/' "$PKG11/ssh.json" >"$T11/inbox/ssh.json"
_out=$(B11); _rc=$?
if [ "$_rc" -eq 30 ] && [ "$(_ssh_sha_of)" = "$_sha_c" ] \
   && [ "$(sed -n 's/.*"state":"\([^"]*\)".*/\1/p' "$T11/run/bootstrap.json")" = "ready" ]; then
    _ok "只有 ssh 层、旁挂清单对不上 → 30；已装层与 bootstrap.json 都没动"
else
    _no "只有 ssh 层时旁挂清单对不上却没拒" "rc=$_rc: $_out"
fi
# (k) 没就绪（bootstrap.json 不在）+ 只有 ssh 层 → 30 payload-missing（ssh 层不能顶替 node / dsh）
rm -f "$T11/run/bootstrap.json"
_out=$(B11); _rc=$?
if [ "$_rc" -eq 30 ] && printf '%s' "$_out" | grep -q 'payload-missing' && [ "$(_ssh_sha_of)" = "$_sha_c" ]; then
    _ok "没就绪 + 只有 ssh 层：payload-missing（30），ssh 层不顶替 node / dsh"
else
    _no "没就绪 + 只有 ssh 层时不对" "rc=$_rc: $_out"
fi
rm -rf "$T11" "$PKG11" "$PKG11B" "$PKG11C" 2>/dev/null || true

echo
echo "== 6.3) bridge 层也是可选层（ADR-034）：同一套校验链、同一套复用规矩、同样能单独装 =="
T15=$(mktemp -d /tmp/dsh-bridgeboot.XXXXXX)
PKG15=$(mktemp -d /tmp/dsh-bridgepkg.XXXXXX)
PKG15B=$(mktemp -d /tmp/dsh-bridgepkgb.XXXXXX)
bridge_layer() { # $1=outdir $2=版本 $3=多余文件的内容（用来换一个哈希）
    _bl=$(mktemp -d)
    mkdir -p "$_bl/lib" "$_bl/node_modules/@deepseek-ai/dsh-client-store" "$_bl/node_modules/zustand" "$_bl/node_modules/immer"
    printf '#!/bin/sh\nexit 0\n' >"$_bl/dsh-bridge"; chmod +x "$_bl/dsh-bridge"
    printf '// stub\n' >"$_bl/lib/index.mjs"
    for _p in "@deepseek-ai/dsh-client-store" zustand immer; do
        printf '{"name":"%s"}\n' "$_p" >"$_bl/node_modules/$_p/package.json"
    done
    printf '{"schema":1,"layer":"bridge","created_at":1704067200,"version":"%s"}\n' "$2" >"$_bl/bridge.meta.json"
    [ -n "${3:-}" ] && printf '%s\n' "$3" >"$_bl/EXTRA"
    (cd "$_bl" && tar -czf "$1/bridge-$2.tar.gz" .)
    printf '{"schema":1,"layer":"bridge","version":"%s","sha256":"%s"}\n' "$2" "$(sha256sum "$1/bridge-$2.tar.gz" | cut -d' ' -f1)" >"$1/bridge.json"
    rm -rf "$_bl"
}
_bridge_sha_of() { sed -n 's/.*"sha256":"\([0-9a-f]*\)".*/\1/p' "$T15/base/bridge/.layer" 2>/dev/null; }
B15() { DSH_ROOT="$T15" sh "$SVC" bootstrap --offline 2>&1; }
make_layer node 24.19.0 "$PKG15"; make_layer dsh 0.2.0-rc.2 "$PKG15"
bridge_layer "$PKG15" 1.0.0 ""; bridge_layer "$PKG15B" 1.0.0 "另一个内容"
printf '{"schema":1,"baked":"0.2.0-rc.2","baked_seq":1,"floor":"0.2.0-rc.2"}\n' >"$T15/manifest.json"
for _f in node-24.19.0.tar.gz node.json dsh-0.2.0-rc.2.tar.gz dsh.json; do
    DSH_ROOT="$T15" sh "$SVC" install "$PKG15/$_f" >/dev/null 2>&1
done
# (a) 没有 bridge 层：照常自举成功，明说桥接不可用
_out=$(B15); _rc=$?
if [ "$_rc" -eq 0 ] && printf '%s' "$_out" | grep -q '桥接不可用' && [ ! -e "$T15/base/bridge" ]; then
    _ok "inbox 里没有 bridge 层：bootstrap 照样 0，base/bridge 不建"
else
    _no "没有 bridge 层时自举不对" "rc=$_rc: $_out"
fi
# (b) 投递 bridge 层（tarball + 旁挂清单）：装上，.layer 记版本与 sha256
DSH_ROOT="$T15" sh "$SVC" install "$PKG15/bridge-1.0.0.tar.gz" >/dev/null 2>&1; _irc=$?
DSH_ROOT="$T15" sh "$SVC" install "$PKG15/bridge.json" >/dev/null 2>&1
_sha_a=$(sha256sum "$PKG15/bridge-1.0.0.tar.gz" | cut -d' ' -f1)
_out=$(B15); _rc=$?
if [ "$_irc" -eq 0 ] && [ "$_rc" -eq 0 ] && [ -x "$T15/base/bridge/dsh-bridge" ] && [ "$(_bridge_sha_of)" = "$_sha_a" ] \
   && [ "$(sed -n 's/.*"version":"\([^"]*\)".*/\1/p' "$T15/base/bridge/.layer")" = "1.0.0" ] \
   && printf '%s' "$_out" | grep -q 'bridge=1.0.0'; then
    _ok "投递 bridge 层后：装进 base/bridge，.layer 记版本与 sha256"
else
    _no "bridge 层没装上" "rc=$_rc: $_out"
fi
# (c) 再自举：inbox 与已装一致 → already-ready（10）
_out=$(B15); _rc=$?
if [ "$_rc" -eq 10 ]; then _ok "再自举：already-ready（10）"; else _no "再自举不是 10" "rc=$_rc: $_out"; fi
# (d) 同版本、不同哈希 → 重装
DSH_ROOT="$T15" sh "$SVC" install "$PKG15B/bridge-1.0.0.tar.gz" >/dev/null 2>&1
DSH_ROOT="$T15" sh "$SVC" install "$PKG15B/bridge.json" >/dev/null 2>&1
_sha_b=$(sha256sum "$PKG15B/bridge-1.0.0.tar.gz" | cut -d' ' -f1)
_out=$(B15); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$_sha_b" != "$_sha_a" ] && [ "$(_bridge_sha_of)" = "$_sha_b" ] && [ -f "$T15/base/bridge/EXTRA" ]; then
    _ok "同版本、不同哈希：重装（.layer 换成新哈希，层里是新内容）"
else
    _no "同版本不同哈希没重装" "rc=$_rc a=$_sha_a b=$_sha_b: $_out"
fi
# (e) 旁挂清单的 sha256 对不上 → 30，已装层没动（tarball 得先换成没装过的那份）
DSH_ROOT="$T15" sh "$SVC" install "$PKG15/bridge-1.0.0.tar.gz" >/dev/null 2>&1
sed 's/"sha256":"[0-9a-f]*"/"sha256":"0000"/' "$PKG15/bridge.json" >"$T15/inbox/bridge.json"
_out=$(B15); _rc=$?
if [ "$_rc" -eq 30 ] && printf '%s' "$_out" | grep -q 'bridge 层校验失败' && [ "$(_bridge_sha_of)" = "$_sha_b" ]; then
    _ok "bridge 旁挂清单的 sha256 对不上 → 30，已装层没动"
else
    _no "bridge 旁挂清单对不上却没拒" "rc=$_rc: $_out"
fi
DSH_ROOT="$T15" sh "$SVC" install "$PKG15/bridge.json" >/dev/null 2>&1
# (e2) 旁挂清单修好后再自举：装回 A，状态回到 ready（「只有 bridge 层」那条路要从 ready 出发；
# 上一条 30 已经把 bootstrap.json 写成 failed —— 那是主路径该有的样子）
_out=$(B15); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$(_bridge_sha_of)" = "$_sha_a" ]; then
    _ok "旁挂清单修好后再自举：装回原来的 bridge 层（0）"
else
    _no "旁挂清单修好后没装回来" "rc=$_rc: $_out"
fi
# (f) 只有 bridge 层（node / dsh 的 tarball 装完就删）：只装 bridge 层，本体不动；再自举 10
# inbox 里放的是另一份 bridge（哈希不同），否则与已装的一致、直接 already-ready
DSH_ROOT="$T15" sh "$SVC" install "$PKG15B/bridge-1.0.0.tar.gz" >/dev/null 2>&1
DSH_ROOT="$T15" sh "$SVC" install "$PKG15B/bridge.json" >/dev/null 2>&1
rm -f "$T15/inbox"/node-*.tar.gz "$T15/inbox"/dsh-*.tar.gz
_nf=$(sha256sum "$T15/base/node/.layer" | cut -d' ' -f1)
_df=$(sha256sum "$T15/base/dsh-0.2.0-rc.2/.layer" | cut -d' ' -f1)
_out=$(B15); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$(_bridge_sha_of)" = "$_sha_b" ] && [ -f "$T15/base/bridge/EXTRA" ] \
   && printf '%s' "$_out" | grep -q '只装了可选层' && printf '%s' "$_out" | grep -q 'bridge=1.0.0' \
   && [ "$_nf" = "$(sha256sum "$T15/base/node/.layer" | cut -d' ' -f1)" ] \
   && [ "$_df" = "$(sha256sum "$T15/base/dsh-0.2.0-rc.2/.layer" | cut -d' ' -f1)" ]; then
    _ok "inbox 里只有 bridge 层：只装 bridge 层（0），node / dsh 两层没动"
else
    _no "inbox 里只有 bridge 层时不对" "rc=$_rc: $_out"
fi
if [ ! -e "$T15/base/bridge.old" ]; then
    _ok "只有可选层那条链换层后：旧层 base/bridge.old 不留"
else
    _no "换层后旧层还在" "$(ls -ld "$T15/base/bridge.old" 2>&1)"
fi
_out=$(B15); _rc=$?
if [ "$_rc" -eq 10 ]; then _ok "只有 bridge 层且已一致：already-ready（10）"; else _no "只有 bridge 层且已一致时不是 10" "rc=$_rc: $_out"; fi
# (g) 装完把 tarball 拿走（省空间）：已装 bridge 层保留
rm -f "$T15/inbox/bridge-1.0.0.tar.gz"
_out=$(B15); _rc=$?
if [ "$_rc" -eq 10 ] && [ -x "$T15/base/bridge/dsh-bridge" ]; then
    _ok "inbox 里没有 bridge tarball：已装层保留，仍是 already-ready"
else
    _no "inbox 没有 bridge tarball 时不对" "rc=$_rc: $_out"
fi
rm -rf "$T15" "$PKG15" "$PKG15B" 2>/dev/null || true

echo
echo "== 6.4) 完整自举时 inbox 同时有 ssh 与 bridge 两层：各记各的版本号 =="
# 真机 2026-12-20：完整自举是「先验两层、再装两层」，opt_layer_install 当时读全局 _opt_ver（验完停在
# bridge 的版本），ssh 层的 .layer 被写成 bridge 的 1.0.1。修之前这一节的 (a)(b) 两条都红。
T17=$(mktemp -d /tmp/dsh-svc-test.XXXXXX)
PKG17=$(mktemp -d /tmp/dsh-pkg.XXXXXX)
PKG17B=$(mktemp -d /tmp/dsh-pkg.XXXXXX)
B17() { DSH_ROOT="$T17" sh "$SVC" bootstrap --offline 2>&1; }
_layer_ver() { sed -n 's/.*"version":"\([^"]*\)".*/\1/p' "$1/.layer" 2>/dev/null; }
_layer_sha() { sed -n 's/.*"sha256":"\([0-9a-f]*\)".*/\1/p' "$1/.layer" 2>/dev/null; }
make_layer node 24.19.0 "$PKG17"; make_layer dsh 0.2.0-rc.2 "$PKG17"
ssh_layer "$PKG17" 1.0.0 ""; bridge_layer "$PKG17" 1.0.1 ""
printf '{"schema":1,"baked":"0.2.0-rc.2","baked_seq":1,"floor":"0.2.0-rc.2"}\n' >"$T17/manifest.json"
for _f in node-24.19.0.tar.gz node.json dsh-0.2.0-rc.2.tar.gz dsh.json \
         ssh-1.0.0.tar.gz ssh.json bridge-1.0.1.tar.gz bridge.json; do
    DSH_ROOT="$T17" sh "$SVC" install "$PKG17/$_f" >/dev/null 2>&1
done
_ssh_sha=$(sha256sum "$PKG17/ssh-1.0.0.tar.gz" | cut -d' ' -f1)
_bridge_sha=$(sha256sum "$PKG17/bridge-1.0.1.tar.gz" | cut -d' ' -f1)
# (a) 首次完整自举：ssh 记 1.0.0、bridge 记 1.0.1，哈希各是各的
_out=$(B17); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$(_layer_ver "$T17/base/ssh")" = "1.0.0" ] && [ "$(_layer_sha "$T17/base/ssh")" = "$_ssh_sha" ] \
   && [ "$(_layer_ver "$T17/base/bridge")" = "1.0.1" ] && [ "$(_layer_sha "$T17/base/bridge")" = "$_bridge_sha" ] \
   && printf '%s' "$_out" | grep -q 'ssh=1.0.0 bridge=1.0.1'; then
    _ok "完整自举 + 两层可选层都在 inbox：ssh 记 1.0.0、bridge 记 1.0.1"
else
    _no "完整自举时可选层的版本号串了" "rc=$_rc ssh=$(_layer_ver "$T17/base/ssh") bridge=$(_layer_ver "$T17/base/bridge"): $_out"
fi
# (b) 换一份 ssh（同版本、不同内容）：只重装 ssh（仍是 1.0.0），bridge 复用（仍是 1.0.1）
ssh_layer "$PKG17B" 1.0.0 "另一个内容"
DSH_ROOT="$T17" sh "$SVC" install "$PKG17B/ssh-1.0.0.tar.gz" >/dev/null 2>&1
DSH_ROOT="$T17" sh "$SVC" install "$PKG17B/ssh.json" >/dev/null 2>&1
_ssh_sha_b=$(sha256sum "$PKG17B/ssh-1.0.0.tar.gz" | cut -d' ' -f1)
_out=$(B17); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$(_layer_ver "$T17/base/ssh")" = "1.0.0" ] && [ "$(_layer_sha "$T17/base/ssh")" = "$_ssh_sha_b" ] \
   && [ -f "$T17/base/ssh/EXTRA" ] \
   && [ "$(_layer_ver "$T17/base/bridge")" = "1.0.1" ] && [ "$(_layer_sha "$T17/base/bridge")" = "$_bridge_sha" ] \
   && printf '%s' "$_out" | grep -q 'bridge 层已是 1.0.1'; then
    _ok "完整自举 + 换 ssh：只重装 ssh（仍是 1.0.0），bridge 复用（仍是 1.0.1）"
else
    _no "完整自举换 ssh 时版本号串了" "rc=$_rc ssh=$(_layer_ver "$T17/base/ssh") bridge=$(_layer_ver "$T17/base/bridge"): $_out"
fi
# (c) 再自举：两层本体与两层可选层都与已装一致 → already-ready（10）
_out=$(B17); _rc=$?
if [ "$_rc" -eq 10 ]; then
    _ok "完整自举 + 两层可选层都在：一致时 already-ready（10）"
else
    _no "完整自举 + 两层可选层都在时不是 10" "rc=$_rc: $_out"
fi
# (d) 已经错标的层要能自愈：把 ssh 层的 .layer 版本号改错（哈希不动）再自举 —— 不能停在 already-ready，
#     ssh 被重装回 1.0.0，bridge 不动。只比哈希的话这一条永远 already-ready，版本号再也改不回来。
sed 's/"version":"1.0.0"/"version":"1.0.1"/' "$T17/base/ssh/.layer" >"$T17/base/ssh/.layer.tmp"
mv "$T17/base/ssh/.layer.tmp" "$T17/base/ssh/.layer"
_out=$(B17); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$(_layer_ver "$T17/base/ssh")" = "1.0.0" ] && [ "$(_layer_sha "$T17/base/ssh")" = "$_ssh_sha_b" ] \
   && [ "$(_layer_ver "$T17/base/bridge")" = "1.0.1" ] && [ "$(_layer_sha "$T17/base/bridge")" = "$_bridge_sha" ]; then
    _ok "ssh 层的版本号被写错后再自举：重装回 1.0.0，bridge 不动"
else
    _no "ssh 层版本号写错后没改回来" "rc=$_rc ssh=$(_layer_ver "$T17/base/ssh"): $_out"
fi
_out=$(B17); _rc=$?
if [ "$_rc" -eq 10 ]; then
    _ok "自愈之后再自举：already-ready（10）"
else
    _no "自愈之后不是 10" "rc=$_rc: $_out"
fi
rm -rf "$T17" "$PKG17" "$PKG17B" 2>/dev/null || true

echo
echo "== 6.5) tools 层（ADR-035）：同一套校验链、同一套复用规矩、同样能单独装；装进 rootfs 是起容器时的事 =="
T18=$(mktemp -d /tmp/dsh-toolsboot.XXXXXX)
PKG18=$(mktemp -d /tmp/dsh-toolspkg.XXXXXX)
PKG18B=$(mktemp -d /tmp/dsh-toolspkgb.XXXXXX)
PKG18C=$(mktemp -d /tmp/dsh-toolspkgc.XXXXXX)
tools_layer() { # $1=outdir $2=版本 $3=多余文件的内容（用来换一个哈希）
    _tl=$(mktemp -d)
    mkdir -p "$_tl/debs"
    printf 'fake deb\n' >"$_tl/debs/git_2.43.0-1_arm64.deb"
    printf '{"schema":1,"packages":[]}\n' >"$_tl/packages.json"
    printf '#!/bin/sh\nexit 0\n' >"$_tl/install.sh"; chmod +x "$_tl/install.sh"
    [ -n "$3" ] && printf '%s\n' "$3" >"$_tl/EXTRA"
    printf '{"schema":1,"layer":"tools","created_at":1704067200,"version":"%s"}\n' "$2" >"$_tl/tools.meta.json"
    (cd "$_tl" && tar -czf "$1/tools-$2.tar.gz" .)
    printf '{"schema":1,"layer":"tools","version":"%s","sha256":"%s"}\n' "$2" "$(sha256sum "$1/tools-$2.tar.gz" | cut -d' ' -f1)" >"$1/tools.json"
    rm -rf "$_tl"
}
_tools_sha_of() { sed -n 's/.*"sha256":"\([0-9a-f]*\)".*/\1/p' "$T18/base/tools/.layer" 2>/dev/null; }
_tools_ver_of() { sed -n 's/.*"version":"\([^"]*\)".*/\1/p' "$T18/base/tools/.layer" 2>/dev/null; }
TB() { DSH_ROOT="$T18" sh "$SVC" bootstrap --offline 2>&1; }
TI() { DSH_ROOT="$T18" sh "$SVC" install "$1" >/dev/null 2>&1; }
tools_layer "$PKG18" 1.0.0 ""; tools_layer "$PKG18B" 1.0.0 "另一个内容"; tools_layer "$PKG18C" 1.0.0 "第三个内容"
make_layer node 24.19.0 "$PKG18"; make_layer dsh 0.2.0-rc.2 "$PKG18"
for _f in node-24.19.0.tar.gz node.json dsh-0.2.0-rc.2.tar.gz dsh.json; do TI "$PKG18/$_f"; done
# (a) 没有 tools 层：照常自举成功，明说容器里没有 git / curl 这些
_out=$(TB); _rc=$?
if [ "$_rc" -eq 0 ] && printf '%s' "$_out" | grep -q '容器里没有 git / curl 这些' && [ ! -e "$T18/base/tools" ]; then
    _ok "inbox 里没有 tools 层：bootstrap 照样 0，base/tools 不建"
else
    _no "没有 tools 层时自举不对" "rc=$_rc: $_out"
fi
# (b) install 只认文件名：tools-*.tar.gz 与 tools.json 收，tools.tar.gz（没有版本段）拒
cp "$PKG18/tools-1.0.0.tar.gz" "$PKG18/tools.tar.gz"
TI "$PKG18/tools.tar.gz"; _irc=$?
if [ "$_irc" -eq 30 ] && [ ! -e "$T18/inbox/tools.tar.gz" ]; then
    _ok "install：tools.tar.gz（没有 -<版本> 段）→ 30，inbox 不收"
else
    _no "install 收了不该收的 tools.tar.gz" "rc=$_irc"
fi
# (c) 投递 tools 层（tarball + 旁挂清单）：装上，.layer 记版本与 sha256，并明说装进 rootfs 是起容器时的事
TI "$PKG18/tools-1.0.0.tar.gz"; _irc=$?
TI "$PKG18/tools.json"
_sha_a=$(sha256sum "$PKG18/tools-1.0.0.tar.gz" | cut -d' ' -f1)
_out=$(TB); _rc=$?
if [ "$_irc" -eq 0 ] && [ "$_rc" -eq 0 ] && [ -f "$T18/base/tools/debs/git_2.43.0-1_arm64.deb" ] \
   && [ -x "$T18/base/tools/install.sh" ] && [ -f "$T18/base/tools/packages.json" ] \
   && [ "$(_tools_sha_of)" = "$_sha_a" ] && [ "$(_tools_ver_of)" = "1.0.0" ] \
   && printf '%s' "$_out" | grep -q 'tools=1.0.0' \
   && printf '%s' "$_out" | grep -q '装进 rootfs 在起容器时做'; then
    _ok "投递 tools 层后：装进 base/tools，.layer 记版本与 sha256，并明说装进 rootfs 是起容器时的事"
else
    _no "tools 层没装上" "rc=$_rc: $_out"
fi
# (d) 再自举：already-ready（10）
_out=$(TB); _rc=$?
if [ "$_rc" -eq 10 ]; then _ok "再自举：already-ready（10）"; else _no "再自举不是 10" "rc=$_rc: $_out"; fi
# (e) 同版本、不同哈希：重装（.layer 换成新哈希，层里是新内容）
TI "$PKG18B/tools-1.0.0.tar.gz"; TI "$PKG18B/tools.json"
_sha_b=$(sha256sum "$PKG18B/tools-1.0.0.tar.gz" | cut -d' ' -f1)
_out=$(TB); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$_sha_b" != "$_sha_a" ] && [ "$(_tools_sha_of)" = "$_sha_b" ] && [ -f "$T18/base/tools/EXTRA" ]; then
    _ok "同版本、不同哈希：重装（.layer 换成新哈希，层里是新内容）"
else
    _no "同版本不同哈希没重装" "rc=$_rc: $_out"
fi
# (f) 旁挂清单的 sha256 对不上 → 30，已装层没动
TI "$PKG18C/tools-1.0.0.tar.gz"
sed 's/"sha256":"[0-9a-f]*"/"sha256":"0000"/' "$PKG18C/tools.json" >"$T18/inbox/tools.json"
_out=$(TB); _rc=$?
if [ "$_rc" -eq 30 ] && printf '%s' "$_out" | grep -q 'tools 层校验失败' && [ "$(_tools_sha_of)" = "$_sha_b" ]; then
    _ok "tools 旁挂清单的 sha256 对不上 → 30，已装层没动"
else
    _no "tools 旁挂清单对不上却没拒" "rc=$_rc: $_out"
fi
# (g) 旁挂清单修好后再自举：装回 C
TI "$PKG18C/tools.json"
_sha_c=$(sha256sum "$PKG18C/tools-1.0.0.tar.gz" | cut -d' ' -f1)
_out=$(TB); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$(_tools_sha_of)" = "$_sha_c" ]; then
    _ok "旁挂清单修好后再自举：装上新的 tools 层（0）"
else
    _no "旁挂清单修好后没装上" "rc=$_rc: $_out"
fi
# (h) manifest.layers 写了 base/tools：对不上 → 30；对得上 → 0 并明说一致；没写 → 跳过并明说。
#     清单比对只在「要装 / 要换」时发生，所以 inbox 里先放一份与已装不同的层（此刻已装的是 C）。
TI "$PKG18B/tools-1.0.0.tar.gz"; TI "$PKG18B/tools.json"
printf '{"schema":1,"baked":"0.2.0-rc.2","baked_seq":1,"floor":"0.2.0-rc.2","layers":{"base/tools":"deadbeef"}}\n' >"$T18/manifest.json"
_out=$(TB); _rc=$?
if [ "$_rc" -eq 30 ] && printf '%s' "$_out" | grep -q 'tools 层与 manifest.layers 不符' && [ "$(_tools_sha_of)" = "$_sha_c" ]; then
    _ok "manifest.layers 的 base/tools 对不上 → 30，已装层没动"
else
    _no "manifest.layers 的 base/tools 对不上却没拒" "rc=$_rc: $_out"
fi
printf '{"schema":1,"baked":"0.2.0-rc.2","baked_seq":1,"floor":"0.2.0-rc.2","layers":{"base/tools":"%s"}}\n' "$_sha_b" >"$T18/manifest.json"
_out=$(TB); _rc=$?
if [ "$_rc" -eq 0 ] && printf '%s' "$_out" | grep -q 'tools 层 sha256 与 manifest.layers 一致' && [ "$(_tools_sha_of)" = "$_sha_b" ]; then
    _ok "manifest.layers 的 base/tools 对得上 → 0，装上并明说一致"
else
    _no "manifest.layers 的 base/tools 对得上却没通过" "rc=$_rc: $_out"
fi
TI "$PKG18C/tools-1.0.0.tar.gz"; TI "$PKG18C/tools.json"
printf '{"schema":1,"baked":"0.2.0-rc.2","baked_seq":1,"floor":"0.2.0-rc.2","layers":{"base/node":"x"}}\n' >"$T18/manifest.json"
_out=$(TB); _rc=$?
if [ "$_rc" -eq 0 ] && printf '%s' "$_out" | grep -q '没有 base/tools' && [ "$(_tools_sha_of)" = "$_sha_c" ]; then
    _ok "manifest.layers 里没有 base/tools：跳过比对并明说，tools 层照装"
else
    _no "manifest.layers 没有 base/tools 时不对" "rc=$_rc: $_out"
fi
# (i) 装完把 tarball 拿走（省空间）：已装 tools 层保留
rm -f "$T18/inbox/tools-1.0.0.tar.gz"
_out=$(TB); _rc=$?
if [ "$_rc" -eq 10 ] && [ -f "$T18/base/tools/packages.json" ]; then
    _ok "inbox 里没有 tools tarball：已装层保留，仍是 already-ready"
else
    _no "inbox 没有 tools tarball 时不对" "rc=$_rc: $_out"
fi
# (j) 只剩 tools 层（node / dsh 的 tarball 装完就删了）：node / dsh 一律不动，tools 层单独装；旧层不留
rm -f "$T18/inbox"/node-*.tar.gz "$T18/inbox"/dsh-*.tar.gz
TI "$PKG18B/tools-1.0.0.tar.gz"; TI "$PKG18B/tools.json"
_out=$(TB); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$(_tools_sha_of)" = "$_sha_b" ] && [ "$(cat "$T18/base/tools/EXTRA" 2>/dev/null)" = "另一个内容" ] \
   && [ "$(cat "$T18/active" 2>/dev/null)" = "0.2.0-rc.2" ] && [ -f "$T18/base/node/.layer" ] \
   && printf '%s' "$_out" | grep -q '只装了可选层' && printf '%s' "$_out" | grep -q 'tools=1.0.0'; then
    _ok "inbox 里只有 tools 层：只装 tools 层（0），node / dsh 两层没动"
else
    _no "inbox 里只有 tools 层时不对" "rc=$_rc: $_out"
fi
if [ ! -e "$T18/base/tools.old" ]; then
    _ok "只有可选层那条链换层后：旧层 base/tools.old 不留"
else
    _no "换层后旧层还在" "$(ls -ld "$T18/base/tools.old" 2>&1)"
fi
# (k) 再自举：tools 层与 inbox 一致、node / dsh 不在 inbox → 10
_out=$(TB); _rc=$?
if [ "$_rc" -eq 10 ]; then _ok "只有 tools 层且已一致：already-ready（10）"; else _no "只有 tools 层且已一致时不是 10" "rc=$_rc: $_out"; fi
# (l) 只有 tools 层、旁挂清单对不上 → 30；已装层与 bootstrap.json（node / dsh 的状态）都不动
TI "$PKG18/tools-1.0.0.tar.gz"
sed 's/"sha256":"[0-9a-f]*"/"sha256":"0000"/' "$PKG18/tools.json" >"$T18/inbox/tools.json"
_keep=$(cat "$T18/run/bootstrap.json" 2>/dev/null)
_out=$(TB); _rc=$?
if [ "$_rc" -eq 30 ] && [ "$(_tools_sha_of)" = "$_sha_b" ] \
   && [ "$(cat "$T18/run/bootstrap.json" 2>/dev/null)" = "$_keep" ]; then
    _ok "只有 tools 层、旁挂清单对不上 → 30；已装层与 bootstrap.json 都没动"
else
    _no "只有 tools 层时旁挂清单对不上却没拒" "rc=$_rc: $_out"
fi
# (m) 没就绪（bootstrap.json 不在）+ 只有 tools 层 → 30 payload-missing（tools 层不能顶替 node / dsh）
TI "$PKG18/tools.json"
rm -f "$T18/run/bootstrap.json"
_out=$(TB); _rc=$?
if [ "$_rc" -eq 30 ] && printf '%s' "$_out" | grep -q 'payload-missing' && [ "$(_tools_sha_of)" = "$_sha_b" ]; then
    _ok "没就绪 + 只有 tools 层：payload-missing（30），tools 层不顶替 node / dsh"
else
    _no "没就绪 + 只有 tools 层时不对" "rc=$_rc: $_out"
fi
rm -rf "$T18" "$PKG18" "$PKG18B" "$PKG18C" 2>/dev/null || true

echo
echo "== 6.6) 幂等靠对账，不靠「一旦 ready 就永远回 10」"
run_has "inbox 没变 -> 10" 10 "already ready" SVC_RUN bootstrap --offline
# 装完删 tarball 省空间：已装层保留，不算缺件
rm -f "$T/inbox"/node-*.tar.gz "$T/inbox"/dsh-*.tar.gz
run_has "inbox 清空 + 已就绪 -> 10（保留已装层）" 10 "已装层保留" SVC_RUN bootstrap --offline
SVC_RUN install "$PKG/node-24.19.0.tar.gz" >/dev/null 2>&1
run_has "inbox 只有 node 一层 -> 10（不半途而废）" 10 "已装层保留" SVC_RUN bootstrap --offline
SVC_RUN install "$PKG/dsh-0.2.1-rc.2.tar.gz" >/dev/null 2>&1
# 旧版本留下的 .layer 没有 sha256：对不上就重新自举一次，之后又回到幂等
printf '{"layer":"node","version":"24.19.0"}\n' >"$T/base/node/.layer"
printf '{"layer":"dsh","version":"0.2.1-rc.2"}\n' >"$T/base/dsh-0.2.1-rc.2/.layer"
run_has "旧 .layer 没有 sha256 -> 重新自举一次" 0 "重新自举" SVC_RUN bootstrap --offline
run_has "自举后恢复幂等 -> 10" 10 "already ready" SVC_RUN bootstrap --offline

echo
echo "== 6.6) run/bootstrap.json 显式 600（开机钩子跑在 umask 0 下，真机实测落成 666）=="
_mode_of() { stat -c %a "$1" 2>/dev/null || ls -l "$1" 2>/dev/null | awk '{print $1}'; }
_is600() { _m=$(_mode_of "$1"); [ "$_m" = "600" ] || [ "$_m" = "-rw-------" ]; }
T3=$(mktemp -d /tmp/dsh-svc-test.XXXXXX)
_out=$( ( umask 000; DSH_ROOT="$T3" sh "$SVC" bootstrap ) 2>&1 ); _rc=$?
if _is600 "$T3/run/bootstrap.json"; then
    _ok "umask 0 下新建的 bootstrap.json 是 600（实得 $(_mode_of "$T3/run/bootstrap.json")）"
else
    _no "bootstrap.json 新建权限" "rc=$_rc；实得 $(_mode_of "$T3/run/bootstrap.json")；$_out"
fi
if grep -q '"state":"failed"' "$T3/run/bootstrap.json" 2>/dev/null; then
    _ok "内容没被收紧改动（state=failed）"
else
    _no "bootstrap.json 内容" "$(cat "$T3/run/bootstrap.json" 2>/dev/null)"
fi
chmod 666 "$T3/run/bootstrap.json" 2>/dev/null
( umask 000; DSH_ROOT="$T3" sh "$SVC" bootstrap ) >/dev/null 2>&1
if _is600 "$T3/run/bootstrap.json"; then
    _ok "上一版留下的 666 旧文件再写一次就收紧到 600"
else
    _no "bootstrap.json 旧文件收紧" "实得 $(_mode_of "$T3/run/bootstrap.json")"
fi
rm -rf "$T3" 2>/dev/null || true

echo
echo "== 7) 退出码 20 / 40（故障注入）"
SVC_RUN start >/dev/null 2>&1
_out=$(DSH_FAULT=stop sh "$SVC" stop 2>&1); _rc=$?
if [ "$_rc" -eq 20 ]; then _ok "stop 失败 -> 20"; else _no "退出码 20" "实得 $_rc: $_out"; fi
SVC_RUN stop >/dev/null 2>&1

make_layer dsh 0.3.0-rc.1 "$PKG"
SVC_RUN install "$PKG/dsh-0.3.0-rc.1.tar.gz" >/dev/null 2>&1
SVC_RUN install "$PKG/dsh.json" >/dev/null 2>&1
_out=$(DSH_FAULT=switch sh "$SVC" bootstrap --offline 2>&1); _rc=$?
if [ "$_rc" -eq 40 ]; then _ok "切换失败 -> 40"; else _no "退出码 40" "实得 $_rc: $_out"; fi
if [ "$(cat "$T/active" 2>/dev/null)" = "0.2.1-rc.2" ]; then
    _ok "切换失败后 active 指针保持不动"
else
    _no "active 未被破坏" "实得 $(cat "$T/active" 2>/dev/null)"
fi
if pgrep -f "sleep 600" >/dev/null 2>&1; then
    _no "先停后换（契约④）" "仍有 sleep 600 残留"
else
    _ok "先停后换：换层前实例已停"
fi

echo
echo "== 8) 离线约束（契约⑤）"
rm -f "$T/inbox"/dsh-*.tar.gz
_out=$(sh "$SVC" bootstrap --offline 2>&1); _rc=$?
if [ "$_rc" -eq 30 ] && printf '%s' "$_out" | grep -q 'offline'; then
    _ok "离线且缺层 -> 30"
else
    _no "离线约束" "实得 $_rc: $_out"
fi

echo
echo "== 9) 日志（契约⑥）"
run_has "logs 能读到记录" 0 "DSH_SERVICE_LOGS" SVC_RUN logs --tail 5


echo
echo "== 10) 版本闸门（ADR-026）"
# 10.1 低于 floor + baked 层可用 -> 回落 baked 并启动
printf '%s\n' "0.2.0-rc.2" >"$T/active"
cat >"$T/manifest.json" <<EOF
{"schema":1,"baked":"0.2.1-rc.2","baked_seq":2,"floor":"0.2.1-rc.2"}
EOF
run_has "低于 floor -> 回落 baked 后启动" 0 "已回落" SVC_RUN start
if [ "$(cat "$T/active" 2>/dev/null)" = "0.2.1-rc.2" ]; then
    _ok "active 指针切回 baked"
else
    _no "回落指针" "实得 $(cat "$T/active" 2>/dev/null)"
fi
SVC_RUN stop >/dev/null 2>&1

# 10.2 低于 floor + baked 层不存在 -> 50，且不该起进程
cat >"$T/manifest.json" <<EOF
{"schema":1,"baked":"0.9.9","baked_seq":9,"floor":"0.9.9"}
EOF
run_has "低于 floor 且无 baked 层 -> 50" 50 "拒绝启动" SVC_RUN start
if pgrep -f "sleep 600" >/dev/null 2>&1; then
    _no "50 时不该起进程" "仍有 sleep 600 残留"
else
    _ok "50 时没有起进程"
fi

# 10.3 .layer 里版本读不出 -> 50 invalid-installed（层名得是合法版本号：指针内容会被校验）
mkdir -p "$T/base/dsh-0.2.1-rc.9"
printf '{"layer":"dsh"}\n' >"$T/base/dsh-0.2.1-rc.9/.layer"
printf '%s\n' "0.2.1-rc.9" >"$T/active"
cat >"$T/manifest.json" <<EOF
{"schema":1,"baked":"0.2.0-rc.2","floor":"0.2.0-rc.2"}
EOF
run_has "installed 读不出 -> 50" 50 "invalid-installed" SVC_RUN start

# 10.4 非 rc 预发布用户层：安全模式没实现 → 默认 50，显式放行才起（审计 #12）
mkdir -p "$T/base/dsh-0.2.2-alpha.5"
printf '{"layer":"dsh","version":"0.2.2-alpha.5"}\n' >"$T/base/dsh-0.2.2-alpha.5/.layer"
printf '%s\n' "0.2.2-alpha.5" >"$T/active"
run_has "alpha 用户层 -> 50（安全模式未实现）" 50 "安全模式" SVC_RUN start
run_has "拒绝时明说怎么放行" 50 "DSH_ALLOW_ALPHA" SVC_RUN start
if pgrep -f "sleep 600" >/dev/null 2>&1; then
    _no "alpha 被拒时不该起进程" "仍有 sleep 600 残留"
else
    _ok "alpha 被拒时没有起进程"
fi
run_has "status 报 deny (alpha-needs-safe-mode)" 0 "alpha-needs-safe-mode" SVC_RUN status
_out=$(DSH_ALLOW_ALPHA=1 sh "$SVC" start 2>&1); _rc=$?
if [ "$_rc" -eq 0 ] && printf '%s' "$_out" | grep -q '已显式放行'; then
    _ok "DSH_ALLOW_ALPHA=1 -> 启动，并明说没进安全模式"
else
    _no "DSH_ALLOW_ALPHA=1 放行" "rc=$_rc: $_out"
fi
run_has "放行后 status 报「已显式放行」" 0 "已显式放行" env DSH_ALLOW_ALPHA=1 sh "$SVC" status
SVC_RUN stop >/dev/null 2>&1
: >"$T/state/allow-alpha"
run_has "state/allow-alpha 文件 -> 启动" 0 "已显式放行" SVC_RUN start
SVC_RUN stop >/dev/null 2>&1
rm -f "$T/state/allow-alpha"

# 10.4b 低于 baked 的 alpha（floor < installed < baked）：通道判据不比大小，同样要拦
cat >"$T/manifest.json" <<EOF
{"schema":1,"baked":"0.2.1-rc.2","baked_seq":2,"floor":"0.2.0-rc.2"}
EOF
mkdir -p "$T/base/dsh-0.2.1-alpha.5"
printf '{"layer":"dsh","version":"0.2.1-alpha.5"}\n' >"$T/base/dsh-0.2.1-alpha.5/.layer"
printf '%s\n' "0.2.1-alpha.5" >"$T/active"
run_has "低于 baked 的 alpha -> 50" 50 "安全模式" SVC_RUN start
# 同一条线上换成 rc：不受影响
mkdir -p "$T/base/dsh-0.2.1-rc.1"
printf '{"layer":"dsh","version":"0.2.1-rc.1"}\n' >"$T/base/dsh-0.2.1-rc.1/.layer"
printf '%s\n' "0.2.1-rc.1" >"$T/active"
run_has "低于 baked 的 rc -> 正常启动" 0 "version-ok" SVC_RUN start
SVC_RUN stop >/dev/null 2>&1
cat >"$T/manifest.json" <<EOF
{"schema":1,"baked":"0.2.0-rc.2","baked_seq":2,"floor":"0.2.0-rc.2"}
EOF

# 10.5 manifest 缺失 -> 50，但 status 仍要能说明原因
mv "$T/manifest.json" "$T/manifest.json.bak"
run_has "缺 manifest -> 50" 50 "manifest" SVC_RUN start
run_has "status 仍能报 manifest missing" 0 "manifest  : missing" SVC_RUN status
mv "$T/manifest.json.bak" "$T/manifest.json"

# 10.6 恢复正常：闸门 ok 且能启动
printf '%s\n' "0.2.1-rc.2" >"$T/active"
run_has "闸门恢复 ok" 0 "version-ok" SVC_RUN start
SVC_RUN stop >/dev/null 2>&1

# 10.7 Node 层的 floor（manifest.node_floor）：低于就 50，status 照实报（审计 #17）
cat >"$T/manifest.json" <<EOF
{"schema":1,"baked":"0.2.0-rc.2","baked_seq":2,"floor":"0.2.0-rc.2","node_floor":"26.13.1"}
EOF
run_has "Node 层 24.19.0 低于 node_floor 26.13.1 -> 50" 50 "node_floor" SVC_RUN start
run_has "status 报 deny (node-below-floor)" 0 "node-below-floor" SVC_RUN status
cat >"$T/manifest.json" <<EOF
{"schema":1,"baked":"0.2.0-rc.2","baked_seq":2,"floor":"0.2.0-rc.2","node_floor":"abc"}
EOF
run_has "node_floor 本身不合法 -> 50" 50 "node_floor" SVC_RUN start
cat >"$T/manifest.json" <<EOF
{"schema":1,"baked":"0.2.0-rc.2","baked_seq":2,"floor":"0.2.0-rc.2","node_floor":"24.0.0"}
EOF
run_has "Node 层不低于 node_floor -> 正常启动" 0 "version-ok" SVC_RUN start
SVC_RUN stop >/dev/null 2>&1

echo
echo "== 11) real 运行时（P2）：失败路径必须如实报 60，不假装成功"
SVC_RUN stop >/dev/null 2>&1
_o=$(DSH_RUNTIME=real DSH_CONTAINER_ROOTFS=/nonexistent-rootfs sh "$SVC" start 2>&1); _rc=$?
if [ "$_rc" -eq 60 ] && printf '%s' "$_o" | grep -q 'rootfs 不存在'; then
    _ok "rootfs 不存在 -> 60"
else
    _no "rootfs 缺失应 60" "实得 rc=$_rc：$_o"
fi
mkdir -p "$T/notroot"
_o=$(DSH_RUNTIME=real DSH_CONTAINER_ROOTFS="$T/notroot" sh "$SVC" start 2>&1); _rc=$?
if [ "$_rc" -eq 60 ] && printf '%s' "$_o" | grep -q '不像 rootfs'; then
    _ok "目录不是 rootfs -> 60"
else
    _no "非 rootfs 应 60" "实得 rc=$_rc：$_o"
fi
if [ -f "$T/run/dsh.json" ]; then
    _no "失败时不该写 run/dsh.json" "$(cat "$T/run/dsh.json")"
else
    _ok "失败时没有留下 run/dsh.json"
fi
run_has "status 报 runtime" 0 "runtime   : fake" SVC_RUN status
run_has "没有运行态时说未在运行" 0 "（未在运行）" SVC_RUN status
# 造一份"实际是 real"的运行记录：配置仍然是 fake，两句话都得出现
mkdir -p "$T/run" 2>/dev/null || true
printf '{"schema":1,"port":1,"runtime":"real"}\n' >"$T/run/dsh.json"
run_has "配置与实际不一致时两个都报" 0 "run/dsh.json: real" SVC_RUN status
run_has "旧记录不许冒充现状" 0 "旧记录" SVC_RUN status
rm -f "$T/run/dsh.json"

echo
echo "== 11a) manifest 的 runtime.*：真读了，不合法就退回默认（审计 #17） =="
# rt_real_start 要 root + 真容器，这里把取值的函数原文抽出来单跑（与 service.sh 里是同一段文本）。
sed -n '/^json_field()/,/^}/p;/^json_num()/,/^}/p;/^rt_runtime_opts()/,/^}/p' "$SVC" >"$T/opts.sh"
_rt() { # $1=manifest 内容 -> "cmd profile port"
    printf '%s\n' "$1" >"$T/m.json"
    ( . "$T/opts.sh"; MANIFEST_FILE="$T/m.json"; rt_runtime_opts; printf '%s %s %s\n' "$RT_CMD" "$RT_PROFILE" "$RT_PORT" )
}
_rt_expect() { # $1=描述 $2=期望 $3=manifest
    _got=$(_rt "$3")
    if [ "$_got" = "$2" ]; then _ok "$1"; else _no "$1" "期望 '$2' 实得 '$_got'"; fi
}
_rt_expect "模板里的默认值原样读出" "dsh web 0" '{"runtime":{"dsh_cmd":"dsh","web_profile":"web","port":0}}'
_rt_expect "port 改了会读进去" "dsh web 8080" '{"runtime":{"dsh_cmd":"dsh","web_profile":"web","port":8080}}'
_rt_expect "生成器产出的多行 manifest 同样读得到" "dsh web 8080" '{
  "runtime": {
    "dsh_cmd": "dsh",
    "web_profile": "web",
    "port": 8080
  }
}'
_rt_expect "不合法的值退回默认（不猜、不执行）" "dsh web 0" '{"runtime":{"dsh_cmd":"../evil","web_profile":"web;rm -rf /","port":99999}}'
_rt_expect "manifest 没有 runtime 段 -> 默认" "dsh web 0" '{"baked":"0.2.0-rc.2"}'

echo
echo "== 11a2) manifest 的 runtime.permission_mode：两个变体各传各的，坏值不传（2026-12-21）=="
# 变体：approval 包写 workspace-write（DSH 的出厂默认），fullaccess 包写 danger-full-access（默认不审批）；
# 壳把它作为 DSH_PERMISSION_MODE 传给容器里的 dsh —— DSH 用这一个变量同时决定沙箱模式与审批策略。
# 空串会被 DSH 当成模式名用（`process.env.X ?? 'workspace-write'` 只挡 undefined），所以不合法就干脆不传。
sed -n '/^json_field()/,/^}/p;/^json_num()/,/^}/p;/^rt_runtime_opts()/,/^}/p;/^rt_perm_env()/,/^}/p' "$SVC" >"$T/perm.sh"
_pm() { # $1=manifest 内容 -> rt_perm_env 的输出（不传就是空）
    printf '%s\n' "$1" >"$T/pm.json"
    ( log() { :; }; . "$T/perm.sh"; MANIFEST_FILE="$T/pm.json"; rt_runtime_opts; rt_perm_env )
}
_pm_expect() { # $1=描述 $2=期望 $3=manifest
    _got=$(_pm "$3")
    if [ "$_got" = "$2" ]; then _ok "$1"; else _no "$1" "期望 '$2' 实得 '$_got'"; fi
}
_pm_expect "approval：workspace-write 原样传给 dsh" "DSH_PERMISSION_MODE=workspace-write" '{"runtime":{"permission_mode":"workspace-write"}}'
_pm_expect "fullaccess：danger-full-access 原样传给 dsh" "DSH_PERMISSION_MODE=danger-full-access" '{"runtime":{"permission_mode":"danger-full-access"}}'
_pm_expect "read-only 也认" "DSH_PERMISSION_MODE=read-only" '{"runtime":{"permission_mode":"read-only"}}'
_pm_expect "生成器产出的多行 manifest 同样读得到" "DSH_PERMISSION_MODE=danger-full-access" '{
  "runtime": {
    "dsh_cmd": "dsh",
    "permission_mode": "danger-full-access"
  }
}'
_pm_expect "不认识的模式：不传（退回 DSH 自己的默认）" "" '{"runtime":{"permission_mode":"full-access"}}'
_pm_expect "带分号 / 空格的值：不传" "" '{"runtime":{"permission_mode":"danger-full-access; rm -rf /"}}'
_pm_expect "数字：不传" "" '{"runtime":{"permission_mode":42}}'
_pm_expect "没有这个字段（老 manifest）：不传" "" '{"runtime":{"port":0}}'
_got=$( log() { :; }; . "$T/perm.sh"; MANIFEST_FILE=; rt_runtime_opts; rt_perm_env )
if [ -z "$_got" ]; then _ok "没有 manifest：不传"; else _no "没有 manifest：不传" "实得 '$_got'"; fi
# 接线：正式启动那一处 env -i 带 $(rt_perm_env)；版本校验那一处（只跑 dsh --version）不带
_blocks=$(sed -n '/chroot "[$]_r" \/usr\/bin\/env -i/,/[^\\]$/p' "$SVC")
_ver_blk=$(printf '%s\n' "$_blocks" | awk '/--version/{print; exit} {print}')
_launch_blk=$(printf '%s\n' "$_blocks" | awk 'f{print} /--version/{f=1}')
if printf '%s\n' "$_launch_blk" | grep -q 'RT_CMD' \
   && printf '%s\n' "$_launch_blk" | grep -q '\$(rt_perm_env)' \
   && ! printf '%s\n' "$_ver_blk" | grep -q 'rt_perm_env'; then
    _ok "正式启动的 env -i 带 \$(rt_perm_env)（在 /bin/sh -c 之前），版本校验那处不带"
else
    _no "DSH_PERMISSION_MODE 没接到正式启动上" "launch=[$(printf '%s' "$_launch_blk" | tr '\n' ' ')]"
fi

echo
echo "== 11b) 启动管道的后台 reader：失败路径不许泄漏进程（审计 #14） =="
# rt_real_start 要 root + 真容器，这里把两个函数的原文抽出来单跑（与 service.sh 里是同一段文本）。
sed -n '/^rt_reader()/,/^}/p;/^rt_reader_stop()/,/^}/p' "$SVC" >"$T/reader.sh"
_gone() { ! kill -0 "$1" 2>/dev/null; }
# (a) 没有写端：reader 卡在 open(fifo) 上
mkfifo "$T/f1" "$T/r1"
( . "$T/reader.sh"; rt_reader "$T/f1" "$T/r1" ) </dev/null >/dev/null 2>&1 &
_rp=$!
sleep 1
if _gone "$_rp"; then
    _no "reader 没有阻塞" "前提不成立，这条测不出东西"
else
    _ok "没有写端时 reader 阻塞在 open 上（泄漏的前提）"
fi
( . "$T/reader.sh"; RT_READER_PID=$_rp; rt_reader_stop )
sleep 1
if _gone "$_rp"; then _ok "阻塞在 open 上的 reader 被收掉"; else _no "reader 没被收掉" "pid=$_rp"; kill "$_rp" 2>/dev/null; fi
# (b) 写端写了启动行、但主壳已超时没人读 .boot.res：reader 卡在写结果 fifo 上
mkfifo "$T/f2" "$T/r2"
( . "$T/reader.sh"; rt_reader "$T/f2" "$T/r2" ) </dev/null >/dev/null 2>&1 &
_rp=$!
( exec 3>"$T/f2"; printf 'dsh web: http://127.0.0.1:45017/?token=abc\n' >&3; sleep 20 ) &
_wp=$!
sleep 1
( . "$T/reader.sh"; RT_READER_PID=$_rp; rt_reader_stop )
sleep 1
if _gone "$_rp"; then _ok "卡在写 .boot.res 的 reader 被收掉"; else _no "reader 没被收掉" "pid=$_rp"; kill "$_rp" 2>/dev/null; fi
kill "$_wp" 2>/dev/null || true
# (c) 正常路径：写端写完启动行就关 → reader 自己读到 EOF 退出，不用杀
mkfifo "$T/f3" "$T/r3"
( . "$T/reader.sh"; rt_reader "$T/f3" "$T/r3" ) </dev/null >/dev/null 2>&1 &
_rp=$!
( exec 3>"$T/f3"; printf 'dsh web: http://127.0.0.1:45017/?token=abc\n' >&3; exec 3>&- )
_line=$(timeout 5 sh -c 'IFS= read -r l <"$1" && printf "%s" "$l"' sh "$T/r3" 2>/dev/null)
_i=0
while [ "$_i" -lt 30 ] && ! _gone "$_rp"; do sleep 0.1 2>/dev/null || sleep 1; _i=$((_i + 1)); done
if [ "$_line" = 'dsh web: http://127.0.0.1:45017/?token=abc' ] && _gone "$_rp"; then
    _ok "正常路径：启动行被转交，写端关闭后 reader 自己退出"
else
    _no "正常路径不对" "line='$_line' reader_gone=$(_gone "$_rp" && echo yes || echo no)"; kill "$_rp" 2>/dev/null
fi
# (d) 长命写端 + 调用者要读到 EOF：reader 不许攥着调用者的管道。
#     真机 2026-12-16：调用点的 `</dev/null >/dev/null 2>&1` 让 mksh 把调用者的 stdout/stderr
#     另存在高位 fd；写端不关 reader 就不退，`$(dsh-ctl start)` 于是永远等不到 EOF。
#     照真机的形状搭：执行者是独立进程，stdout 是调用者（$( )）的管道，它用 service.sh 里
#     那一行调用起 reader。写端由本测试自己握着（fd 5，不传给执行者），reader 一直活着；
#     执行者退出后，调用者必须马上拿到 EOF。
#     三种走样都会红：调用点带重定向、rt_reader 里没有 exec、两者都缺。
#     每一步都有界：攥住管道时最多多等 3 秒，收掉写端后一定放得开。
mkdir -p "$T/d4"
mkfifo "$T/d4/.boot.fifo" "$T/d4/.boot.res"
rm -f "$T/d4.cap" "$T/d4.out"
exec 5<>"$T/d4/.boot.fifo"
sed -n 's/^    \(rt_reader "\$RUN_DIR\/\.boot\.fifo" "\$RUN_DIR\/\.boot\.res".*&\)$/\1/p' "$SVC" >"$T/d4-call.sh"
cat >"$T/d4.sh" <<'EOF'
. "$1/reader.sh"
RUN_DIR=$1/d4
. "$1/d4-call.sh"
_rp=$!
_l=$(timeout 5 sh -c 'IFS= read -r l <"$1" && printf "%s" "$l"' sh "$1/d4/.boot.res" 2>/dev/null)
printf '%s\n%s\n' "$_l" "$_rp" >"$1/d4/d4.cap"
EOF
(
    exec 5>&-
    _cap=$("$SH_BIN" "$T/d4.sh" "$T" 2>&1)
    printf '%s' "$_cap" >"$T/d4.out"
) &
_b=$!
printf 'dsh web: http://127.0.0.1:45017/?token=abc\n' >&5
# 等执行者把结果写出来（它写完就退出）
_i=0
while [ "$_i" -lt 60 ] && [ ! -s "$T/d4/d4.cap" ]; do sleep 0.1 2>/dev/null || sleep 1; _i=$((_i + 1)); done
# 再给调用者 3 秒：reader 攥着管道时它回不来
_i=0
while [ "$_i" -lt 30 ] && kill -0 "$_b" 2>/dev/null; do sleep 0.1 2>/dev/null || sleep 1; _i=$((_i + 1)); done
_returned=no
kill -0 "$_b" 2>/dev/null || _returned=yes
_l=$(sed -n 1p "$T/d4/d4.cap" 2>/dev/null)
_rp=$(sed -n 2p "$T/d4/d4.cap" 2>/dev/null)
exec 5>&- # 收掉写端：reader 读到 EOF 退出，放开它可能攥着的管道
_i=0
while [ "$_i" -lt 50 ] && kill -0 "$_b" 2>/dev/null; do sleep 0.1 2>/dev/null || sleep 1; _i=$((_i + 1)); done
kill "$_b" 2>/dev/null || true
[ -n "$_rp" ] && kill "$_rp" 2>/dev/null
if [ "$_l" = 'dsh web: http://127.0.0.1:45017/?token=abc' ] && [ "$_returned" = yes ]; then
    _ok "长命写端：reader 活着时调用者就拿到 EOF"
else
    _no "长命写端：调用者等不到 EOF" "line='$_l' returned=$_returned out='$(cat "$T/d4.out" 2>/dev/null)'"
fi
# 调用点不带重定向（切断 fd 的活儿在 rt_reader 里；带了就等于把调用者的管道又存一份）
if grep -q '^    rt_reader "\$RUN_DIR/\.boot\.fifo" "\$RUN_DIR/\.boot\.res" &$' "$SVC"; then
    _ok "调用点不带重定向"
else
    _no "调用点带了重定向" "$(grep -n 'rt_reader "\$RUN_DIR' "$SVC")"
fi
# rt_fail 真的调用了收尾（静态检查：函数体里有 rt_reader_stop）
if sed -n '/^rt_fail()/,/^}/p' "$SVC" | grep -q 'rt_reader_stop'; then
    _ok "rt_fail 会先收 reader"
else
    _no "rt_fail 没调用 rt_reader_stop" ""
fi

echo
echo "== 11c) 旧层清理：.old、staging 残留、更早的层都删；active / baked / 换层前那一层留着（审计 #21） =="
mkdir -p "$T/base/dsh-0.1.0-rc.1" "$T/base/dsh-0.2.1-rc.2.old" "$T/base/.staging-dsh-0.1.9"
printf '{"layer":"dsh","version":"0.1.0-rc.1"}\n' >"$T/base/dsh-0.1.0-rc.1/.layer"
make_layer dsh 0.4.0-rc.1 "$PKG"
SVC_RUN install "$PKG/dsh-0.4.0-rc.1.tar.gz" >/dev/null 2>&1
SVC_RUN install "$PKG/dsh.json" >/dev/null 2>&1
run "换到 0.4.0-rc.1 -> 0" 0 SVC_RUN bootstrap --offline
if [ ! -e "$T/base/dsh-0.1.0-rc.1" ] && [ ! -e "$T/base/dsh-0.2.1-rc.2.old" ] && [ ! -e "$T/base/.staging-dsh-0.1.9" ]; then
    _ok "更早的层 / .old / staging 残留都清了"
else
    _no "旧层没清" "$(ls -A "$T/base" | tr '\n' ' ')"
fi
if [ "$(cat "$T/active" 2>/dev/null)" = "0.4.0-rc.1" ] && [ -d "$T/base/dsh-0.4.0-rc.1" ] \
   && [ -d "$T/base/dsh-0.2.1-rc.2" ] && [ -d "$T/base/dsh-0.2.0-rc.2" ] && [ -d "$T/base/node" ]; then
    _ok "active / 换层前那一层 / manifest 的 baked / node 层都留着"
else
    _no "该留的层被删了" "active=$(cat "$T/active" 2>/dev/null)；base: $(ls -A "$T/base" | tr '\n' ' ')"
fi

echo
echo "== 11e) 权限：umask 0（开机钩子 / root shell 的环境）下自举，基线不许别人写 =="
# 真机 2026-12-16：base/node 与 base/dsh-<ver> 落成 777，active 与两份 .layer 落成 666 ——
# 任何应用都能换掉层里的 bin/node、bin/dsh，而模块会以 root 运行它。
T5=$(mktemp -d /tmp/dsh-perm.XXXXXX)
PKG5=$(mktemp -d /tmp/dsh-pkg5.XXXXXX)
make_layer node 24.19.0 "$PKG5"
make_layer dsh 0.2.0-rc.2 "$PKG5"
printf '{"schema":1,"baked":"0.2.0-rc.2","baked_seq":1,"floor":"0.2.0-rc.2"}\n' >"$T5/manifest.json"
(
    umask 000
    export DSH_ROOT="$T5" DSH_RUNTIME=fake
    for _f in node-24.19.0.tar.gz node.json dsh-0.2.0-rc.2.tar.gz dsh.json; do
        sh "$SVC" install "$PKG5/$_f" >/dev/null 2>&1
    done
    sh "$SVC" bootstrap --offline >/dev/null 2>&1
)
_bad=""
for _p in base:755 inbox:755 state:755 run:700 log:700 \
    base/node:755 base/dsh-0.2.0-rc.2:755 base/node/.layer:644 base/dsh-0.2.0-rc.2/.layer:644 active:644; do
    _want=${_p##*:}
    _got=$(_mode_of "$T5/${_p%%:*}")
    [ "$_got" = "$_want" ] || _bad="$_bad ${_p%%:*}=$_got(要 $_want)"
done
if [ -z "$_bad" ] && [ "$(cat "$T5/active" 2>/dev/null)" = "0.2.0-rc.2" ]; then
    _ok "umask 0 下 10 个路径权限都对，active 指向没变"
else
    _no "umask 0 下的权限" "不对:$_bad；active=$(cat "$T5/active" 2>/dev/null)"
fi
rm -rf "$T5" "$PKG5" 2>/dev/null || true

echo
echo "== 11f) 容器里的解析器：/etc/resolv.conf 不可用时补一份，停容器时撤掉自己建的 =="
# 真机 2026-12-16：rootfs 的 /etc/resolv.conf 是指向 /run/systemd/resolve/stub-resolv.conf 的
# 悬空符号链接，容器里 DNS / TLS 全断（lookup EAI_AGAIN、https fetch failed）。
# rt_real_start 要 root + 真容器，这里把两个函数的原文抽出来单跑（与 service.sh 里是同一段文本）。
# 2026-12-17：8.8.8.8 / 8.8.4.4 在真机当前网络（5G + Clash）下从容器直连全部超时，改成四个、国内在前；
# 这里按整份内容逐字对（顺序也算）。
sed -n '/^rt_resolv_up()/,/^}/p;/^rt_resolv_down()/,/^}/p' "$SVC" >"$T/resolv.sh"
T6=$(mktemp -d /tmp/dsh-resolv.XXXXXX)
mkdir -p "$T6/a/etc" "$T6/b/etc" "$T6/c/etc" "$T6/d/etc"
ln -s /run/systemd/resolve/stub-resolv.conf "$T6/a/etc/resolv.conf"
printf 'nameserver 9.9.9.9\n' >"$T6/b/etc/resolv.conf"
# (d) 的链接指到 rootfs 外面一个独一无二的文件：它要是被写出来，就说明壳被链接骗了
_esc="dsh-resolv-escape.$$"
ln -s "../../../../$_esc" "$T6/d/etc/resolv.conf"
(
    . "$T/resolv.sh"
    rt_container_rootfs() { printf '%s' "$RF6"; }
    _want_ns="nameserver 223.5.5.5
nameserver 119.29.29.29
nameserver 8.8.8.8
nameserver 1.1.1.1"
    # (a) 悬空符号链接：把目标文件建出来；停容器时撤干净
    RF6="$T6/a"; RUN_DIR="$T6/a-run"; mkdir -p "$RUN_DIR"
    rt_resolv_up "$T6/a"; _rc=$?
    if [ "$_rc" -eq 0 ] && [ -s "$T6/a/run/systemd/resolve/stub-resolv.conf" ] && [ -f "$RUN_DIR/.resolv" ] \
       && [ "$(cat "$T6/a/run/systemd/resolve/stub-resolv.conf" 2>/dev/null)" = "$_want_ns" ]; then
        _ok "悬空链接：目标文件建出来了"
    else
        _no "悬空链接没补上" "rc=$_rc"
    fi
    rt_resolv_down
    if [ ! -e "$T6/a/run/systemd/resolve/stub-resolv.conf" ] && [ ! -e "$RUN_DIR/.resolv" ] \
       && [ ! -d "$T6/a/run/systemd" ]; then
        _ok "停容器：文件、标记、为它建的空目录都撤了"
    else
        _no "停容器后有残留" "$(find "$T6/a/run" "$RUN_DIR" 2>/dev/null | tr '\n' ' ')"
    fi
    # (b) 已有可用配置：不动
    RF6="$T6/b"; RUN_DIR="$T6/b-run"; mkdir -p "$RUN_DIR"
    rt_resolv_up "$T6/b"
    if [ "$(cat "$T6/b/etc/resolv.conf" 2>/dev/null)" = "nameserver 9.9.9.9" ] && [ ! -e "$RUN_DIR/.resolv" ]; then
        _ok "已有配置原样不动"
    else
        _no "已有配置被改了" "$(cat "$T6/b/etc/resolv.conf" 2>/dev/null)"
    fi
    # (c) 根本没有：建一个普通文件；停容器时撤掉
    RF6="$T6/c"; RUN_DIR="$T6/c-run"; mkdir -p "$RUN_DIR"
    rt_resolv_up "$T6/c"; _rc=$?
    if [ "$_rc" -eq 0 ] && [ -f "$T6/c/etc/resolv.conf" ] \
       && [ "$(cat "$T6/c/etc/resolv.conf" 2>/dev/null)" = "$_want_ns" ]; then
        _ok "没有 resolv.conf：建出普通文件"
    else
        _no "没有 resolv.conf 时没建" "rc=$_rc"
    fi
    rt_resolv_down
    if [ ! -e "$T6/c/etc/resolv.conf" ] && [ ! -e "$RUN_DIR/.resolv" ]; then
        _ok "停容器：普通文件撤了"
    else
        _no "停容器后普通文件还在" "$(ls -l "$T6/c/etc/resolv.conf" 2>&1 | tail -1)"
    fi
    # (d) 链接目标带 ..（会引到 rootfs 外面）：拒绝，一个字节都不写
    RF6="$T6/d"; RUN_DIR="$T6/d-run"; mkdir -p "$RUN_DIR"
    rt_resolv_up "$T6/d"; _rc=$?
    if [ "$_rc" -ne 0 ] && [ ! -e "$RUN_DIR/.resolv" ] && [ ! -e "$T6/d/etc/resolv.conf" ] \
       && [ ! -e "$(dirname "$(dirname "$T6")")/$_esc" ]; then
        _ok "链接带 .. 的：拒绝，没写到 rootfs 外面"
    else
        _no "带 .. 的链接没被拒绝" "rc=$_rc"
    fi
) >"$T6/out" 2>&1
while IFS= read -r _l; do
    case $_l in
        "  ok   "*) PASS=$((PASS + 1)) ;;
        "  FAIL "*) FAIL=$((FAIL + 1)) ;;
    esac
    printf '%s\n' "$_l"
done <"$T6/out"
# 接线：起容器时补、卸挂载时撤（静态检查）
if grep -q 'rt_resolv_up "\$_r"' "$SVC" && sed -n '/^rt_mounts_down()/,/^}/p' "$SVC" | grep -q 'rt_resolv_down'; then
    _ok "start 补解析器，rt_mounts_down 撤"
else
    _no "解析器没接上" "$(grep -n 'rt_resolv_up "\$_r"\|rt_resolv_down' "$SVC" | tr '\n' ' ')"
fi
rm -rf "$T6" 2>/dev/null || true

echo
echo "== 11g) 进容器的两处环境都带 LD_LIBRARY_PATH=\$RT_NODE/lib（node 层的 libatomic 靠它被找到）=="
# 真机 2026-12-16：Node 26 的官方二进制要 libatomic.so.1，chroot-distro 的精简 rootfs 里没有；
# node 层自带一份放在层的 lib/（容器里 /opt/dsh/node/lib）。版本校验与正式启动两处 env -i
# 少一处，容器里的 node 就起不来（dsh --version = 空）。真容器要 root，这里做接线检查：
# 从每个「chroot … env -i」起到命令行为止的续行里，都得有那一行。
_n_env=$(grep -c 'chroot "[$]_r" /usr/bin/env -i' "$SVC")
_n_ld=$(sed -n '/chroot "[$]_r" \/usr\/bin\/env -i/,/[^\\]$/p' "$SVC" \
    | grep -c 'LD_LIBRARY_PATH="[$]RT_NODE/lib"')
if [ "$_n_env" = "2" ] && [ "$_n_ld" = "2" ]; then
    _ok "两处 chroot env -i 都带 LD_LIBRARY_PATH"
else
    _no "进容器的环境漏了 LD_LIBRARY_PATH" "env -i 处数 / 带上的处数 = $_n_env / $_n_ld"
fi

echo
echo "== 11h) 起容器前的挂载点：umask 0 下 data/ 与 rootfs 里的挂载点都不许别人写 =="
# 真机 2026-12-17：data/ 落成 777（壳只把 data/.dsh 钉成 700）—— 能进 /data/local 的任何应用都能把
# .dsh 整个改名换掉（改名只看父目录的写权限），壳随后把它 bind 进容器给 root 跑。
# rootfs 里的 /opt/dsh、/opt/dsh/node、/opt/dsh/current、/root/.dsh 也是壳 mkdir -p 出来的 777。
# 真容器要 root：把 rt_prepare_dirs 的原文抽出来单跑（与 service.sh 里是同一段文本）。
T7=$(mktemp -d /tmp/dsh-dirs.XXXXXX)
sed -n '/^rt_prepare_dirs()/,/^}/p' "$SVC" >"$T7/dirs.sh"
(
    umask 000
    DSH_ROOT="$T7"; DSH_HOME_HOST="$T7/data/.dsh"; DSH_WS_HOST="$T7/workspace"   # 工作区本身见 11i
    RT_ROOT=/opt/dsh; RT_NODE=$RT_ROOT/node; RT_DSH=$RT_ROOT/current; RT_HOME_IN=/root/.dsh
    RT_WS_IN=/home/workspace; RT_WS_PATCH=/etc/dsh-chroot/workspace.patch.yml
    ssh_ok() { return 1; }
    bridge_ok() { return 1; }
    . "$T7/dirs.sh"
    rt_prepare_dirs "$T7/rootfs"
) >/dev/null 2>&1
_bad=""
for _p in data:700 data/.dsh:700 rootfs/opt/dsh:755 rootfs/opt/dsh/node:755 \
    rootfs/opt/dsh/current:755 rootfs/root/.dsh:700; do
    _want=${_p##*:}
    _got=$(_mode_of "$T7/${_p%%:*}")
    [ "$_got" = "$_want" ] || _bad="$_bad ${_p%%:*}=$_got(要 $_want)"
done
if [ -z "$_bad" ] && [ -d "$T7/rootfs/opt/dsh/node" ] && [ -d "$T7/rootfs/opt/dsh/current" ] \
   && [ -d "$T7/rootfs/root/.dsh" ]; then
    _ok "umask 0 下 data/ 与 data/.dsh 都是 700，rootfs 里的 4 个挂载点 755 / 700"
else
    _no "起容器前的挂载点" "不对:$_bad；rootfs: $(find "$T7/rootfs" 2>/dev/null | tr '\n' ' ')"
fi
# 接线：rt_real_start 真的调它（静态检查）
if sed -n '/^rt_real_start()/,/^}/p' "$SVC" | grep -q 'rt_prepare_dirs "\$_r"'; then
    _ok "rt_real_start 调 rt_prepare_dirs"
else
    _no "rt_prepare_dirs 没接上" "$(grep -n 'rt_prepare_dirs' "$SVC" | tr '\n' ' ')"
fi
rm -rf "$T7" 2>/dev/null || true

echo
echo "== 11i) 工作区（ADR-031）：第三个宿主目录 700、挂载点 700、默认工作区 overlay、挂载表认识它 =="
# 2026-12-17 决定：工作环境与本体（base，只读）、DSH 数据（data/.dsh）各管各的，可删可重建。
# 真容器要 root：把三个函数的原文抽出来单跑（与 service.sh 里是同一段文本）。
T8=$(mktemp -d /tmp/dsh-ws.XXXXXX)
sed -n '/^rt_prepare_dirs()/,/^}/p;/^rt_workspace_patch()/,/^}/p;/^rt_foreign_mounts()/,/^}/p' "$SVC" >"$T8/ws.sh"
(
    umask 000
    DSH_ROOT="$T8/root"; DSH_HOME_HOST="$T8/root/data/.dsh"; DSH_WS_HOST="$T8/root/workspace"
    RT_ROOT=/opt/dsh; RT_NODE=$RT_ROOT/node; RT_DSH=$RT_ROOT/current; RT_HOME_IN=/root/.dsh
    RT_WS_IN=/home/workspace; RT_WS_PATCH=/etc/dsh-chroot/workspace.patch.yml
    RT_SSH=$RT_ROOT/ssh; RT_SSH_STATE_IN=/root/.ssh; RT_BRIDGE=$RT_ROOT/bridge; RT_TOOLS=$RT_ROOT/tools
    ssh_ok() { return 1; }
    bridge_ok() { return 1; }
    tools_ok() { return 1; }
    . "$T8/ws.sh"

    # (a) rootfs 里没有 /home：壳建出来的 /home 钉 755，挂载点 700，宿主 workspace 700
    rt_prepare_dirs "$T8/rf"
    _bad=""
    for _p in root/workspace:700 rf/home:755 rf/home/workspace:700; do
        _want=${_p##*:}
        _got=$(_mode_of "$T8/${_p%%:*}")
        [ "$_got" = "$_want" ] || _bad="$_bad ${_p%%:*}=$_got(要 $_want)"
    done
    if [ -z "$_bad" ]; then
        _ok "umask 0 下 workspace 700、rootfs 的 /home 755、挂载点 700"
    else
        _no "工作区目录权限" "不对:$_bad"
    fi

    # (b) /home 本来就在（750）：不是壳建的，不碰
    mkdir -p "$T8/rf2/home"; chmod 750 "$T8/rf2/home"
    rt_prepare_dirs "$T8/rf2"
    if [ "$(_mode_of "$T8/rf2/home")" = "750" ] && [ "$(_mode_of "$T8/rf2/home/workspace")" = "700" ]; then
        _ok "已有的 /home 不改权限（750 仍是 750），挂载点照样 700"
    else
        _no "已有的 /home 被改了" "home=$(_mode_of "$T8/rf2/home") ws=$(_mode_of "$T8/rf2/home/workspace")"
    fi

    # (c) overlay：内容逐字对、0644、目录 0755；被改坏了重写回，不留临时文件
    _want="# DSH-Chroot 写入（ADR-031）：默认工作区落在挂载进来的 $RT_WS_IN 下。壳每次启动重写。
- id: workspace-controller
  config:
    documentsDirectory: $RT_WS_IN/Documents"
    _pf="$T8/rf$RT_WS_PATCH"
    rt_workspace_patch "$T8/rf"; _rc=$?
    if [ "$_rc" -eq 0 ] && [ "$(cat "$_pf" 2>/dev/null)" = "$_want" ] \
       && [ "$(_mode_of "$_pf")" = "644" ] && [ "$(_mode_of "$T8/rf/etc/dsh-chroot")" = "755" ]; then
        _ok "overlay 写出来了（内容逐字对，0644，目录 0755）"
    else
        _no "overlay 没写对" "rc=$_rc mode=$(_mode_of "$_pf") 内容: $(cat "$_pf" 2>/dev/null | tr '\n' '|')"
    fi
    printf 'x\n' >"$_pf"
    rt_workspace_patch "$T8/rf"
    if [ "$(cat "$_pf" 2>/dev/null)" = "$_want" ] \
       && [ -z "$(ls "$T8/rf/etc/dsh-chroot" 2>/dev/null | grep '\.tmp\.')" ]; then
        _ok "overlay 被改坏后重写回原样，不留临时文件"
    else
        _no "overlay 没重写" "$(ls "$T8/rf/etc/dsh-chroot" 2>/dev/null | tr '\n' ' ')"
    fi

    # (d) rootfs 路径不是目录：拒绝，不硬写
    printf 'x\n' >"$T8/notadir"
    rt_workspace_patch "$T8/notadir"; _rc=$?
    if [ "$_rc" -ne 0 ] && [ ! -e "$T8/notadir$RT_WS_PATCH" ]; then
        _ok "rootfs 不是目录时返回失败"
    else
        _no "rootfs 不是目录却没拒绝" "rc=$_rc"
    fi

    # (e) 挂载表：工作区这条是壳自己挂的，不算「壳没登记的挂载」；别的照样报
    MOUNTS_FILE="$T8/mounts"
    {
        printf '/dev/block/dm-0 / ext4 rw 0 0\n'
        printf '/data/local/dsh/base/node %s/opt/dsh/node ext4 ro 0 0\n' "$T8/rf"
        printf '/data/local/dsh/base/dsh %s/opt/dsh/current ext4 ro 0 0\n' "$T8/rf"
        printf '/data/local/dsh/data/.dsh %s/root/.dsh ext4 rw 0 0\n' "$T8/rf"
        printf '/data/local/dsh/workspace %s/home/workspace ext4 rw 0 0\n' "$T8/rf"
        printf 'proc %s/proc proc rw 0 0\n' "$T8/rf"
        printf 'tmpfs %s/dev tmpfs rw 0 0\n' "$T8/rf"
        printf 'devpts %s/dev/pts devpts rw 0 0\n' "$T8/rf"
    } >"$MOUNTS_FILE"
    _fm=$(rt_foreign_mounts "$T8/rf")
    if [ -z "$_fm" ]; then
        _ok "7 条壳自己挂的都认识（含 /home/workspace），没有「未登记的挂载」"
    else
        _no "工作区挂载被当成了未登记的挂载" "$_fm"
    fi
    printf '/data/media %s/sdcard sdcardfs rw 0 0\n' "$T8/rf" >>"$MOUNTS_FILE"
    _fm=$(rt_foreign_mounts "$T8/rf")
    if [ "$_fm" = "$T8/rf/sdcard" ]; then
        _ok "别的挂载（/sdcard）照样报出来"
    else
        _no "未登记的挂载没报出来" "得到: $_fm"
    fi
) >"$T8/out" 2>&1
while IFS= read -r _l; do
    case $_l in
        "  ok   "*) PASS=$((PASS + 1)) ;;
        "  FAIL "*) FAIL=$((FAIL + 1)) ;;
    esac
    printf '%s\n' "$_l"
done <"$T8/out"
# 接线（静态检查）：起挂上、停卸掉、起容器前写 overlay、dsh 以工作区为 cwd 并带 --patch
_up=$(sed -n '/^rt_mounts_up()/,/^}/p' "$SVC")
_down=$(sed -n '/^rt_mounts_down()/,/^}/p' "$SVC")
_start=$(sed -n '/^rt_real_start()/,/^}/p' "$SVC")
_cmd=$(sed -n '/chroot "[$]_r" \/usr\/bin\/env -i/,/[^\\]$/p' "$SVC")
if printf '%s' "$_up" | grep -q 'rt_bind "\$DSH_WS_HOST" "\$_r\$RT_WS_IN" rw' \
   && printf '%s' "$_down" | grep -q '"\$_r\$RT_WS_IN"' \
   && printf '%s' "$_start" | grep -q 'rt_workspace_patch "\$_r"'; then
    _ok "rt_mounts_up 挂工作区、rt_mounts_down 卸它、rt_real_start 写 overlay"
else
    _no "工作区挂载没接上" "$(printf '%s' "$_up$_down$_start" | grep -n 'RT_WS_IN\|rt_workspace_patch' | tr '\n' ' ')"
fi
if printf '%s' "$_cmd" | grep -q "cd \"\$1\"" && printf '%s' "$_cmd" | grep -q 'sh "\$RT_WS_IN"' \
   && printf '%s' "$_cmd" | grep -q -- '\$(rt_patch_args) --port' \
   && [ "$(grep -c -- '\$(rt_patch_args)' "$SVC")" = "1" ]; then
    _ok "dsh 以 /home/workspace 为 cwd 启动，--patch 由 rt_patch_args 给出、排在应用参数之前（全文只有这一处）"
else
    _no "启动命令行不对" "$(printf '%s' "$_cmd" | tr '\n' '|')"
fi
rm -rf "$T8" 2>/dev/null || true

echo
echo "== 11j) 会话日志上传默认关闭（ADR-032）：overlay 钉 enabled: false；建了放行标记就不写、不传 =="
# dsh-base 给每个 profile 都挂 session-log-deepseek（默认 enabled: true），会话日志事件随官方 DeepSeek 请求上传。
# 模块用第二个 --patch overlay 钉成关；放行标记 $STATE_DIR/session-log-deepseek 在时，overlay 撤掉、命令行也不传它。
T9=$(mktemp -d /tmp/dsh-slog.XXXXXX)
sed -n '/^rt_session_log_patch()/,/^}/p;/^rt_patch_args()/,/^}/p' "$SVC" >"$T9/slog.sh"
(
    umask 000
    STATE_DIR="$T9/state"; mkdir -p "$STATE_DIR"
    RT_WS_PATCH=/etc/dsh-chroot/workspace.patch.yml
    RT_SL_PATCH=/etc/dsh-chroot/session-log.patch.yml
    RF9="$T9/rf"
    rt_container_rootfs() { printf '%s' "$RF9"; }
    . "$T9/slog.sh"
    _want="# DSH-Chroot 写入（ADR-032）：会话日志不上传（隐私）。壳每次启动重写；放开见 service.sh 里的说明。
- id: session-log-deepseek
  config:
    enabled: false"

    # (a) 默认：写出来（内容逐字对、0644）
    rt_session_log_patch "$RF9"; _rc=$?
    if [ "$_rc" -eq 0 ] && [ "$(cat "$RF9$RT_SL_PATCH" 2>/dev/null)" = "$_want" ] \
       && [ "$(_mode_of "$RF9$RT_SL_PATCH")" = "644" ]; then
        _ok "默认：overlay 写出来了（session-log-deepseek → enabled: false，0644）"
    else
        _no "默认没写对" "rc=$_rc mode=$(_mode_of "$RF9$RT_SL_PATCH") 内容: $(cat "$RF9$RT_SL_PATCH" 2>/dev/null | tr '\n' '|')"
    fi

    # (b) 放行标记：overlay 撤掉，启动命令行只剩工作区那一个 --patch
    : >"$STATE_DIR/session-log-deepseek"
    rt_session_log_patch "$RF9"; _rc=$?
    if [ "$_rc" -eq 0 ] && [ ! -e "$RF9$RT_SL_PATCH" ] && [ "$(rt_patch_args)" = "--patch $RT_WS_PATCH" ]; then
        _ok "建了放行标记：overlay 撤掉，命令行只剩工作区那一个 --patch"
    else
        _no "放行标记没生效" "rc=$_rc args=$(rt_patch_args)"
    fi

    # (c) 撤掉标记：overlay 回来，命令行两个 --patch
    rm -f "$STATE_DIR/session-log-deepseek"
    rt_session_log_patch "$RF9"
    if [ "$(cat "$RF9$RT_SL_PATCH" 2>/dev/null)" = "$_want" ] \
       && [ "$(rt_patch_args)" = "--patch $RT_WS_PATCH --patch $RT_SL_PATCH" ]; then
        _ok "撤掉放行标记：overlay 回来，命令行两个 --patch"
    else
        _no "撤掉标记后没恢复" "args=$(rt_patch_args)"
    fi

    # (d) rootfs 不是目录：拒绝
    printf 'x\n' >"$T9/notadir"
    rt_session_log_patch "$T9/notadir"; _rc=$?
    if [ "$_rc" -ne 0 ] && [ ! -e "$T9/notadir$RT_SL_PATCH" ]; then
        _ok "rootfs 不是目录时返回失败"
    else
        _no "rootfs 不是目录却没拒绝" "rc=$_rc"
    fi
) >"$T9/out" 2>&1
while IFS= read -r _l; do
    case $_l in
        "  ok   "*) PASS=$((PASS + 1)) ;;
        "  FAIL "*) FAIL=$((FAIL + 1)) ;;
    esac
    printf '%s\n' "$_l"
done <"$T9/out"
# 接线（静态检查）：起容器前写；钉不成关就不起
_start=$(sed -n '/^rt_real_start()/,/^}/p' "$SVC")
if printf '%s' "$_start" | grep -q 'rt_session_log_patch "\$_r"' \
   && printf '%s' "$_start" | grep -q '会话日志上传钉不成关'; then
    _ok "rt_real_start 写会话日志 overlay，失败就不起"
else
    _no "会话日志 overlay 没接上" "$(printf '%s' "$_start" | grep -n 'rt_session_log_patch\|钉不成关' | tr '\n' ' ')"
fi
rm -rf "$T9" 2>/dev/null || true

echo
echo "== 11k) 容器里的 dsh 用 umask 022 起（工作区里不再建出 777 的目录）=="
# 真机 2026-12-17：DSH 在工作区里建的目录是 777 —— 容器里的 dsh 继承了开机钩子的 umask 0。
# 把启动命令行里那段「容器里的 sh」的原文抽出来单跑：它得先 umask 022，再 cd，再 exec。
T10=$(mktemp -d /tmp/dsh-umask.XXXXXX)
_inner=$(sed -n "s#.*/bin/sh -c '\([^']*\)' sh \"\\\$RT_WS_IN\".*#\1#p" "$SVC")
if [ -n "$_inner" ] && [ "$(printf '%s' "$_inner" | wc -l)" -eq 0 ]; then
    mkdir -p "$T10/ws"
    ( umask 000; sh -c "$_inner" sh "$T10/ws" sh -c 'mkdir d; : > f' ) >/dev/null 2>&1
    if [ "$(_mode_of "$T10/ws/d")" = "755" ] && [ "$(_mode_of "$T10/ws/f")" = "644" ]; then
        _ok "umask 0 下经这段 sh 建出来的目录 755、文件 644"
    else
        _no "umask 没钉住" "d=$(_mode_of "$T10/ws/d") f=$(_mode_of "$T10/ws/f") inner=$_inner"
    fi
    ( umask 000; sh -c "$_inner" sh "$T10/nonexistent" sh -c 'exit 0' ) >/dev/null 2>&1
    if [ "$?" -ne 0 ]; then
        _ok "工作区进不去时仍然失败（不 exec）"
    else
        _no "工作区进不去却没失败"
    fi
else
    _no "抽不出容器里那段 sh" "inner=$_inner"
fi
rm -rf "$T10" 2>/dev/null || true

echo
echo "== 11l) ssh authorize：只收干净的公钥行，写进模块域的 authorized_keys（0600），重复的不重写 =="
# ADR-033：应用首次启动生成密钥对，公钥用 `dsh-ctl ssh authorize <公钥文件>` 写进模块域。
# 带 options（command=… 之类）的行、类型不认识的、base64 不合法的 —— 整份拒绝，一个字节都不写。
T12=$(mktemp -d /tmp/dsh-sshauth.XXXXXX)
K1="AAAAC3NzaC1lZDI1NTE5AAAAIGQ7Xk8V3v5m1cQ0Zq2Yl0hXyTgR6sPq9wBvN4dKfEoJ"
K2="AAAAB3NzaC1yc2EAAAADAQABAAABgQDf7Yl0hXyTgR6sPq9wBvN4dKfEoJGQ7Xk8V3v5m1cQ0Zq2"
AK="$T12/ssh/authorized_keys"
A12() { DSH_ROOT="$T12" sh "$SVC" ssh authorize "$1" 2>&1; }
printf 'ssh-ed25519 %s pixel-user0\n\n# 注释行\nssh-rsa %s backup-key\n' "$K1" "$K2" >"$T12/two.pub"
_out=$(A12 "$T12/two.pub"); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$(wc -l <"$AK" 2>/dev/null | tr -d ' ')" = "2" ] \
   && [ "$(_mode_of "$AK")" = "600" ] && [ "$(_mode_of "$T12/ssh")" = "700" ] \
   && grep -q "^ssh-ed25519 $K1 pixel-user0\$" "$AK" && grep -q "^ssh-rsa $K2 backup-key\$" "$AK" \
   && printf '%s' "$_out" | grep -q '新增 2 把'; then
    _ok "两把干净的公钥：写进去了（2 行，文件 0600，目录 0700，注释保留）"
else
    _no "两把公钥没写对" "rc=$_rc: $_out；文件: $(cat "$AK" 2>/dev/null | tr '\n' '|')"
fi
_out=$(A12 "$T12/two.pub"); _rc=$?
if [ "$_rc" -eq 0 ] && [ "$(wc -l <"$AK" | tr -d ' ')" = "2" ] && printf '%s' "$_out" | grep -q '新增 0 把'; then
    _ok "同一份再授权一次：新增 0 把，不重复写"
else
    _no "重复授权写重了" "rc=$_rc: $_out"
fi
printf 'ssh-ed25519 %s a\nssh-ed25519 %s b\n' "$K1" "$K1" >"$T12/dup.pub"
A12 "$T12/dup.pub" >/dev/null 2>&1
if [ "$(wc -l <"$AK" | tr -d ' ')" = "2" ]; then
    _ok "同一份文件里重复的同一把：只算一把"
else
    _no "文件内重复被写了两次" "$(cat "$AK" | tr '\n' '|')"
fi
_before=$(cat "$AK")
_bad=0
printf 'command="/bin/sh" ssh-ed25519 %s x\n' "$K1" >"$T12/opt.pub"; A12 "$T12/opt.pub" >/dev/null 2>&1 || _bad=$((_bad + 1))
printf 'ssh-dss %s x\n' "$K1" >"$T12/dss.pub"; A12 "$T12/dss.pub" >/dev/null 2>&1 || _bad=$((_bad + 1))
printf 'ssh-ed25519 not+base64! x\n' "$K1" >"$T12/b64.pub"; A12 "$T12/b64.pub" >/dev/null 2>&1 || _bad=$((_bad + 1))
: >"$T12/empty.pub"; A12 "$T12/empty.pub" >/dev/null 2>&1 || _bad=$((_bad + 1))
ln -s "$T12/two.pub" "$T12/link.pub"; A12 "$T12/link.pub" >/dev/null 2>&1 || _bad=$((_bad + 1))
A12 "$T12/nope.pub" >/dev/null 2>&1 || _bad=$((_bad + 1))
DSH_ROOT="$T12" sh "$SVC" ssh list >/dev/null 2>&1 || _bad=$((_bad + 1))
if [ "$_bad" -eq 7 ] && [ "$(cat "$AK")" = "$_before" ]; then
    _ok "带 options / 类型不认识 / base64 不合法 / 空文件 / 符号链接 / 不存在 / 别的子命令：7 种都拒，文件一个字节没动"
else
    _no "该拒的没拒全" "拒了 $_bad / 7 种；文件变了吗: $([ "$(cat "$AK")" = "$_before" ] && echo 没变 || echo 变了)"
fi
rm -rf "$T12" 2>/dev/null || true

echo
echo "== 11m) ssh 的接线（ADR-033）：层与状态目录的权限、只听 127.0.0.1、仅密钥、端口来自 manifest =="
T13=$(mktemp -d /tmp/dsh-sshwire.XXXXXX)
sed -n '/^rt_prepare_dirs()/,/^}/p;/^rt_runtime_opts()/,/^}/p;/^json_field()/,/^}/p;/^json_num()/,/^}/p' "$SVC" >"$T13/wire.sh"
(
    umask 000
    DSH_ROOT="$T13/root"; DSH_HOME_HOST="$T13/root/data/.dsh"; DSH_WS_HOST="$T13/root/workspace"
    SSH_STATE_DIR="$T13/root/ssh"
    RT_ROOT=/opt/dsh; RT_NODE=$RT_ROOT/node; RT_DSH=$RT_ROOT/current; RT_HOME_IN=/root/.dsh
    RT_WS_IN=/home/workspace; RT_SSH=$RT_ROOT/ssh; RT_SSH_STATE_IN=/root/.ssh
    RT_BRIDGE=$RT_ROOT/bridge; RT_DSN_DIR=/run/dsh-chroot; RT_TOOLS=$RT_ROOT/tools
    . "$T13/wire.sh"
    # (a) 没装 ssh / bridge / tools 层：什么都不建
    ssh_ok() { return 1; }
    bridge_ok() { return 1; }
    tools_ok() { return 1; }
    rt_prepare_dirs "$T13/rf-none"
    if [ ! -e "$T13/root/ssh" ] && [ ! -e "$T13/rf-none$RT_SSH" ] && [ ! -e "$T13/rf-none$RT_SSH_STATE_IN" ] \
       && [ ! -e "$T13/rf-none$RT_BRIDGE" ] && [ ! -e "$T13/rf-none$RT_DSN_DIR" ] \
       && [ ! -e "$T13/rf-none$RT_TOOLS" ]; then
        _ok "没装 ssh / bridge / tools 层：模块域的 ssh 状态、两个挂载点、桥接挂载点与连接信息目录、tools 挂载点都不建"
    else
        _no "没装可选层却建了东西" "$(find "$T13/root/ssh" "$T13/rf-none" 2>/dev/null | tr '\n' ' ')"
    fi
    # (b) 装了：状态 700 / hostkeys 700 / 层挂载点 755 / /root/.ssh 700
    ssh_ok() { return 0; }
    rt_prepare_dirs "$T13/rf"
    _bad=""
    for _p in root/ssh:700 root/ssh/hostkeys:700 rf/opt/dsh/ssh:755 rf/root/.ssh:700; do
        _want=${_p##*:}
        _got=$(_mode_of "$T13/${_p%%:*}")
        [ "$_got" = "$_want" ] || _bad="$_bad ${_p%%:*}=$_got(要 $_want)"
    done
    if [ -z "$_bad" ]; then
        _ok "装了 ssh 层：模块域 ssh/ 与 hostkeys/ 700，层挂载点 755，/root/.ssh 700"
    else
        _no "ssh 目录权限" "不对:$_bad"
    fi
    # (b2) 装了 bridge 层：层挂载点 755，放连接信息的目录 700（token 只给 root 读）
    bridge_ok() { return 0; }
    rt_prepare_dirs "$T13/rf-bridge"
    _bad=""
    for _p in rf-bridge/opt/dsh/bridge:755 rf-bridge/run/dsh-chroot:700; do
        _want=${_p##*:}
        _got=$(_mode_of "$T13/${_p%%:*}")
        [ "$_got" = "$_want" ] || _bad="$_bad ${_p%%:*}=$_got(要 $_want)"
    done
    if [ -z "$_bad" ]; then
        _ok "装了 bridge 层：层挂载点 755，/run/dsh-chroot 700"
    else
        _no "bridge 目录权限" "不对:$_bad"
    fi
    bridge_ok() { return 1; }
    # (c) 端口：manifest 的 runtime.ssh_port；0 / 越界 / 乱写都退回 22
    MANIFEST_FILE="$T13/m1.json"; printf '{"runtime":{"port":0,"ssh_port":22022}}\n' >"$MANIFEST_FILE"
    rt_runtime_opts; _p1=$RT_SSH_PORT
    MANIFEST_FILE="$T13/m2.json"; printf '{"runtime":{"port":0,"ssh_port":0}}\n' >"$MANIFEST_FILE"
    rt_runtime_opts; _p2=$RT_SSH_PORT
    MANIFEST_FILE="$T13/m3.json"; printf '{"runtime":{"port":0,"ssh_port":70000}}\n' >"$MANIFEST_FILE"
    rt_runtime_opts; _p3=$RT_SSH_PORT
    MANIFEST_FILE="$T13/m4.json"; printf '{"runtime":{"port":0,"ssh_port":"22"}}\n' >"$MANIFEST_FILE"
    rt_runtime_opts; _p4=$RT_SSH_PORT
    MANIFEST_FILE=""
    rt_runtime_opts; _p5=$RT_SSH_PORT
    if [ "$_p1" = "22022" ] && [ "$_p2" = "22" ] && [ "$_p3" = "22" ] && [ "$_p4" = "22" ] && [ "$_p5" = "22" ]; then
        _ok "ssh 端口：manifest 的 ssh_port=22022 生效；0 / 越界 / 带引号 / 没有 manifest 都退回 22"
    else
        _no "ssh 端口读错了" "22022→$_p1 0→$_p2 70000→$_p3 引号→$_p4 无→$_p5"
    fi
) >"$T13/out" 2>&1
while IFS= read -r _l; do
    case $_l in
        "  ok   "*) PASS=$((PASS + 1)) ;;
        "  FAIL "*) FAIL=$((FAIL + 1)) ;;
    esac
    printf '%s\n' "$_l"
done <"$T13/out"
# 静态接线
_up=$(sed -n '/^rt_mounts_up()/,/^}/p' "$SVC")
_down=$(sed -n '/^rt_mounts_down()/,/^}/p' "$SVC")
_start=$(sed -n '/^rt_real_start()/,/^}/p' "$SVC")
_sshd=$(sed -n '/^rt_sshd_start()/,/^}/p' "$SVC")
if printf '%s' "$_up" | grep -q 'rt_bind "\$SSH_DIR" "\$_r\$RT_SSH" ro' \
   && printf '%s' "$_up" | grep -q 'rt_bind "\$SSH_STATE_DIR" "\$_r\$RT_SSH_STATE_IN" rw' \
   && printf '%s' "$_down" | grep -q 'rt_sshd_stop' \
   && printf '%s' "$_down" | grep -q '"\$_r\$RT_SSH_STATE_IN" "\$_r\$RT_SSH"' \
   && printf '%s' "$_start" | grep -q 'rt_sshd_start "\$_r"'; then
    _ok "起：层 ro + 状态 rw 挂上、sshd 起；停：先 rt_sshd_stop 再卸这两条"
else
    _no "ssh 挂载没接上" "$(printf '%s' "$_up$_down$_start" | grep -n 'RT_SSH\|rt_sshd' | tr '\n' ' ')"
fi
if printf '%s' "$_sshd" | grep -q 'dropbear" -V >"\$_svf" 2>&1' \
   && printf '%s' "$_sshd" | grep -q '\*Dropbear\*'; then
    _ok "预检：dropbear -V 的两路输出一起收，认版本行（版本打在 stderr，只看 stdout 会误判成加载不了）"
else
    _no "sshd 预检不对" "$(printf '%s' "$_sshd" | grep -n 'dropbear\" -V\|Dropbear' | tr '\n' '|')"
fi
if printf '%s' "$_sshd" | grep -q -- '-F -E -m -s -g' \
   && printf '%s' "$_sshd" | grep -q -- ' -j -k -p "127.0.0.1:\$RT_SSH_PORT"' \
   && [ "$(printf '%s' "$_sshd" | grep -c -- ' -r "\$RT_SSH_STATE_IN/hostkeys/dropbear_')" = "2" ] \
   && ! printf '%s' "$_sshd" | grep -q -- ' -w' \
   && ! printf '%s' "$_sshd" | grep -q -- ' -R'; then
    _ok "sshd 命令行：前台、日志进 stderr、禁密码（-s -g）、禁端口转发（-j -k）、只听 127.0.0.1:<port>、两把 -r 主机密钥；没有 -w（禁 root）也没有 -R（临时密钥）"
else
    _no "sshd 命令行不对" "$(printf '%s' "$_sshd" | grep -n 'dropbear\"' | tr '\n' '|')"
fi
if grep -q 'ssh-\*.tar.gz)  _kind=ssh' "$SVC" && grep -q "printf 'ssh       : " "$SVC" \
   && grep -q 'ssh) do_ssh "\$@"' "$SVC"; then
    _ok "install 收 ssh-*.tar.gz、status 报 ssh、ssh 动词分发到 do_ssh"
else
    _no "ssh 的动词没接上" "$(grep -n 'ssh-\*.tar.gz\|do_ssh\|ssh       :' "$SVC" | tr '\n' ' ')"
fi
# bridge（ADR-034）的接线：层 ro 挂、PATH 里的符号链接、连接信息 0600、停容器时撤、status 一行
_bup=$(sed -n '/^rt_mounts_up()/,/^}/p' "$SVC")
_bdown=$(sed -n '/^rt_mounts_down()/,/^}/p' "$SVC")
_dsn=$(sed -n '/^rt_dsn_up()/,/^}/p' "$SVC")
_start=$(sed -n '/^rt_real_start()/,/^}/p' "$SVC")
if printf '%s' "$_bup" | grep -q 'rt_bind "\$BRIDGE_DIR" "\$_r\$RT_BRIDGE" ro' \
   && printf '%s' "$_bup" | grep -q 'ln -sfn "\$RT_BRIDGE/dsh-bridge" "\$_r\$RT_BRIDGE_LINK"' \
   && printf '%s' "$_bdown" | grep -q 'rt_bridge_down "\$_r"' \
   && printf '%s' "$_bdown" | grep -q '"\$_r\$RT_BRIDGE"' \
   && printf '%s' "$_dsn" | grep -q 'umask 077' \
   && printf '%s' "$_dsn" | grep -q 'chmod 700 "\$_dr\$RT_DSN_DIR"' \
   && printf '%s' "$_start" | grep -q 'rt_dsn_up "\$_r" "\$_port" "\$_token"' \
   && grep -q "printf 'bridge    : " "$SVC" \
   && grep -q 'bridge-\*.tar.gz) _kind=bridge' "$SVC"; then
    _ok "bridge 接线：层 ro 挂到 /opt/dsh/bridge、/usr/local/bin/dsh-bridge 符号链接、连接信息 0600（目录 700）、停时撤、status 一行、install 收 bridge-*.tar.gz"
else
    _no "bridge 的接线不对" "$(grep -n 'RT_BRIDGE\|rt_dsn_up\|rt_bridge_down\|bridge    :' "$SVC" | tr '\n' ' ')"
fi
rm -rf "$T13" 2>/dev/null || true

echo
echo "== 11n) 等 sshd 就绪（ADR-033）：pid 文件迟到 / 进程死了 / 没在听 / 一直没出现，四种情况分开判 =="
# 真机 2026-12-17：刚 fork 出去时 pid 文件还没写出来，旧实现把「文件不存在」当成「sshd 立刻退出了」，
# 删掉 pid 文件、判失败，sshd 却照常起来 → 停容器时认不出它，留下孤儿（占着 22 端口）。
T14=$(mktemp -d /tmp/dsh-sshwait.XXXXXX)
sed -n '/^rt_sshd_wait()/,/^}/p' "$SVC" >"$T14/wait.sh"
if sed -n '/^rt_sshd_start()/,/^}/p' "$SVC" | grep -q 'rt_sshd_wait 10'; then
    _ok "rt_sshd_start 把「等就绪」交给 rt_sshd_wait"
else
    _no "rt_sshd_start 没调 rt_sshd_wait"
fi
(
    . "$T14/wait.sh"
    log() { printf '%s\n' "$*" >>"$T14/log"; }
    rt_sshd_stop() { printf 'stop\n' >>"$T14/log"; }
    _sl="$T14/sshd.log"; RT_SSH_PORT=22
    SSHD_PID_FILE="$T14/sshd.pid"; SSHD_PID_STAMP="$T14/sshd.pid.stamp"
    RT_TCP_FILE="$T14/tcp"
    printf '  sl  local_address rem_address   st\n  0: 0100007F:0016 00000000:0000 0A\n' >"$RT_TCP_FILE"
    # (a) pid 文件迟到（刚 fork 出去还没写）：第一次「睡醒」才出现 → 就绪，pid 文件留着
    : >"$T14/log"; rm -f "$SSHD_PID_FILE" "$SSHD_PID_STAMP"
    sleep() { printf '%s\n' "$$" >"$SSHD_PID_FILE"; }
    rt_sshd_wait 5; _rc=$?
    if [ "$_rc" -eq 0 ] && [ "$(cat "$SSHD_PID_FILE" 2>/dev/null)" = "$$" ] && grep -q '就绪' "$T14/log" \
       && ! grep -q '立刻退出' "$T14/log"; then
        _ok "pid 文件迟到：等到它出现再判，就绪（0），pid 文件留着"
    else
        _no "pid 文件迟到时判错了" "rc=$_rc log=$(tr '\n' '|' <"$T14/log")"
    fi
    # (b) pid 有了、进程没了（端口被占，dropbear 立刻退出）→ 1，pid 文件清掉
    : >"$T14/log"; rm -f "$SSHD_PID_FILE" "$SSHD_PID_STAMP"
    sleep() { :; }
    ( exit 0 ) & _dead=$!; wait "$_dead"
    printf '%s\n' "$_dead" >"$SSHD_PID_FILE"; printf '1\n' >"$SSHD_PID_STAMP"
    rt_sshd_wait 5; _rc=$?
    if [ "$_rc" -eq 1 ] && grep -q '立刻退出' "$T14/log" && [ ! -e "$SSHD_PID_FILE" ] && [ ! -e "$SSHD_PID_STAMP" ]; then
        _ok "pid 有了、进程没了：判「立刻退出了」（1），pid 文件清掉"
    else
        _no "进程死了却没判失败" "rc=$_rc log=$(tr '\n' '|' <"$T14/log")"
    fi
    # (c) 进程活着、端口没在听 → 等满次数后 1，并叫 rt_sshd_stop 收掉它（pid 文件留着给它认）
    : >"$T14/log"; rm -f "$SSHD_PID_FILE" "$SSHD_PID_STAMP"
    printf '  sl  local_address rem_address   st\n  0: 0100007F:1F90 00000000:0000 0A\n' >"$RT_TCP_FILE"
    printf '%s\n' "$$" >"$SSHD_PID_FILE"; printf '1\n' >"$SSHD_PID_STAMP"
    rt_sshd_wait 3; _rc=$?
    if [ "$_rc" -eq 1 ] && grep -q '没在' "$T14/log" && grep -q '^stop$' "$T14/log" && [ -e "$SSHD_PID_FILE" ]; then
        _ok "进程活着、端口没在听：等满 3 次后 1，交给 rt_sshd_stop（pid 文件留着给它认）"
    else
        _no "没在听时判错了" "rc=$_rc log=$(tr '\n' '|' <"$T14/log")"
    fi
    # (d) pid 文件一直没出现 → 1（不假装就绪）
    : >"$T14/log"; rm -f "$SSHD_PID_FILE" "$SSHD_PID_STAMP"
    rt_sshd_wait 3; _rc=$?
    if [ "$_rc" -eq 1 ] && grep -q '没在' "$T14/log"; then
        _ok "pid 文件一直没出现：1（不假装就绪）"
    else
        _no "pid 文件没出现时判错了" "rc=$_rc log=$(tr '\n' '|' <"$T14/log")"
    fi
)
rm -rf "$T14" 2>/dev/null || true

echo
echo "== 11o) 工作区在 web 端目录选择器里的入口：家目录里一条指向挂载点的符号链接，起容器建、停容器撤 =="
# 2026-12-18 真机：选择器从 /root 列起，里面只有隐藏项（.dsh、.ssh），列表是空的，工作区又不在它下面。
# 链接跟着 rt_mounts_up / rt_mounts_down 走；这里把两个函数的原文抽出来单跑（与 service.sh 里是同一段文本）。
T16=$(mktemp -d /tmp/dsh-wslink.XXXXXX)
sed -n '/^rt_workspace_link_up()/,/^}/p;/^rt_workspace_link_down()/,/^}/p' "$SVC" >"$T16/wslink.sh"
(
    RT_WS_IN=/home/workspace; RT_WS_LINK=/root/workspace
    log() { printf 'log: %s\n' "$*"; }
    . "$T16/wslink.sh"
    mkdir -p "$T16/rf/root"

    # (a) 起：建出链接，指向挂载点；再起一次不变
    rt_workspace_link_up "$T16/rf"
    if [ -L "$T16/rf/root/workspace" ] && [ "$(readlink "$T16/rf/root/workspace")" = "/home/workspace" ]; then
        _ok "起容器：/root/workspace → /home/workspace"
    else
        _no "没建出链接" "$(ls -ld "$T16/rf/root/workspace" 2>&1)"
    fi
    rt_workspace_link_up "$T16/rf"
    if [ -L "$T16/rf/root/workspace" ] && [ "$(readlink "$T16/rf/root/workspace")" = "/home/workspace" ]; then
        _ok "再起一次：还是那条链接（幂等）"
    else
        _no "重复起容器把链接弄坏了" "$(ls -ld "$T16/rf/root/workspace" 2>&1)"
    fi

    # (b) 停：撤掉自己建的那条；没有链接时停容器不报错
    rt_workspace_link_down "$T16/rf"
    if [ ! -e "$T16/rf/root/workspace" ] && [ ! -L "$T16/rf/root/workspace" ]; then
        _ok "停容器：链接撤掉"
    else
        _no "停容器后链接还在" "$(ls -ld "$T16/rf/root/workspace" 2>&1)"
    fi
    if rt_workspace_link_down "$T16/rf"; then
        _ok "没有链接时停容器照样返回 0（幂等）"
    else
        _no "没有链接时停容器报错"
    fi

    # (c) 同名的是真目录：起、停都不动它
    mkdir -p "$T16/rf/root/workspace"
    rt_workspace_link_up "$T16/rf"
    if [ -d "$T16/rf/root/workspace" ] && [ ! -L "$T16/rf/root/workspace" ]; then
        _ok "同名的是真目录：起容器不动它"
    else
        _no "把真目录换掉了" "$(ls -ld "$T16/rf/root/workspace" 2>&1)"
    fi
    rt_workspace_link_down "$T16/rf"
    if [ -d "$T16/rf/root/workspace" ] && [ ! -L "$T16/rf/root/workspace" ]; then
        _ok "停容器也不删真目录"
    else
        _no "停容器删了真目录" "$(ls -ld "$T16/rf/root/workspace" 2>&1)"
    fi
    rmdir "$T16/rf/root/workspace"

    # (d) 同名的是指向别处的链接：起、停都不动它
    ln -s /somewhere/else "$T16/rf/root/workspace"
    rt_workspace_link_up "$T16/rf"
    if [ "$(readlink "$T16/rf/root/workspace" 2>/dev/null)" = "/somewhere/else" ]; then
        _ok "同名的是指向别处的链接：起容器不动它"
    else
        _no "覆盖了别人的链接" "$(readlink "$T16/rf/root/workspace" 2>&1)"
    fi
    rt_workspace_link_down "$T16/rf"
    if [ -L "$T16/rf/root/workspace" ]; then
        _ok "停容器也不删别人的链接"
    else
        _no "停容器删了别人的链接"
    fi
    rm -f "$T16/rf/root/workspace"

    # (e) rootfs 是空串：什么都不做
    if rt_workspace_link_up "" && rt_workspace_link_down ""; then
        _ok "rootfs 为空时不做事"
    else
        _no "rootfs 为空时报错"
    fi
) >"$T16/out" 2>&1
while IFS= read -r _l; do
    case $_l in
        "  ok   "*) PASS=$((PASS + 1)) ;;
        "  FAIL "*) FAIL=$((FAIL + 1)) ;;
    esac
    printf '%s\n' "$_l"
done <"$T16/out"
# 接线（静态检查）：起挂上时建、停卸掉时撤
_up=$(sed -n '/^rt_mounts_up()/,/^}/p' "$SVC")
_down=$(sed -n '/^rt_mounts_down()/,/^}/p' "$SVC")
if printf '%s' "$_up" | grep -q 'rt_workspace_link_up "\$_r"' \
   && printf '%s' "$_down" | grep -q 'rt_workspace_link_down "\$_r"'; then
    _ok "rt_mounts_up 建链接、rt_mounts_down 撤链接"
else
    _no "工作区入口链接没接上" "$(printf '%s' "$_up$_down" | grep -n 'workspace_link' | tr '\n' ' ')"
fi
rm -rf "$T16" 2>/dev/null || true

echo
echo "== 11p) 只读层：判定问内核（不按 /proc/mounts 的行序猜）；只读重挂只走 busybox 的按挂载 remount（2026-12-21）=="
# 真机 2026-12-21：探针在容器里做过 `unshare -m` + `mount --bind / /`，挂载传播把 15 条 rootfs 自绑漏回宿主，
# 壳的 10 个挂点各叠了 17 行。旧 rt_is_ro 取 tail -n1，把只读的生效层判成 rw；旧 rt_make_ro 还会先试两次
# toybox 的超级块级 remount —— /data 上哪次成功，整台设备就只读了。
T9=$(mktemp -d /tmp/dsh-ro.XXXXXX)
sed -n '/^rt_is_ro()/,/^}/p;/^rt_make_ro()/,/^}/p' "$SVC" >"$T9/ro.sh"
(
    . "$T9/ro.sh"
    mkdir -p "$T9/rw" "$T9/ro" "$T9/ro2"
    chmod 555 "$T9/ro" "$T9/ro2"
    _root=$(id -u)

    # (a) 判定 = 这个目录能不能写（只读挂载上 access(W_OK) 一律 EROFS；非 root 下 555 目录等价）
    if [ "$_root" -ne 0 ]; then
        if rt_is_ro "$T9/rw"; then _no "可写目录被判成只读" ""; else _ok "可写目录 → 不是只读"; fi
        if rt_is_ro "$T9/ro"; then _ok "不可写目录 → 只读"; else _no "不可写目录没判成只读" ""; fi
        # (b) 判定不看挂载表：假挂载表最后一行写着 rw 也不影响
        MOUNTS_FILE="$T9/mounts"
        printf 'src %s ext4 rw 0 0\n' "$T9/ro" >"$MOUNTS_FILE"
        if rt_is_ro "$T9/ro"; then _ok "挂载表最后一行写着 rw 也不影响判定（只问内核）"; else _no "判定还在读挂载表的最后一行" ""; fi
    else
        _ok "（root 下模式位挡不住 root，(a)(b) 跳过；真机验证见 CHANGELOG）"
    fi
    if rt_is_ro "$T9/nope"; then _no "不存在的路径被判成只读" ""; else _ok "不存在的路径 → 不是只读（交给调用方按 bind 失败处理）"; fi

    # (c) 只读重挂：只调 busybox 的按挂载 remount，调完再验；没有 busybox 就一次 mount 都不调
    _calls="$T9/calls"; : >"$_calls"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$CALLS"\nchmod 555 "$4" 2>/dev/null || true\n' >"$T9/bb-ok"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"$CALLS"\nexit 1\n' >"$T9/bb-fail"
    chmod 755 "$T9/bb-ok" "$T9/bb-fail"
    CALLS="$_calls"; export CALLS
    if [ "$_root" -ne 0 ]; then
        rt_busybox() { printf '%s\n' "$T9/bb-ok"; }
        if rt_make_ro "$T9/ro2"; then _ok "busybox 重挂成只读后，rt_make_ro 验过并返回成功"; else _no "busybox 重挂成功却返回失败" ""; fi
        if [ "$(cat "$_calls")" = "mount -o remount,ro,bind $T9/ro2" ]; then _ok "只调了一次 busybox mount -o remount,ro,bind"; else _no "调用的不是 busybox 的按挂载 remount" "$(cat "$_calls")"; fi
        chmod 755 "$T9/ro2"
    fi
    : >"$_calls"
    rt_busybox() { printf '%s\n' "$T9/bb-fail"; }
    if rt_make_ro "$T9/ro2"; then _no "busybox 失败却返回成功" ""; else _ok "busybox 重挂失败（目录仍可写）→ rt_make_ro 返回失败"; fi
    if [ "$(cat "$_calls")" = "mount -o remount,ro,bind $T9/ro2" ]; then _ok "失败路径也只调了 busybox 那一次"; else _no "失败路径多调了别的" "$(cat "$_calls")"; fi
    : >"$_calls"
    rt_busybox() { return 1; }
    if rt_make_ro "$T9/ro2"; then _no "没有 busybox 却返回成功" ""; else _ok "没有 busybox → 直接失败，不试别的"; fi
    if [ ! -s "$_calls" ]; then _ok "没有 busybox 时一次 mount 都没调"; else _no "没有 busybox 时还调了 mount" "$(cat "$_calls")"; fi

    # (d) 静态：函数体里不许有直接调 mount 的 remount；判定不许读挂载表
    _body=$(sed -n '/^rt_make_ro()/,/^}/p' "$SVC")
    if printf '%s\n' "$_body" | grep -v '^ *#' | grep -q '^ *mount '; then
        _no "rt_make_ro 里还有直接调 mount 的超级块级 remount" "$(printf '%s\n' "$_body" | grep '^ *mount ')"
    else
        _ok "rt_make_ro 里没有直接调 mount（只经 busybox 的按挂载 remount）"
    fi
    if printf '%s\n' "$_body" | grep -q '"\$_bb" mount -o remount,ro,bind'; then _ok "rt_make_ro 走的是 busybox 的 remount,ro,bind"; else _no "rt_make_ro 没走 busybox 的 remount,ro,bind" ""; fi
    _isro=$(sed -n '/^rt_is_ro()/,/^}/p' "$SVC")
    if printf '%s\n' "$_isro" | grep -v '^ *#' | grep -q 'MOUNTS_FILE\|tail -n1'; then _no "rt_is_ro 还在按挂载表的行序判" ""; else _ok "rt_is_ro 不读挂载表（只问内核）"; fi
) >"$T9/out" 2>&1
while IFS= read -r _l; do
    case $_l in
        "  ok   "*) PASS=$((PASS + 1)) ;;
        "  FAIL "*) FAIL=$((FAIL + 1)) ;;
    esac
    printf '%s\n' "$_l"
done <"$T9/out"
rm -rf "$T9" 2>/dev/null || true

echo
echo "== 12) 开机钩子不传 DSH_RUNTIME：必须走 real，不能悄悄退化成 fake =="
# 按 customize.sh 的结果把壳落到 DSH_ROOT，再原样跑模块的开机钩子
T2=$(mktemp -d /tmp/dsh-boot.XXXXXX)
PKG2=$(mktemp -d /tmp/dsh-pkg2.XXXXXX)
make_layer node 24.19.0 "$PKG2"
make_layer dsh 0.2.0-rc.2 "$PKG2"
mkdir -p "$T2/lib"
cp "$SVC" "$T2/service.sh"
cp "$ROOT/lib/semver-gate.sh" "$ROOT/lib/errors.sh" "$T2/lib/"
printf '{"schema":1,"baked":"0.2.0-rc.2","baked_seq":1,"floor":"0.2.0-rc.2"}\n' >"$T2/manifest.json"
for f in node-24.19.0.tar.gz node.json dsh-0.2.0-rc.2.tar.gz dsh.json; do
    DSH_ROOT="$T2" sh "$SVC" install "$PKG2/$f" >/dev/null 2>&1
done
DSH_ROOT="$T2" sh "$SVC" bootstrap --offline >/dev/null 2>&1
_out=$( ( unset DSH_RUNTIME; DSH_ROOT="$T2" DSH_CONTAINER_ROOTFS=/nonexistent-rootfs sh "$ROOT/baseline/module/service.sh" ) 2>&1 ); _rc=$?
if [ "$_rc" -eq 60 ] && printf '%s' "$_out" | grep -q 'rootfs 不存在'; then
    _ok "开机钩子默认走 real（rootfs 缺失 -> 60）"
else
    _no "开机钩子默认 real" "rc=$_rc: $_out"
fi
if pgrep -f "sleep 600" >/dev/null 2>&1; then
    _no "开机路径不该起 fake 的 sleep 600" "有残留"
else
    _ok "开机路径没有起 fake 进程"
fi
rm -rf "$T2" "$PKG2" 2>/dev/null || true

echo
printf '结果: %d 通过 / %d 失败\n' "$PASS" "$FAIL"
rm -rf "$T" "$PKG" 2>/dev/null || true
[ "$FAIL" -eq 0 ]
