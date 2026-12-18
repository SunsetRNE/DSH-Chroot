#!/system/bin/sh
# tools/verify-runtime.sh —— **真机**验证 runtime_start 的 real 分支（P2 / ADR-029）
#
# 它做的事就是 service.sh start 在开机时会做的事，只是把 DSH_ROOT 指到临时目录，
# 免得污染真正的 /data/local/dsh：
#   真实的 node / dsh 层只 bind 进来**读**，脚本一个字节都不往里写（.layer 也要现成的）；
#   收尾会核对两份 .layer 的指纹，被改写就判失败。
#   建两层 bind → 起容器（dsh web --port 0）→ 从 stdout 启动行拿端口 → 带 token 访问 → stop → 查清理
#
# 注意：挂载点在 rootfs 里是和真正的容器共用的（<rootfs>/opt/dsh/node、/root/.dsh、/home/workspace …），
# 跑之前先 `dsh-ctl stop` 把真正的容器停掉，跑完再起回来。脚本会在 rootfs 里留下 /etc/dsh-chroot/（两个
# --patch overlay）和 /home/workspace 挂载点（生产环境由模块保留），收尾时把**自己建的**撤掉。
#
# 用法:
#   sh tools/verify-runtime.sh <容器rootfs> <node层目录> <dsh层目录> [ssh层目录] [bridge层目录]
# 例:
#   sh tools/verify-runtime.sh /data/local/chroot-distro/ubuntu \
#       /data/local/dsh/base/node /data/local/dsh/base/dsh-0.3.0-rc.2
#   给了第 4 个参数就带上可选的 ssh 层（ADR-033）：多验 sshd（只听 127.0.0.1:22、仅密钥）、主机密钥、
#   /root/.ssh 挂载、sftp 符号链接；不给就完全不碰 ssh（不装层时 sshd 本来就不起）。
#   第 5 个参数是可选的 bridge 层（ADR-034）：多验 /opt/dsh/bridge（ro）、/usr/local/bin/dsh-bridge 符号链接、
#   容器里的连接信息 /run/dsh-chroot/dsh.json（0600，port / token 与 run/dsh.json 一致）、停容器时都撤掉。
#
# 退出码: 0=全通过  1=有断言失败  2=参数/环境不对
#
# 为什么必须是真机：它要 chroot + mknod + mount，容器里跑不了（也没有意义）。

set -u

if [ "$(id -u 2>/dev/null)" != "0" ]; then
    echo "需要 root（chroot/mount/mknod）" >&2
    exit 2
fi
if [ "$#" -lt 3 ]; then
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
fi

ROOTFS=$1
NODE_DIR=$2
DSH_DIR=$3
SSH_DIR=${4:-}                       # 可选：ssh 层目录（不给 = 不验 ssh）
BRIDGE_DIR=${5:-}                    # 可选：bridge 层目录（不给 = 不验桥接）
HERE=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
REPO=$(dirname "$HERE")
SVC="$REPO/service.sh"
[ -f "$SVC" ] || { echo "找不到 service.sh（$SVC）" >&2; exit 2; }

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
no() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }

layer_version() { # $1=层目录 -> .layer 里的 version（只读；以前是脚本代写，会改到真实层）
    sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$1/.layer" 2>/dev/null | head -n1
}
fingerprint() { # $1=文件 -> 内容指纹（sha256，没有就用 cksum）
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" 2>/dev/null | cut -d' ' -f1
    else
        cksum "$1" 2>/dev/null | cut -d' ' -f1
    fi
}

# 两层的 .layer 都得现成：start 只读它，脚本不代写——
# 代写会落到 bind 进来的真实层上：node 那份写死 24.21.0（与真层不符），
# 两份都会把 sha256 字段抹掉，#8 的哈希对账从此失准。
NODE_VER=$(layer_version "$NODE_DIR")
VER=$(layer_version "$DSH_DIR")
[ -n "$NODE_VER" ] || { echo "$NODE_DIR/.layer 里读不到 version——先 bootstrap；本脚本不代写 .layer（那会改到真实层）" >&2; exit 2; }
[ -n "$VER" ] || { echo "$DSH_DIR/.layer 里读不到 version——先 bootstrap；本脚本不代写 .layer（那会改到真实层）" >&2; exit 2; }
NODE_FP=$(fingerprint "$NODE_DIR/.layer")
DSH_FP=$(fingerprint "$DSH_DIR/.layer")
SSH_VER=""
SSH_FP=""
if [ -n "$SSH_DIR" ]; then
    SSH_VER=$(layer_version "$SSH_DIR")
    [ -n "$SSH_VER" ] || { echo "$SSH_DIR/.layer 里读不到 version——先装 ssh 层；本脚本不代写 .layer" >&2; exit 2; }
    for _f in bin/dropbear bin/dropbearkey bin/sftp-server lib/libtomcrypt.so.1 lib/libtommath.so.1; do
        [ -e "$SSH_DIR/$_f" ] || { echo "ssh 层缺 $SSH_DIR/$_f" >&2; exit 2; }
    done
    SSH_FP=$(fingerprint "$SSH_DIR/.layer")
fi
BRIDGE_VER=""
BRIDGE_FP=""
if [ -n "$BRIDGE_DIR" ]; then
    BRIDGE_VER=$(layer_version "$BRIDGE_DIR")
    [ -n "$BRIDGE_VER" ] || { echo "$BRIDGE_DIR/.layer 里读不到 version——先装 bridge 层；本脚本不代写 .layer" >&2; exit 2; }
    for _f in dsh-bridge lib/index.mjs lib/dsh-client.mjs lib/ws.mjs \
        node_modules/@deepseek-ai/dsh-client-store/package.json node_modules/zustand/package.json node_modules/immer/package.json; do
        [ -e "$BRIDGE_DIR/$_f" ] || { echo "bridge 层缺 $BRIDGE_DIR/$_f" >&2; exit 2; }
    done
    BRIDGE_FP=$(fingerprint "$BRIDGE_DIR/.layer")
fi

T=/data/local/tmp/dsh-rt-probe.$$
mkdir -p "$T/base/node" "$T/base/dsh-$VER" "$T/base/ssh" "$T/base/bridge" "$T/data" "$T/inbox" "$T/run" "$T/log" 2>/dev/null || {
    echo "建临时 DSH_ROOT 失败：$T" >&2; exit 2
}
# rootfs 里这两样若本来就有（模块已经起过容器），收尾时不撤
HAD_WS_DIR=0; [ -d "$ROOTFS/home/workspace" ] && HAD_WS_DIR=1
HAD_WS_PATCH=0; [ -e "$ROOTFS/etc/dsh-chroot" ] && HAD_WS_PATCH=1
# ssh 层的两个挂载点同理（真正的容器若已装 ssh 层并起过，它们本来就在）
HAD_SSH_MP=0; [ -d "$ROOTFS/opt/dsh/ssh" ] && HAD_SSH_MP=1
HAD_SSH_STATE=0; [ -d "$ROOTFS/root/.ssh" ] && HAD_SSH_STATE=1
HAD_BRIDGE_MP=0; [ -d "$ROOTFS/opt/dsh/bridge" ] && HAD_BRIDGE_MP=1
HAD_DSN_DIR=0; [ -d "$ROOTFS/run/dsh-chroot" ] && HAD_DSN_DIR=1
set --
mount --bind "$NODE_DIR" "$T/base/node" 2>/dev/null || { echo "bind node 层失败" >&2; exit 2; }
mount --bind "$DSH_DIR" "$T/base/dsh-$VER" 2>/dev/null || { echo "bind dsh 层失败" >&2; exit 2; }
[ -z "$SSH_DIR" ] || mount --bind "$SSH_DIR" "$T/base/ssh" 2>/dev/null || { echo "bind ssh 层失败" >&2; exit 2; }
[ -z "$BRIDGE_DIR" ] || mount --bind "$BRIDGE_DIR" "$T/base/bridge" 2>/dev/null || { echo "bind bridge 层失败" >&2; exit 2; }

cleanup() {
    DSH_ROOT=$T DSH_RUNTIME=real sh "$SVC" stop >/dev/null 2>&1
    umount -l "$T/base/dsh-$VER" 2>/dev/null
    umount -l "$T/base/node" 2>/dev/null
    [ -z "$SSH_DIR" ] || umount -l "$T/base/ssh" 2>/dev/null
    [ -z "$BRIDGE_DIR" ] || umount -l "$T/base/bridge" 2>/dev/null
    [ "$HAD_DSN_DIR" = 1 ] || rmdir "$ROOTFS/run/dsh-chroot" 2>/dev/null
    [ "$HAD_BRIDGE_MP" = 1 ] || rmdir "$ROOTFS/opt/dsh/bridge" 2>/dev/null
    [ "$HAD_SSH_STATE" = 1 ] || rmdir "$ROOTFS/root/.ssh" 2>/dev/null
    [ "$HAD_SSH_MP" = 1 ] || rmdir "$ROOTFS/opt/dsh/ssh" 2>/dev/null
    [ "$HAD_WS_PATCH" = 1 ] || {
        rm -f "$ROOTFS/etc/dsh-chroot/workspace.patch.yml" "$ROOTFS/etc/dsh-chroot/session-log.patch.yml" 2>/dev/null
        rmdir "$ROOTFS/etc/dsh-chroot" 2>/dev/null
    }
    [ "$HAD_WS_DIR" = 1 ] || rmdir "$ROOTFS/home/workspace" 2>/dev/null
    rm -rf "$T" 2>/dev/null
}
trap 'cleanup' EXIT INT TERM

printf '{"schema":1,"baked":"%s","baked_seq":2,"floor":"%s","paths":{"container_rootfs":"%s"}}\n' \
    "$VER" "$VER" "$ROOTFS" >"$T/manifest.json"
printf '%s\n' "$VER" >"$T/active"

echo "== 环境 =="
printf '  rootfs=%s\n  node=%s (%s)\n  dsh=%s (%s)\n' "$ROOTFS" "$NODE_DIR" "$NODE_VER" "$DSH_DIR" "$VER"
[ -z "$SSH_DIR" ] || printf '  ssh=%s (%s)\n' "$SSH_DIR" "$SSH_VER"
[ -z "$BRIDGE_DIR" ] || printf '  bridge=%s (%s)\n' "$BRIDGE_DIR" "$BRIDGE_VER"

echo
echo "== 1) start（real 分支） =="
_out=$(DSH_ROOT=$T DSH_RUNTIME=real sh "$SVC" start 2>&1); _rc=$?
if [ "$_rc" -eq 0 ]; then ok "start -> 0"; else no "start 应为 0" "rc=$_rc: $_out"; fi
printf '%s' "$_out" | grep -q 'runtime: dsh 就绪' && ok "日志报出就绪" || no "日志没报就绪" "$_out"

echo
echo "== 2) run/dsh.json（端口与 token 的唯一真源） =="
J="$T/run/dsh.json"
PORT=$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$J" 2>/dev/null | head -n1)
TOKEN=$(sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$J" 2>/dev/null | head -n1)
PID=$(sed -n 's/.*"pid"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$J" 2>/dev/null | head -n1)
if [ -n "$PORT" ] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ]; then ok "端口来自启动行：$PORT"
else no "端口不对" "port=${PORT:-空}"; fi
[ -n "$TOKEN" ] && ok "token 已写入（长度 ${#TOKEN}）" || no "token 为空"
[ "$(stat -c %a "$J" 2>/dev/null)" = "600" ] && ok "dsh.json 权限 0600" || no "dsh.json 权限不是 0600" "$(stat -c %a "$J" 2>/dev/null)"
kill -0 "${PID:-0}" 2>/dev/null && ok "进程在跑（pid $PID）" || no "进程不在" "pid=${PID:-空}"

echo
echo "== 3) 版本层必须真只读（ADR-009） =="
for m in "$ROOTFS/opt/dsh/node" "$ROOTFS/opt/dsh/current"; do
    # 最后一行才是生效的那层（remount,ro,bind 常叠在旧 rw 之上），与 service.sh 的 rt_is_ro 一致
    _flags=$(grep " $m " /proc/mounts 2>/dev/null | tail -n1 | cut -d' ' -f4)
    case ",$_flags," in
        *,ro,*) ok "ro: $m" ;;
        *) no "不是 ro: $m" "flags=$_flags" ;;
    esac
done

echo
echo "== 4) 带 token 能打开 UI，不带被拒 =="
_ck="$T/ck.txt"
if command -v curl >/dev/null 2>&1; then
    _code=$(curl -sL --connect-timeout 5 --max-time 20 -c "$_ck" -b "$_ck" -o "$T/idx.html" -w '%{http_code}' \
        "http://127.0.0.1:$PORT/?token=$TOKEN" 2>/dev/null)
    _size=$(wc -c <"$T/idx.html" 2>/dev/null || echo 0)
    if [ "$_code" = "200" ] && [ "$_size" -gt 1000 ]; then ok "带 token -> 200（${_size} B）"
    else no "带 token 访问失败" "http=$_code size=$_size"; fi
    _code2=$(curl -s --connect-timeout 5 --max-time 20 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/" 2>/dev/null)
    if [ "$_code2" = "401" ] || [ "$_code2" = "403" ]; then ok "不带 token -> $_code2"
    else no "不带 token 竟能访问" "http=$_code2"; fi
else
    no "没有 curl，无法验证 HTTP" "（设备通常自带 curl）"
fi

echo
echo "== 5) token 不能落进日志（ADR-022） =="
if grep -q -- "$TOKEN" "$T/log/service.log" "$T/log/dsh.log" 2>/dev/null; then
    no "日志里出现了 token"
else
    ok "日志里没有 token"
fi

echo
echo "== 6) 工作区（ADR-031）：宿主目录、bind、dsh 的 cwd、默认工作区 overlay =="
[ "$(stat -c %a "$T/workspace" 2>/dev/null)" = "700" ] && ok "宿主 workspace 是 0700" \
    || no "宿主 workspace 权限不对" "$(stat -c %a "$T/workspace" 2>/dev/null)"
# bind 挂载在 /proc/mounts 里的「源」是底层块设备，不是被 bind 的那个目录 —— 认同一份目录要看 inode
_m=$(grep " $ROOTFS/home/workspace " /proc/mounts 2>/dev/null | tail -n1 | cut -d' ' -f4)
_i_host=$(stat -c %i "$T/workspace" 2>/dev/null)
_i_in=$(stat -c %i "$ROOTFS/home/workspace" 2>/dev/null)
case ",$_m," in *,rw,*) _rw=1 ;; *) _rw=0 ;; esac
if [ "$_rw" = 1 ] && [ -n "$_i_host" ] && [ "$_i_host" = "$_i_in" ]; then
    ok "bind：$T/workspace → /home/workspace（rw，同一个 inode $_i_host）"
else
    no "工作区没挂上" "flags=${_m:-无}；inode 宿主=${_i_host:-?} 容器=${_i_in:-?}"
fi
# 容器里的 sh 要自己带 PATH：chroot 不换环境，宿主 shell 的 PATH 在 rootfs 里一个命令都找不到
in_root() { chroot "$ROOTFS" /usr/bin/env PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin /bin/sh -c "$1"; }
printf 'host-side\n' >"$T/workspace/.verify-host" 2>/dev/null
if in_root 'cat /home/workspace/.verify-host' 2>/dev/null | grep -q '^host-side$'; then
    ok "宿主写的文件，容器里读得到"
else
    no "容器里读不到宿主写的文件"
fi
if in_root 'printf "in-container\n" >/home/workspace/.verify-in' 2>/dev/null \
   && grep -q '^in-container$' "$T/workspace/.verify-in" 2>/dev/null; then
    ok "容器写的文件，宿主读得到"
else
    no "宿主读不到容器写的文件"
fi
_cwd=$(in_root "readlink /proc/${PID:-0}/cwd" 2>/dev/null)
if [ "$_cwd" = "/home/workspace" ]; then ok "dsh 的 cwd 是 /home/workspace"; else no "dsh 的 cwd 不对" "cwd=${_cwd:-读不到}"; fi
_um=$(in_root "grep '^Umask:' /proc/${PID:-0}/status" 2>/dev/null | awk '{print $2}')
if [ "$_um" = "0022" ]; then ok "dsh 进程的 umask 是 0022"; else no "dsh 进程的 umask 不对" "Umask=${_um:-读不到}"; fi
# 家目录里的入口链接（ADR-031 补记）：web 端目录选择器从 /root 列起，靠它看到工作区
if [ "$(readlink "$ROOTFS/root/workspace" 2>/dev/null)" = "/home/workspace" ]; then
    ok "家目录入口：/root/workspace → /home/workspace"
else
    no "家目录入口链接没建出来" "$(ls -ld "$ROOTFS/root/workspace" 2>&1)"
fi
if grep -q 'documentsDirectory: /home/workspace/Documents' "$ROOTFS/etc/dsh-chroot/workspace.patch.yml" 2>/dev/null; then
    ok "overlay 写着 documentsDirectory: /home/workspace/Documents"
else
    no "overlay 内容不对" "$(cat "$ROOTFS/etc/dsh-chroot/workspace.patch.yml" 2>/dev/null | tr '\n' '|')"
fi
if grep -q 'enabled: false' "$ROOTFS/etc/dsh-chroot/session-log.patch.yml" 2>/dev/null \
   && grep -q 'id: session-log-deepseek' "$ROOTFS/etc/dsh-chroot/session-log.patch.yml" 2>/dev/null; then
    ok "会话日志 overlay 写着 session-log-deepseek → enabled: false（ADR-032）"
else
    no "会话日志 overlay 内容不对" "$(cat "$ROOTFS/etc/dsh-chroot/session-log.patch.yml" 2>/dev/null | tr '\n' '|')"
fi
# dsh 自己认不认这两个 overlay：--dump-config 的合成结果里 workspace-controller 带上了 documentsDirectory、
# session-log-deepseek 带上了 enabled: false，且没有落在我们这两层（dsh: [/etc/dsh-chroot/….patch.yml] …）的告警
# —— patch 那一行没匹配上 bundle 就会这样告警。
_dump=$(chroot "$ROOTFS" /usr/bin/env -i \
    PATH=/opt/dsh/node/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    LD_LIBRARY_PATH=/opt/dsh/node/lib HOME=/root DSH_HOME=/root/.dsh \
    /bin/sh -c 'cd /home/workspace && exec /opt/dsh/current/bin/dsh --profile web --patch /etc/dsh-chroot/workspace.patch.yml --patch /etc/dsh-chroot/session-log.patch.yml --dump-config' 2>&1)
case "$_dump" in
    *'documentsDirectory: /home/workspace/Documents'*) _has=1 ;;
    *) _has=0 ;;
esac
# session-log-deepseek 这一行自己的块里要有 enabled: false（到下一个条目为止，别的行的不算）
_sl=$(printf '%s\n' "$_dump" | awk '
    /id: session-log-deepseek/ { p = 1; next }
    p && /^[[:space:]]*- id:/ { p = 0 }
    p { print }')
case "$_sl" in
    *'enabled: false'*) _sl_off=1 ;;
    *) _sl_off=0 ;;
esac
if [ "$_has" = 1 ] && [ "$_sl_off" = 1 ] \
   && ! printf '%s\n' "$_dump" | grep -q '\[/etc/dsh-chroot/workspace.patch.yml\]' \
   && ! printf '%s\n' "$_dump" | grep -q '\[/etc/dsh-chroot/session-log.patch.yml\]'; then
    ok "dsh --dump-config：两个 overlay 都生效（documentsDirectory、enabled: false），这两层都没有告警"
else
    no "dsh 没认这两个 overlay" "has=$_has sl_off=$_sl_off；相关行: $(printf '%s\n' "$_dump" | grep -n 'workspace-controller\|session-log-deepseek\|dsh-chroot\|documentsDirectory' | head -10 | tr '\n' '|')"
fi

if [ -n "$SSH_DIR" ]; then
    echo
    echo "== 6b) ssh 层（ADR-033）：sshd、监听、主机密钥、/root/.ssh、sftp =="
    SPID=$(cat "$T/run/sshd.pid" 2>/dev/null)
    # 注意：不能写 kill -0 "${SPID:-0}" —— pid 0 是「自己的进程组」，没有 pid 文件时也会「成功」
    if [ -n "$SPID" ] && kill -0 "$SPID" 2>/dev/null; then ok "sshd 在跑（pid $SPID）"
    else no "sshd 没起来" "pid=${SPID:-空}；sshd.log: $(tail -n 3 "$T/log/sshd.log" 2>/dev/null | tr '\n' '|')"; fi
    # 只听 127.0.0.1:22：/proc/net/tcp 里有 0100007F:0016 的 LISTEN（0A），且没有 0.0.0.0:22 / [::]:22
    _lp=$(awk '$2 == "0100007F:0016" && $4 == "0A" { n++ } END { print n + 0 }' /proc/net/tcp 2>/dev/null)
    _wp=$(awk '$2 == "00000000:0016" && $4 == "0A" { n++ } END { print n + 0 }' /proc/net/tcp 2>/dev/null)
    _w6=$(awk '$2 ~ /:0016$/ && $4 == "0A" { n++ } END { print n + 0 }' /proc/net/tcp6 2>/dev/null)
    if [ "$_lp" = "1" ] && [ "$_wp" = "0" ] && [ "$_w6" = "0" ]; then
        ok "只听 127.0.0.1:22（没有 0.0.0.0:22，也没有 [::]:22）"
    else
        no "监听地址不对" "127.0.0.1=$_lp 0.0.0.0=$_wp IPv6=$_w6"
    fi
    _cmd=$(tr '\0' ' ' <"/proc/${SPID:-0}/cmdline" 2>/dev/null)
    case " $_cmd " in
        *' -s '*) _nos=1 ;; *) _nos=0 ;;
    esac
    case " $_cmd " in
        *' -p 127.0.0.1:22 '*) _addr=1 ;; *) _addr=0 ;;
    esac
    case " $_cmd " in
        *' -j -k '*) _nofwd=1 ;; *) _nofwd=0 ;;
    esac
    if [ "$_nos" = 1 ] && [ "$_addr" = 1 ] && [ "$_nofwd" = 1 ]; then
        ok "命令行带 -s（禁密码）、-j -k（禁端口转发）与 -p 127.0.0.1:22"
    else
        no "sshd 命令行不对" "cmd=$_cmd"
    fi
    for _k in ed25519 rsa; do
        _kf="$T/ssh/hostkeys/dropbear_${_k}_host_key"
        if [ -s "$_kf" ] && [ "$(stat -c %a "$_kf" 2>/dev/null)" = "600" ]; then ok "主机密钥 $_k 存在，0600"
        else no "主机密钥 $_k 不对" "mode=$(stat -c %a "$_kf" 2>/dev/null || echo 无)"; fi
    done
    [ "$(stat -c %a "$T/ssh" 2>/dev/null)" = "700" ] && ok "模块域 ssh 状态目录 0700"         || no "模块域 ssh 状态目录权限不对" "$(stat -c %a "$T/ssh" 2>/dev/null)"
    [ "$(stat -c %a "$T/ssh/hostkeys" 2>/dev/null)" = "700" ] && ok "hostkeys/ 0700"         || no "hostkeys/ 权限不对" "$(stat -c %a "$T/ssh/hostkeys" 2>/dev/null)"
    # /opt/dsh/ssh：ro + 同一份目录（inode）；/root/.ssh：rw + 同一个 inode
    _m=$(grep " $ROOTFS/opt/dsh/ssh " /proc/mounts 2>/dev/null | tail -n1 | cut -d' ' -f4)
    if [ "$(stat -c %i "$T/base/ssh" 2>/dev/null)" = "$(stat -c %i "$ROOTFS/opt/dsh/ssh" 2>/dev/null)" ]; then
        case ",$_m," in *,ro,*) ok "层挂载：/opt/dsh/ssh（ro）" ;; *) no "/opt/dsh/ssh 不是 ro" "flags=$_m" ;; esac
    else
        no "/opt/dsh/ssh 不是 ssh 层那份目录"
    fi
    _m=$(grep " $ROOTFS/root/.ssh " /proc/mounts 2>/dev/null | tail -n1 | cut -d' ' -f4)
    if [ "$(stat -c %i "$T/ssh" 2>/dev/null)" = "$(stat -c %i "$ROOTFS/root/.ssh" 2>/dev/null)" ]; then
        case ",$_m," in *,rw,*) ok "状态挂载：$T/ssh → /root/.ssh（rw）" ;; *) no "/root/.ssh 不是 rw" "flags=$_m" ;; esac
    else
        no "/root/.ssh 不是模块域的 ssh 状态目录"
    fi
    [ "$(readlink "$ROOTFS/usr/lib/sftp-server" 2>/dev/null)" = "/opt/dsh/ssh/bin/sftp-server" ]         && ok "sftp：/usr/lib/sftp-server → /opt/dsh/ssh/bin/sftp-server" || no "sftp 符号链接不对"
    _dv=$(in_root 'LD_LIBRARY_PATH=/opt/dsh/ssh/lib /opt/dsh/ssh/bin/dropbear -V 2>&1 | head -n1' 2>/dev/null)
    case "$_dv" in *[Dd]ropbear*) ok "容器里 dropbear 能加载：$_dv" ;; *) no "容器里 dropbear 加载不了" "$_dv" ;; esac
    [ "$(stat -c %a "$T/log/sshd.log" 2>/dev/null)" = "600" ] && ok "sshd.log 0600"         || no "sshd.log 权限不对" "$(stat -c %a "$T/log/sshd.log" 2>/dev/null || echo 无)"
fi

if [ -n "$BRIDGE_DIR" ]; then
    echo
    echo "== 6c) bridge 层（ADR-034）：层 ro 挂、PATH 里的入口、容器里的连接信息 =="
    _m=$(grep " $ROOTFS/opt/dsh/bridge " /proc/mounts 2>/dev/null | tail -n1 | cut -d' ' -f4)
    if [ "$(stat -c %i "$T/base/bridge" 2>/dev/null)" = "$(stat -c %i "$ROOTFS/opt/dsh/bridge" 2>/dev/null)" ]; then
        case ",$_m," in *,ro,*) ok "层挂载：/opt/dsh/bridge（ro）" ;; *) no "/opt/dsh/bridge 不是 ro" "flags=$_m" ;; esac
    else
        no "/opt/dsh/bridge 不是 bridge 层那份目录"
    fi
    [ "$(readlink "$ROOTFS/usr/local/bin/dsh-bridge" 2>/dev/null)" = "/opt/dsh/bridge/dsh-bridge" ] \
        && ok "PATH 里的入口：/usr/local/bin/dsh-bridge → /opt/dsh/bridge/dsh-bridge" || no "dsh-bridge 符号链接不对"
    _dsn="$ROOTFS/run/dsh-chroot/dsh.json"
    if [ -f "$_dsn" ]; then
        [ "$(stat -c %a "$_dsn" 2>/dev/null)" = "600" ] && ok "连接信息 0600" \
            || no "连接信息权限不对" "$(stat -c %a "$_dsn" 2>/dev/null)"
        [ "$(stat -c %a "$ROOTFS/run/dsh-chroot" 2>/dev/null)" = "700" ] && ok "连接信息目录 0700" \
            || no "连接信息目录权限不对" "$(stat -c %a "$ROOTFS/run/dsh-chroot" 2>/dev/null)"
        _dp=$(sed -n 's/.*"port":\([0-9][0-9]*\).*/\1/p' "$_dsn" 2>/dev/null | head -n1)
        _dt=$(sed -n 's/.*"token":"\([^"]*\)".*/\1/p' "$_dsn" 2>/dev/null | head -n1)
        if [ "$_dp" = "$PORT" ] && [ -n "$_dt" ] && [ "$_dt" = "$TOKEN" ]; then
            ok "连接信息里的 port / token 与 run/dsh.json 一致（不打印）"
        else
            no "连接信息与 run/dsh.json 对不上" "port=${_dp:-空}（run/dsh.json 是 $PORT）· token 长度 ${#_dt}"
        fi
    else
        no "容器里没有 /run/dsh-chroot/dsh.json"
    fi
    _ck=$(chroot "$ROOTFS" /usr/bin/env -i PATH=/opt/dsh/node/bin:/usr/bin:/bin LD_LIBRARY_PATH=/opt/dsh/node/lib \
        /opt/dsh/node/bin/node --check /opt/dsh/bridge/lib/index.mjs 2>&1)
    if [ -z "$_ck" ]; then ok "容器里的 node 读得了桥接入口（node --check 无输出）"; else no "桥接入口在容器里过不了 node --check" "$_ck"; fi
fi

echo
echo "== 7) stop：进程、挂载、dsh.json 全清 =="
_out=$(DSH_ROOT=$T DSH_RUNTIME=real sh "$SVC" stop 2>&1); _rc=$?
if [ "$_rc" -eq 0 ]; then ok "stop -> 0"; else no "stop 应为 0" "rc=$_rc: $_out"; fi
kill -0 "${PID:-0}" 2>/dev/null && no "进程没死" || ok "进程已退出"
_n=$(mount 2>/dev/null | grep -c " $ROOTFS/")
if [ "$_n" -eq 0 ]; then ok "容器挂载已清空"; else no "仍有 $_n 个挂载"; fi
[ -f "$J" ] && no "dsh.json 没删" || ok "dsh.json 已删"
if [ -L "$ROOTFS/root/workspace" ] && [ "$(readlink "$ROOTFS/root/workspace" 2>/dev/null)" = "/home/workspace" ]; then
    no "家目录入口链接没撤"
else
    ok "家目录入口链接已撤（或本来就不是壳建的）"
fi
if [ -n "$BRIDGE_DIR" ]; then
    if [ -e "$ROOTFS/usr/local/bin/dsh-bridge" ]; then no "dsh-bridge 符号链接没撤"; else ok "dsh-bridge 符号链接已撤"; fi
    if [ -e "$ROOTFS/run/dsh-chroot/dsh.json" ]; then no "连接信息没撤"; else ok "连接信息已撤"; fi
fi
if [ -n "$SSH_DIR" ]; then
    if [ -n "$SPID" ] && kill -0 "$SPID" 2>/dev/null; then no "sshd 没死"; else ok "sshd 已退出"; fi
    if [ -e "$T/run/sshd.pid" ]; then no "sshd.pid 没删"; else ok "sshd.pid 已删"; fi
    if [ -e "$ROOTFS/usr/lib/sftp-server" ]; then no "sftp 符号链接没撤"; else ok "sftp 符号链接已撤"; fi
    # 端口 22 上不该再有监听者（孤儿 sshd 会一直占着）
    if awk '$2 ~ /:0016$/ && $4 == "0A" { n++ } END { exit !(n + 0) }' /proc/net/tcp /proc/net/tcp6 2>/dev/null; then
        no "stop 之后 22 端口上还有人在听（孤儿 sshd？）"
    else
        ok "stop 之后 22 端口没人听"
    fi
fi

echo
echo "== 8) 真实层没被改写（本脚本只读） =="
[ "$(fingerprint "$NODE_DIR/.layer")" = "$NODE_FP" ] && ok "node 层 .layer 未变" || no "node 层 .layer 被改写了"
[ "$(fingerprint "$DSH_DIR/.layer")" = "$DSH_FP" ] && ok "dsh 层 .layer 未变" || no "dsh 层 .layer 被改写了"
[ -z "$SSH_DIR" ] || { [ "$(fingerprint "$SSH_DIR/.layer")" = "$SSH_FP" ] && ok "ssh 层 .layer 未变" || no "ssh 层 .layer 被改写了"; }
[ -z "$BRIDGE_DIR" ] || { [ "$(fingerprint "$BRIDGE_DIR/.layer")" = "$BRIDGE_FP" ] && ok "bridge 层 .layer 未变" || no "bridge 层 .layer 被改写了"; }

echo
printf '结果: %d 通过 / %d 失败\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] && echo "RESULT=OK" || echo "RESULT=FAIL"
[ "$FAIL" -eq 0 ]
