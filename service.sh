#!/system/bin/sh
# service.sh —— 壳的**唯一执行者**（ADR-013 决定 A）
#
# 动词: boot | start | stop | restart | status | bootstrap [--offline] | install <file> | logs [--tail N] | diag | help
#         | ssh authorize <公钥文件> | open
#         | status --json · diag --json（给模块 WebUI：字段见 docs/webui.md §5.2 / §5.3，不含 token）
# 退出码: 0 成功 · 10 已是当前状态 · 20 停止失败 · 30 payload 缺失/校验失败 · 40 切换失败 · 50 版本闸门拒绝
#         · 60 运行时未就绪（容器起不来 / dsh 没在超时内报出端口；ADR-029）
#
# 契约（ADR-013 决定 B）:
#   ① 非交互（stdin 钉 /dev/null）② 环境钉死 ③ 幂等 ④ 先停后换 ⑤ 默认离线 ⑥ 状态+标记+退出码
#
# 版本闸门（ADR-026）:
#   判定 = lib/semver-gate.sh 的 semver_decide（纯函数，不读盘）
#   处置 = 本文件：低于 floor 先试回落 baked，回落不了才 50；
#         非 rc 预发布默认 50（安全模式未实现），显式放行才起
#
# 两层布局（research §4.2；2026-10-18 裁决：两层优于单层）:
#   base/node/             Node 层（node + npm + pnpm），不随 DSH 版本变
#   base/dsh-<baked>/      DSH 层（dsh 树 + bin wrapper），每个 baked 一份
#   active                 一行：DSH 层名（= payload 的 baked）
#   inbox/                 node-<ver>.tar.gz + node.json · dsh-<baked>.tar.gz + dsh.json
#   base/tools/            基础工具层（可选，ADR-035）：Ubuntu 24.04 arm64 的 .deb；起容器时装进 rootfs
#
# 测试缝（只给 tools/test-service.sh 用）: DSH_ROOT / DSH_RUNTIME=fake / DSH_FAULT=stop|switch|copy
# DSH_ALLOW_ALPHA=1 不是测试缝：非 rc 预发布的放行开关（另见 state/allow-alpha）
# DSH_RUNTIME 默认 real（生产路径）；fake 只在测试里显式给 —— 开机钩子不传任何变量。

exec 0</dev/null
set -u

if [ -d /system/bin ]; then
    PATH=/system/bin:/data/adb/ksu/bin
else
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
fi
# 测试缝：容器里若同时存在 /system/bin（本容器就跑在手机上），强制用宿主工具集，避免每个命令都走 Android toybox
if [ -n "${DSH_PATH_OVERRIDE:-}" ]; then PATH="$DSH_PATH_OVERRIDE"; fi
export PATH
unset CDPATH ENV 2>/dev/null || true

DSH_ROOT=${DSH_ROOT:-/data/local/dsh}
SELF_DIR=$(cd "$(dirname "$0")" 2>/dev/null && pwd)
STATE_DIR="$DSH_ROOT/state"
BASE_DIR="$DSH_ROOT/base"
INBOX_DIR="$DSH_ROOT/inbox"
RUN_DIR="$DSH_ROOT/run"
LOG_DIR="$DSH_ROOT/log"
ACTIVE_FILE="$DSH_ROOT/active"
PID_FILE="$RUN_DIR/dsh.pid"
PID_STAMP="$RUN_DIR/dsh.pid.stamp"     # 该 pid 的进程启动时刻（/proc/<pid>/stat 第 22 字段），用来验身份
BOOT_FILE="$RUN_DIR/bootstrap.json"
LOG_FILE="$LOG_DIR/service.log"
NODE_DIR="$BASE_DIR/node"
SSH_DIR="$BASE_DIR/ssh"                 # ssh 层（可选，ADR-033）：dropbear / dropbearkey / sftp-server / libtomcrypt / libtommath
SSH_STATE_DIR="$DSH_ROOT/ssh"           # 模块域里的 ssh 状态：authorized_keys、hostkeys/（0700）
SSHD_PID_FILE="$RUN_DIR/sshd.pid"
SSHD_PID_STAMP="$RUN_DIR/sshd.pid.stamp"
BRIDGE_DIR="$BASE_DIR/bridge"           # bridge 层（可选，ADR-034）：dsh-bridge + lib/*.mjs + node_modules（真 dsh-client-store / zustand / immer）
TOOLS_DIR="$BASE_DIR/tools"             # tools 层（可选，ADR-035）：Ubuntu 24.04 arm64 的 .deb 包；起容器时装进 rootfs
TOOLS_FAIL_FILE="$RUN_DIR/tools.failed" # 上一次「装进 rootfs」失败的原因（成功 / 没装层时删掉）
DSH_RUNTIME=${DSH_RUNTIME:-real}
DSH_FAULT=${DSH_FAULT:-}

# 只读动词（status / diag / logs / help）和未知动词一个目录都不建：
# diag 的契约是只读（ADR-030）—— 在「什么都没装」的机器上跑一遍也不该留下任何东西（审计 #11）。
# TMPDIR 指向的目录此时可能还不存在；这几个动词只用 cat / sed / grep，不落临时文件。
case ${1:-} in
    boot|start|stop|restart|bootstrap|install|ssh)
        mkdir -p "$STATE_DIR" "$BASE_DIR" "$INBOX_DIR" "$RUN_DIR" "$LOG_DIR" "$RUN_DIR/tmp" 2>/dev/null || true
        # 开机钩子与 root shell 跑在 umask 0 下：这些目录若是壳自己建的，会落成 777，别人就能往
        # base/ 里换层。显式钉住（与 customize.sh 一致：state/base/inbox 755，run/log 700）。
        chmod 755 "$STATE_DIR" "$BASE_DIR" "$INBOX_DIR" 2>/dev/null || true
        chmod 700 "$RUN_DIR" "$LOG_DIR" "$RUN_DIR/tmp" 2>/dev/null || true
        TMPDIR="$RUN_DIR/tmp"; HOME="$RUN_DIR"; export TMPDIR HOME ;;
    *)
        # TMPDIR 只在目录现成时才指向它：指着一个不存在的目录，
        # mksh 的 heredoc 这类要临时文件的工具会静默失败（设备实测：命中区空着、结论照常打印）。
        if [ -d "$RUN_DIR/tmp" ]; then
            TMPDIR="$RUN_DIR/tmp"; export TMPDIR
        else
            unset TMPDIR
        fi
        HOME="$RUN_DIR"; export HOME ;;
esac

# 版本闸门的两件输入：manifest 与库。先找模块域（运行时 / 测试缝），再找脚本同级（仓库里跑）
MANIFEST_FILE=""
for _cand in "$DSH_ROOT/manifest.json" "$SELF_DIR/manifest.json"; do
    if [ -f "$_cand" ]; then MANIFEST_FILE=$_cand; break; fi
done
GATE_LIB=""
for _cand in "$SELF_DIR/lib/semver-gate.sh" "$DSH_ROOT/lib/semver-gate.sh"; do
    if [ -f "$_cand" ]; then GATE_LIB=$_cand; break; fi
done

log() {
    _ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "-")
    printf '[%s] %s\n' "$_ts" "$*" >>"$LOG_FILE" 2>/dev/null || true
    printf '%s\n' "$*"
}
mark() { printf 'DSH_SERVICE_%s\n' "$*"; }
# 只打印、不落盘：给只读动词用（diag 报错时不能往 service.log 里添一行）
say() { printf '%s\n' "$*"; }

# 非 rc 预发布（alpha / beta / dev…）的放行开关。ADR-023 要求它们**强制**禁用全部第三方插件
# （安全模式），而安全模式还没有实现（ADR-012 决定 B 的带外面）——做不到「强制」就不能假装做到了。
#   默认：拒绝启动（exit 50）
#   放行：DSH_ALLOW_ALPHA=1（手动一次性）或 $STATE_DIR/allow-alpha（开机钩子不传变量，靠文件）
alpha_allowed() {
    [ "${DSH_ALLOW_ALPHA:-}" = "1" ] && return 0
    [ -f "$STATE_DIR/allow-alpha" ]
}

# 层名（= 版本号）会被拼进 base/dsh-<ver> 这样的路径（promote_layer 在那里 mv / rm -rf），
# 还会原样写进 .layer / bootstrap.json 的 JSON。所以它必须是干净的 semver：
# 带 / 的「版本」（如 0.2.0-rc.2/../../..）能把 mv / rm -rf 引到 DSH_ROOT 之外去（审计 #16）。
ver_ok() {
    case ${1:-} in
        ''|*/*|*[!0-9A-Za-z.+-]*) return 1 ;;
    esac
    if [ -n "$GATE_LIB" ]; then
        gate_load
        semver_check "$1"
        return $?
    fi
    # 没有库（模块装坏了）：上面已经挡掉了路径分隔符与空白，路径安全够用；
    # 语义是否合法留给启动时的版本闸门（缺库本来就 50）。
    return 0
}

pid_of() { cat "$PID_FILE" 2>/dev/null; }

# /proc/<pid>/stat 的第 22 个字段 = 进程启动时刻（clock ticks），跨 exec 不变。
# 本壳起的进程 comm 里没有空格（sh / chroot / node / sleep），直接数字段即可。
proc_starttime() { awk '{print $22}' "/proc/$1/stat" 2>/dev/null; }

# 这个 pid 是不是本壳起的那个进程：启动时刻必须与落盘的一致。
# run/dsh.pid 在 /data 上，进程崩了、手机重启了都还在；PID 被别的进程复用后
# kill -0 会骗人 —— start 误判 already running（DSH 永不启动），
# stop / rt_fail 还会以 root 杀掉一个无关的进程组。
pid_ours() {
    _p=$(pid_of)
    [ -n "$_p" ] || return 1
    case $_p in *[!0-9]*) return 1 ;; esac
    _want=$(cat "$PID_STAMP" 2>/dev/null)
    if [ -z "$_want" ]; then
        # 旧版本起的实例没有 stamp：退回看 cmdline，只认「chroot 进我们的 rootfs 跑 dsh」和测试缝
        _cmd=$(tr '\0' ' ' <"/proc/$_p/cmdline" 2>/dev/null)
        case $_cmd in
            *chroot*"$(rt_container_rootfs)"*|*"/opt/dsh/current/bin/dsh"*) return 0 ;;
            *"sleep 600"*) [ "$DSH_RUNTIME" = "fake" ] && return 0 ;;
        esac
        return 1
    fi
    _now=$(proc_starttime "$_p")
    [ -n "$_now" ] && [ "$_want" = "$_now" ]
}
pid_alive() { pid_ours; }

active_raw() { # 指针文件的原样内容（只读、不校验）
    [ -f "$ACTIVE_FILE" ] || return 1
    sed -n '1p' "$ACTIVE_FILE" 2>/dev/null | tr -d ' \r\n'
}
active_layer() { # 校验过的层名；指针里不是版本号就当作「没有」
    _al=$(active_raw) || return 1
    ver_ok "$_al" || return 1
    printf '%s\n' "$_al"
}

dsh_dir_of() { printf '%s/dsh-%s\n' "$BASE_DIR" "${1-}"; }

layer_ok() {
    _l=${1:-}
    [ -n "$_l" ] || return 1
    [ -d "$(dsh_dir_of "$_l")" ] || return 1
    [ -f "$(dsh_dir_of "$_l")/.layer" ] || return 1
    return 0
}

node_ok() { [ -d "$NODE_DIR" ] && [ -f "$NODE_DIR/.layer" ]; }
# ssh 层装没装（可选层：inbox 里没有 ssh-*.tar.gz 时 bootstrap 照常成功，sshd 不起）
ssh_ok() {
    [ -f "$SSH_DIR/.layer" ] && [ -x "$SSH_DIR/bin/dropbear" ] && [ -x "$SSH_DIR/bin/dropbearkey" ] \
        && [ -f "$SSH_DIR/bin/sftp-server" ] && [ -f "$SSH_DIR/lib/libtomcrypt.so.1" ] && [ -f "$SSH_DIR/lib/libtommath.so.1" ]
}
# bridge 层装没装（可选层：inbox 里没有 bridge-*.tar.gz 时 bootstrap 照常成功，桥接不可用）
bridge_ok() {
    [ -f "$BRIDGE_DIR/.layer" ] && [ -x "$BRIDGE_DIR/dsh-bridge" ] && [ -f "$BRIDGE_DIR/lib/index.mjs" ] \
        && [ -f "$BRIDGE_DIR/node_modules/@deepseek-ai/dsh-client-store/package.json" ] \
        && [ -f "$BRIDGE_DIR/node_modules/zustand/package.json" ] && [ -f "$BRIDGE_DIR/node_modules/immer/package.json" ]
}
# tools 层装没装（可选层：inbox 里没有 tools-*.tar.gz 时 bootstrap 照常成功，容器里就是没有 git / curl 这些）
tools_ok() {
    [ -f "$TOOLS_DIR/.layer" ] && [ -f "$TOOLS_DIR/packages.json" ] && [ -f "$TOOLS_DIR/install.sh" ] \
        && [ -d "$TOOLS_DIR/debs" ]
}
# run/sshd.pid 是不是本壳起的那个 sshd：启动时刻必须与落盘的一致（与 pid_ours 同一个道理）
sshd_ours() {
    _so=$(cat "$SSHD_PID_FILE" 2>/dev/null)
    [ -n "$_so" ] || return 1
    case $_so in *[!0-9]*) return 1 ;; esac
    _sw=$(cat "$SSHD_PID_STAMP" 2>/dev/null)
    [ -n "$_sw" ] || return 1
    _sn=$(proc_starttime "$_so")
    [ -n "$_sn" ] && [ "$_sw" = "$_sn" ]
}

boot_state() {
    [ -f "$BOOT_FILE" ] || { echo "idle"; return 0; }
    sed -n 's/.*"state"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$BOOT_FILE" 2>/dev/null | head -n1
}

boot_write() {
    _p5=${5-}
    # 显式 600，和 run/dsh.json 一个规矩：开机钩子是在 umask 0 下跑的（真机实测
    # bootstrap.json 落成 666）。已存在的文件不受 umask 影响，所以还得再 chmod 一次。
    ( umask 077
      printf '{"state":"%s","stage":"%s","progress":%s,"error":"%s","payload":"%s"}\n' \
          "$1" "$2" "$3" "$4" "$_p5" >"$BOOT_FILE" 2>/dev/null ) || true
    chmod 600 "$BOOT_FILE" 2>/dev/null || true
}




# ---------- JSON 输出（status --json / diag --json） ----------
# 纯 shell + 一次 awk：status / diag 在层坏掉时也要能用，不能依赖 Node。
# 文档先在 shell 里拼成一串「记录」（每行一条），最后交给 awk 一次转成 JSON：
#   S<TAB>文本  → 按 JSON 转义后的字符串（带引号）
#   R<TAB>原文  → 原样输出（数字 / true / false / null / 标点）
# 为什么不逐个字段转义：真机上每个 `$(…)` + awk + tr 约 10 ms。原来的 `status --json` 要起 220 个外部命令、
# 1.6～3.5 秒（2026-12-20 沙箱里用 /system/bin 的工具集实测），页面每翻一页都等它；改成记录流后只剩 printf + awk。
# 文本值里不会有换行（文件名、read 读到的一行、sed 取的一行）；制表符与回车由 awk 转义，其余控制字符丢掉。
# 转义在 awk 里做（反斜杠 → \\，引号 → \"，制表符 → \t，回车 → \r）。
# **不要用 tr 的八进制范围去控制字符**：真机 toybox tr 不认，会把连字符 `-` 一起删掉（0.3.0-rc.2 → 0.3.0rc.2）。
J=""
jr() { J="${J}R	$1
"; }                                                  # 原文
js() { J="${J}S	$1
"; }                                                  # 要转义的字符串
jt() { case ${1-} in *[!0-9A-Za-z._+:-]*) js "$1" ;; *) jr "\"$1\"" ;; esac; }   # 记号：安全字符直接加引号
jn() {                                                 # 数字：不是纯数字就 null；去掉前导零（0042 → 42，0 → 0）
    case ${1-} in ''|*[!0-9]*) jr null; return 0 ;; esac
    _jn=${1#"${1%%[1-9]*}"}
    jr "${_jn:-0}"
}
jb() { if [ "${1-}" = 1 ]; then jr true; else jr false; fi; }
jsn() { if [ -n "${1-}" ]; then js "$1"; else jr null; fi; }
jcat() { J="$J${1%
}
"; }                                                 # 拼一段子 shell 里产出的记录
json_out() {
    printf '%s' "$J" | LC_ALL=C awk '
        function esc(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); gsub(/\t/, "\\t", s); gsub(/\r/, "\\r", s); gsub(/[[:cntrl:]]/, "", s); return "\"" s "\"" }
        { if (substr($0, 1, 1) == "S") printf "%s", esc(substr($0, 3)); else printf "%s", substr($0, 3) }
        END { printf "\n" }'
}

mark_err() { printf 'DSH_SERVICE_%s\n' "$*" >&2; }   # JSON 模式下标记走 stderr，stdout 保持纯 JSON

json_field() { # $1=file $2=key（用 # 作分隔符：manifest.layers 的键里有 /）
    # 单次 sed：印出第一个匹配就 q（原来接 head -n1，每个字段多起一个进程；真机上每个外部命令约 10 ms）
    sed -n -e "s#.*\"$2\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*#\\1#p" -e "t q" -e "b" -e ":q" -e "q" "$1" 2>/dev/null
}

json_num() { # $1=file $2=key —— 取数字字段（json_field 只认带引号的值）
    sed -n -e "s#.*\"$2\"[[:space:]]*:[[:space:]]*\\([0-9][0-9]*\\).*#\\1#p" -e "t q" -e "b" -e ":q" -e "q" "$1" 2>/dev/null
}

json_bool() { # $1=file $2=key —— 取 true/false（不带引号，json_field 认不出）
    sed -n -e "s#.*\"$2\"[[:space:]]*:[[:space:]]*true.*#true#p" -e "t q" \
        -e "s#.*\"$2\"[[:space:]]*:[[:space:]]*false.*#false#p" -e "t q" -e "b" -e ":q" -e "q" "$1" 2>/dev/null
}

first_match() { # $1=glob -> 第一个真实存在的文件
    for _f in $1; do
        if [ -f "$_f" ]; then printf '%s\n' "$_f"; return 0; fi
    done
    return 1
}

# ---------- 版本闸门（ADR-026）：判定在库，处置在这里 ----------
version_gate() {
    if [ -z "$GATE_LIB" ]; then
        log "版本闸门缺失：找不到 lib/semver-gate.sh（模块装坏了？）"
        mark "START version-library-missing"
        return 50
    fi
    if [ -z "$MANIFEST_FILE" ]; then
        log "版本闸门缺失：找不到 manifest.json（先找 $DSH_ROOT，再找 $SELF_DIR）"
        mark "START version-manifest-missing"
        return 50
    fi

    _vg_floor=$(json_field "$MANIFEST_FILE" floor)
    _vg_baked=$(json_field "$MANIFEST_FILE" baked)
    _vg_installed=$(json_field "$(dsh_dir_of "$_layer")/.layer" version)

    gate_load
    semver_decide "$_vg_installed" "$_vg_floor" "$_vg_baked"

    if [ "$SEMVER_VERDICT" = "ok" ]; then
        if [ "$SEMVER_SAFE_MODE" = "1" ]; then
            if ! alpha_allowed; then
                log "版本闸门拒绝启动：installed=${_vg_installed:-空} 属非 rc 预发布（$SEMVER_REASON），安全模式尚未实现（ADR-023 要求强制禁用全部第三方插件）→ 装回 rc，或显式放行（DSH_ALLOW_ALPHA=1 或 $STATE_DIR/allow-alpha）"
                mark "START version-denied"
                return 50
            fi
            log "版本闸门：installed=${_vg_installed:-空} 属非 rc 预发布（$SEMVER_REASON）→ 已显式放行；安全模式仍未实现，第三方插件没有禁用"
        fi
        node_gate_state
        if [ "$NG_STATE" != "ok" ] && [ "$NG_STATE" != "no-floor" ]; then
            log "版本闸门拒绝启动：$NG_NOTE → 换 Node 层（重新 bootstrap）"
            mark "START version-denied"
            return 50
        fi
        log "版本闸门：ok reason=$SEMVER_REASON installed=${_vg_installed:-空} floor=$_vg_floor baked=$_vg_baked node=${NG_VER:-空}"
        mark "START version-ok"
        return 0
    fi

    # deny：低于 floor 时先试回落 baked —— 这是 floor-only 的正确处置，不是拒绝
    if [ "$SEMVER_REASON" = "below-floor" ]; then
        if layer_ok "$_vg_baked" && semver_cmp "$_vg_baked" "$_vg_floor"; then
            if [ "$SEMVER_CMP" -ge 0 ]; then
                _vg_tmp="$ACTIVE_FILE.tmp"
                if printf '%s\n' "$_vg_baked" >"$_vg_tmp" 2>/dev/null && mv "$_vg_tmp" "$ACTIVE_FILE" 2>/dev/null; then
                    chmod 644 "$ACTIVE_FILE" 2>/dev/null || true
                    _layer=$_vg_baked
                    log "版本闸门：installed=$_vg_installed 低于 floor=$_vg_floor → 已回落 baked=$_vg_baked"
                    mark "START version-fallback"
                    return 0
                fi
                log "版本闸门：回落失败（active 指针写不进去）"
                mark "START version-fallback-failed"
                return 40
            fi
        fi
    fi

    log "版本闸门拒绝启动：reason=$SEMVER_REASON installed=${_vg_installed:-空} floor=$_vg_floor baked=$_vg_baked"
    mark "START version-denied"
    return 50
}

# 库只 source 一次：它开头会把 SEMVER_VERDICT / SEMVER_REASON 清空，
# 判完 DSH 再 source 一次（Node 那道）就把刚做出的判定冲掉了。
gate_load() {
    [ -n "${GATE_LOADED:-}" ] && return 0
    . "$GATE_LIB"
    GATE_LOADED=1
}

# Node 层的 floor（manifest.node_floor）。DSH 0.3.0-rc.2 的 engines 要求 Node ^24.22.3 || >=26.13.1；
# 与其等容器里 dsh 自己报一句 engines 不满足，不如起容器之前就拦下来（审计 #17：node_floor 原来是死配置）。
# 结果放在 NG_STATE / NG_VER / NG_FLOOR / NG_NOTE。
node_gate_state() {
    NG_FLOOR=$(json_field "$MANIFEST_FILE" node_floor)
    NG_VER=$(json_field "$NODE_DIR/.layer" version)
    NG_NOTE=""
    if [ -z "$NG_FLOOR" ]; then NG_STATE=no-floor; return 0; fi
    gate_load
    if ! semver_check "$NG_FLOOR"; then
        NG_STATE=invalid-floor; NG_NOTE="manifest 的 node_floor 不是合法版本号（$NG_FLOOR）"; return 0
    fi
    if ! semver_check "$NG_VER"; then
        NG_STATE=invalid; NG_NOTE="Node 层版本读不出或非法（${NG_VER:-空}）"; return 0
    fi
    if semver_cmp "$NG_VER" "$NG_FLOOR" && [ "$SEMVER_CMP" = -1 ]; then
        NG_STATE=below-floor; NG_NOTE="Node 层 $NG_VER 低于 node_floor $NG_FLOOR"; return 0
    fi
    NG_STATE=ok
    return 0
}

# 只读版（给 status）：不切指针、不启动，只回答"现在这一层允不允许跑"
# 版本闸门的只读判定：结论放变量（status / diag / --json 共用），version_state 再拼成那一行。
version_collect() {
    VS_KIND=""; VS_VERDICT=""; VS_REASON=""; VS_INSTALLED=""; VS_FLOOR=""; VS_BAKED=""; VS_SAFE=""
    VS_NODE=""; VS_NODE_STATE=""; VS_NOTE=""
    if [ -z "$MANIFEST_FILE" ]; then VS_KIND="manifest-missing"; return 0; fi
    if [ -z "$GATE_LIB" ]; then VS_KIND="library-missing"; return 0; fi
    _vs_layer=$(active_layer) || _vs_layer=""
    VS_FLOOR=$(json_field "$MANIFEST_FILE" floor)
    VS_BAKED=$(json_field "$MANIFEST_FILE" baked)
    VS_INSTALLED=$(json_field "$(dsh_dir_of "$_vs_layer")/.layer" version)
    gate_load
    semver_decide "$VS_INSTALLED" "$VS_FLOOR" "$VS_BAKED"
    node_gate_state
    VS_VERDICT=$SEMVER_VERDICT; VS_REASON=$SEMVER_REASON; VS_SAFE=$SEMVER_SAFE_MODE
    VS_NODE=${NG_VER:-}; VS_NODE_STATE=${NG_STATE:-}
    VS_NOTE="node=${NG_VER:-空}"
    case $NG_STATE in
        no-floor) VS_NOTE="node=${NG_VER:-空}（manifest 没有 node_floor）" ;;
        below-floor|invalid|invalid-floor)
            # Node 层过不了 floor：start 会拒绝，status / diag 也要照实说
            VS_NOTE=$NG_NOTE
            # DSH 自己已经被拒时先报 DSH 的原因（start 也是先过 DSH 闸门）；DSH 放行才轮到 Node
            if [ "$SEMVER_VERDICT" = "ok" ]; then
                VS_VERDICT=deny; VS_REASON=node-below-floor
            fi ;;
    esac
}

version_state() {
    version_collect
    if [ -n "$VS_KIND" ]; then echo "$VS_KIND"; return 0; fi
    if [ "$VS_VERDICT" = "ok" ] && [ "$VS_SAFE" = "1" ]; then
        if alpha_allowed; then
            printf 'ok (%s) · installed=%s floor=%s baked=%s · 非 rc 预发布已显式放行，安全模式未实现 · %s' \
                "$VS_REASON" "${VS_INSTALLED:-空}" "${VS_FLOOR:-?}" "${VS_BAKED:-?}" "$VS_NOTE"
        else
            printf 'deny (alpha-needs-safe-mode) · installed=%s floor=%s baked=%s · 非 rc 预发布：安全模式未实现，start 会拒绝 · %s' \
                "${VS_INSTALLED:-空}" "${VS_FLOOR:-?}" "${VS_BAKED:-?}" "$VS_NOTE"
        fi
        return 0
    fi
    printf '%s (%s) · installed=%s floor=%s baked=%s safemode=%s · %s' \
        "$VS_VERDICT" "$VS_REASON" "${VS_INSTALLED:-空}" "${VS_FLOOR:-?}" "${VS_BAKED:-?}" "$VS_SAFE" "$VS_NOTE"
}

# ---------- 运行时适配层（换容器实现只改这两个函数） ----------
# P2（ADR-029）：real = 真 chroot + 两层 bind(ro) + 端口从 stdout 启动行取
#
# 挂载表（最小集：够把 DSH 起起来就够，其余按功能落地再加，见 ADR-029 决定 C）
#   base/node      ro → <rootfs>/opt/dsh/node
#   base/dsh-<ver> ro → <rootfs>/opt/dsh/current
#   data/.dsh      rw → <rootfs>/root/.dsh      ← DSH_HOME（data/ 与 .dsh 都是 0700）
#   workspace      rw → <rootfs>/home/workspace ← 工作环境（宿主 DSH_ROOT/workspace，0700；ADR-031）
#   proc              → <rootfs>/proc
#   tmpfs             → <rootfs>/dev            ← 每次起容器重建
#   devpts            → <rootfs>/dev/pts
#
# 为什么 /dev 要自己建：rootfs 来自 tarball，/dev 里可能只有"普通文件"。
# 真机实测这个 rootfs 的 /dev/null 是 23 字节的普通文件、/dev/ptmx 根本不存在
# → 哈希对、功能死（PTY 直接不可用）。所以这里按 init 的做法建最小 devtmpfs。
RT_ROOT=/opt/dsh
RT_NODE=$RT_ROOT/node
RT_DSH=$RT_ROOT/current
RT_HOME_IN=/root/.dsh
RT_READY_TIMEOUT=${RT_READY_TIMEOUT:-45}
RT_VERIFY_TIMEOUT=${RT_VERIFY_TIMEOUT:-30}     # 容器内 dsh --version 对账的超时
DSH_HOME_HOST="$DSH_ROOT/data/.dsh"
# 工作区（ADR-031）：第三个宿主目录，与 base（本体，只读）、data/.dsh（DSH 数据）各管各的 —— 可删可重建，
# 工作环境崩了不动本体。容器里 bind 到 /home/workspace，dsh 以它为运行目录启动。
DSH_WS_HOST="$DSH_ROOT/workspace"
RT_WS_IN=/home/workspace
# web 端「选择工作区目录」从宿主账户的家目录列起（容器里是 /root，只有隐藏项），工作区不在它下面：
# 在家目录留一条指向挂载点的符号链接作入口（起容器建、停容器撤，见 rt_workspace_link_up）。
RT_WS_LINK=/root/workspace
# 容器里给 dsh 的 --patch overlay：把默认工作区指到工作区挂载点下（见 rt_workspace_patch）。
RT_WS_PATCH=/etc/dsh-chroot/workspace.patch.yml
# 容器里给 dsh 的第二个 --patch overlay：会话日志上传默认钉成关（隐私，ADR-032；见 rt_session_log_patch）。
RT_SL_PATCH=/etc/dsh-chroot/session-log.patch.yml
# ssh（ADR-033）：层挂到 /opt/dsh/ssh（ro）；模块域的 ssh 状态挂到 /root/.ssh（rw，dropbear 只认这个路径下的
# authorized_keys）；SFTP 子系统的路径 dropbear 写死为 /usr/lib/sftp-server，rootfs 里没有，壳建符号链接指进层里。
RT_SSH=$RT_ROOT/ssh
RT_SSH_STATE_IN=/root/.ssh
RT_SFTP_LINK=/usr/lib/sftp-server
RT_SSH_PORT=22
# DSH 的权限模式（变体）：rt_runtime_opts 从 manifest 的 runtime.permission_mode 读进来；空 = 不传。
RT_PERM_MODE=
# bridge（ADR-034）：层挂到 /opt/dsh/bridge（ro）；`ssh root@127.0.0.1 dsh-bridge` 要在 PATH 里找得到 →
# 壳建符号链接 /usr/local/bin/dsh-bridge。桥接不是常驻进程：它读容器里的 /run/dsh-chroot/dsh.json
# （0600，壳在 DSH 就绪后写：port + token）去连本机的 DSH web。
RT_BRIDGE=$RT_ROOT/bridge
RT_BRIDGE_LINK=/usr/local/bin/dsh-bridge
RT_DSN_DIR=/run/dsh-chroot
RT_DSN_FILE=$RT_DSN_DIR/dsh.json
# tools（ADR-035）：层挂到 /opt/dsh/tools（ro）；起容器时在容器里跑层里的 install.sh，把 .deb 装进 rootfs。
# 装没装成记在 rootfs 的戳里（/etc/dsh-chroot/tools.stamp：<版本> <tarball sha256>）—— 戳在 rootfs 里，
# 重装 rootfs 后自然会重装。
RT_TOOLS=$RT_ROOT/tools
RT_TOOLS_STAMP=/etc/dsh-chroot/tools.stamp

rt_container_rootfs() {
    if [ -n "${DSH_CONTAINER_ROOTFS:-}" ]; then printf '%s\n' "$DSH_CONTAINER_ROOTFS"; return 0; fi
    _r=""
    [ -n "$MANIFEST_FILE" ] && _r=$(json_field "$MANIFEST_FILE" container_rootfs)
    [ -n "$_r" ] || _r="/data/local/chroot-distro/ubuntu"
    printf '%s\n' "$_r"
}

rt_busybox() {
    for _b in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
        [ -x "$_b" ] && { printf '%s\n' "$_b"; return 0; }
    done
    command -v busybox 2>/dev/null && return 0
    return 1
}

# 挂载表：生产读 /proc/mounts；DSH_MOUNTS_FILE 是测试缝（CI 里没有真挂载可造）
MOUNTS_FILE=${DSH_MOUNTS_FILE:-/proc/mounts}

rt_is_ro() { # $1=挂载点 -> 0=生效的那层确实只读
    # 生效层 = 这个路径上最上面那条挂载。**不能按 /proc/mounts 的行序猜**：同一挂点多行时，内核会把
    # 新挂载插到已有叠层的下面、再把旧层挪到新层上面（真机 2026-12-21：node 挂点 17 行，最后一行是
    # 被挡在下面的旧层）—— 按行取会把「其实只读」判成 rw。直接问内核这个目录能不能写：只读挂载上
    # access(W_OK) 一律 EROFS，root 也一样。路径不存在算「不是只读」，由调用方按 bind 失败处理。
    [ -e "$1" ] || return 1
    [ -w "$1" ] && return 1
    return 0
}

# rootfs 下「不是本壳挂的」挂载点。chroot-distro 的 android-bind 默认 enable：
# run / login / mount 会把 /data、/system、/sdcard 等整个 Android 根 bind 进 rootfs，
# 用完也不卸载。本壳只管自己那 6 条，其余的既不动也不装看不见 —— 列出来。
rt_foreign_mounts() { # $1=rootfs -> 每行一个挂载点
    _r=$1
    [ -n "$_r" ] || return 0
    awk -v r="$_r/" '$2 ~ "^" r { print $2 }' "$MOUNTS_FILE" 2>/dev/null | while IFS= read -r _m; do
        case $_m in
            "$_r$RT_NODE"|"$_r$RT_DSH"|"$_r$RT_HOME_IN"|"$_r$RT_WS_IN"|"$_r$RT_SSH"|"$_r$RT_SSH_STATE_IN"|"$_r$RT_BRIDGE"|"$_r$RT_TOOLS"|"$_r/proc"|"$_r/dev"|"$_r/dev/pts") ;;
            *) printf '%s\n' "$_m" ;;
        esac
    done
}

# 给日志 / status / diag 用的一行摘要：条数 + 前几个挂载点；没有则返回 1
rt_foreign_summary() { # $1=rootfs
    _fs=$(rt_foreign_mounts "$1")
    [ -n "$_fs" ] || return 1
    printf '%s 条（%s）\n' "$(printf '%s\n' "$_fs" | wc -l | tr -d ' ')" "$(printf '%s\n' "$_fs" | head -n 6 | tr '\n' ' ')"
}

rt_make_ro() { # $1=挂载点
    # 只做**按挂载**的只读重挂（内核 MS_REMOUNT|MS_BIND），绝不碰超级块。
    # toybox 的 `-o remount,ro,bind` 与 `-o remount,ro` 落到内核都是**超级块级** remount（真机在私有
    # tmpfs 上实测：整块 tmpfs 变只读）—— 层挂在 /data 上，哪次成功了整台设备的 /data 就只读了。
    # busybox 的 `remount,ro,bind` 才是按挂载的。挂完必须验，不信返回值；没有 busybox 就如实失败。
    _bb=$(rt_busybox) || _bb=""
    [ -n "$_bb" ] || return 1
    "$_bb" mount -o remount,ro,bind "$1" 2>/dev/null || true
    rt_is_ro "$1" && return 0
    return 1
}

rt_bind() { # $1=src $2=dst $3=ro|rw
    _s=$1; _d=$2; _m=$3
    mkdir -p "$_s" "$_d" 2>/dev/null || true
    if ! mount -o bind "$_s" "$_d" 2>/dev/null; then
        log "runtime: bind 失败（$_s → $_d）"
        return 1
    fi
    if [ "$_m" = "ro" ]; then
        if ! rt_make_ro "$_d"; then
            log "runtime: ⚠️ 只读挂载失败（$_d 仍是 rw）—— 版本层完整性保护缺失，记在 run/layers-rw"
            : >"$RUN_DIR/layers-rw" 2>/dev/null || true
        fi
    fi
    return 0
}

rt_mounts_down() {
    _r=$(rt_container_rootfs)
    [ -n "$_r" ] || return 0
    rt_sshd_stop                      # 先停 sshd，再卸它的 /root/.ssh 与 /opt/dsh/ssh
    rt_bridge_down "$_r"              # 撤 dsh-bridge 符号链接与容器里的连接信息
    rt_workspace_link_down "$_r"      # 撤家目录里的工作区入口链接（只删自己建的那条）
    rt_resolv_down
    for _m in "$_r$RT_SSH_STATE_IN" "$_r$RT_SSH" "$_r$RT_BRIDGE" "$_r$RT_TOOLS" "$_r$RT_WS_IN" "$_r$RT_HOME_IN" "$_r$RT_DSH" "$_r$RT_NODE" "$_r/dev/pts" "$_r/dev" "$_r/proc"; do
        umount -l "$_m" 2>/dev/null || true
    done
    return 0
}

# 容器里的 DNS。rootfs 的 /etc/resolv.conf 常常是悬空符号链接（chroot-distro 的 rootfs 指向
# /run/systemd/resolve/stub-resolv.conf，那个文件只在 chroot-distro 自己的挂载流程里存在）。
# 壳起容器时没人给解析器，容器里的 DSH 就解析不了任何域名 —— 真机 2026-12-16 实测：
# lookup EAI_AGAIN、https fetch failed。这里起容器时补一份，停容器时撤掉自己建的。
# nameserver 写四个、国内的在前：真机 2026-12-17（5G 蜂窝 + Clash，无 Wi-Fi）实测，容器里直连
# 8.8.8.8 / 8.8.4.4 / 1.1.1.1 全部超时，223.5.5.5 / 119.29.29.29 正常 —— chroot-distro 写进
# rootfs 的那两个（8.8.8.8 / 8.8.4.4）在这种网络下容器里一个域名都解析不了。glibc 按顺序试。
rt_resolv_up() { # $1=rootfs
    _rf=$1
    _rcf="$_rf/etc/resolv.conf"
    if [ -L "$_rcf" ]; then
        _tgt=$(readlink "$_rcf" 2>/dev/null)
        [ -n "$_tgt" ] || return 1
        case $_tgt in /*) ;; *) _tgt="/etc/$_tgt" ;; esac
        # 链接目标不许带 ..：壳是 root，绝不能被一条链接引到 rootfs 外面去写文件
        case $_tgt in *..*) return 1 ;; esac
        _abs="$_rf$_tgt"
    else
        _tgt="/etc/resolv.conf"
        _abs="$_rcf"
    fi
    # 已有可用配置就不动。按 rootfs 里的实际目标判：不能跟着绝对链接跑到宿主机的同名路径去
    # （宿主没有、容器里也没有 ≠ 容器里有）。存在的非空文件算可用；悬空链接、目录、空文件不算。
    [ -s "$_abs" ] && return 0
    _had=0
    [ -e "$_abs" ] && _had=1
    mkdir -p "$(dirname "$_abs")" 2>/dev/null || return 1
    (umask 022; printf 'nameserver 223.5.5.5\nnameserver 119.29.29.29\nnameserver 8.8.8.8\nnameserver 1.1.1.1\n' \
        >"$_abs") 2>/dev/null || return 1
    # 只记自己新建的文件：停容器时撤掉；本来就有的（空文件）填了就留着
    [ "$_had" -eq 0 ] && (umask 077; printf '%s\n' "$_tgt" >"$RUN_DIR/.resolv") 2>/dev/null
    return 0
}

rt_resolv_down() {
    _mk="$RUN_DIR/.resolv"
    [ -f "$_mk" ] || return 0
    _rel=$(cat "$_mk" 2>/dev/null)
    rm -f "$_mk" 2>/dev/null || true
    _r=$(rt_container_rootfs)
    [ -n "$_r" ] && [ -n "$_rel" ] || return 0
    case $_rel in /*) ;; *) return 0 ;; esac
    case $_rel in *..*) return 0 ;; esac
    rm -f "$_r$_rel" 2>/dev/null || true
    # 顺手清掉为它建的空目录（rmdir 只删空目录，删不掉就算了）
    _d=$(dirname "$_r$_rel")
    while [ "$_d" != "$_r" ] && [ "${_d#"$_r"}" != "$_d" ]; do
        rmdir "$_d" 2>/dev/null || break
        _d=$(dirname "$_d")
    done
    return 0
}

rt_mounts_up() { # $1=rootfs
    _r=$1
    rt_bind "$NODE_DIR" "$_r$RT_NODE" ro || return 1
    rt_bind "$(dsh_dir_of "$_layer")" "$_r$RT_DSH" ro || return 1
    rt_bind "$DSH_HOME_HOST" "$_r$RT_HOME_IN" rw || return 1
    rt_bind "$DSH_WS_HOST" "$_r$RT_WS_IN" rw || return 1
    rt_workspace_link_up "$_r"        # 家目录里的入口链接（ADR-031 补记）
    if ssh_ok; then
        rt_bind "$SSH_DIR" "$_r$RT_SSH" ro || return 1
        rt_bind "$SSH_STATE_DIR" "$_r$RT_SSH_STATE_IN" rw || return 1
    fi
    if bridge_ok; then
        rt_bind "$BRIDGE_DIR" "$_r$RT_BRIDGE" ro || return 1
        if [ -e "$_r$RT_BRIDGE_LINK" ] && [ ! -L "$_r$RT_BRIDGE_LINK" ]; then
            log "runtime: $_r$RT_BRIDGE_LINK 已存在且不是符号链接 —— 不动它，桥接得用绝对路径调"
        else
            ln -sfn "$RT_BRIDGE/dsh-bridge" "$_r$RT_BRIDGE_LINK" 2>/dev/null \
                || log "runtime: 建不了 $_r$RT_BRIDGE_LINK，桥接得用绝对路径调"
        fi
    fi
    if tools_ok; then
        # 挂不上不挡 DSH：tools 只是容器里的命令行工具（ADR-035），装不成就少几个命令
        rt_bind "$TOOLS_DIR" "$_r$RT_TOOLS" ro \
            || log "runtime: ⚠️ tools 层挂不进容器（$_r$RT_TOOLS）—— 容器里没有 git / curl 这些，DSH 不受影响"
    fi
    mount -t proc proc "$_r/proc" 2>/dev/null || true    # 已被别人挂上是常态，不算错

    mount -t tmpfs tmpfs "$_r/dev" 2>/dev/null || { log "runtime: 挂 tmpfs 到 $_r/dev 失败"; return 1; }
    mkdir -p "$_r/dev/pts" "$_r/dev/shm" 2>/dev/null || true
    for _n in null:1:3 zero:1:5 full:1:7 random:1:8 urandom:1:9 tty:5:0 ptmx:5:2; do
        _nm=${_n%%:*}; _rest=${_n#*:}; _mj=${_rest%%:*}; _mn=${_rest#*:}
        if [ ! -c "$_r/dev/$_nm" ]; then
            rm -f "$_r/dev/$_nm" 2>/dev/null
            mknod "$_r/dev/$_nm" c "$_mj" "$_mn" 2>/dev/null || log "runtime: mknod $_nm 失败"
        fi
        chmod 666 "$_r/dev/$_nm" 2>/dev/null || true
    done
    ln -sf /proc/self/fd "$_r/dev/fd" 2>/dev/null || true
    ln -sf /proc/self/fd/0 "$_r/dev/stdin" 2>/dev/null || true
    ln -sf /proc/self/fd/1 "$_r/dev/stdout" 2>/dev/null || true
    ln -sf /proc/self/fd/2 "$_r/dev/stderr" 2>/dev/null || true
    mount -t devpts devpts "$_r/dev/pts" 2>/dev/null || { log "runtime: 挂 devpts 失败（PTY 会不可用）"; return 1; }
    return 0
}

# 启动行搬运工：只把含 http://127.0.0.1: 的那一行写到结果 fifo，然后把剩余输出吸干。
# 吸干是为了不让 dsh 的下一次写撞 EPIPE；全程不落盘 —— token 不进任何文件（ADR-022）。
rt_reader() { # $1=数据 fifo $2=结果 fifo
    # 先把自己和调用者切开：0–2 换成 /dev/null。必须用 exec —— 调用点上写 `</dev/null >/dev/null 2>&1`
    # 只改 0–2，mksh 为了事后还原会把原来的 stdout/stderr 另存在高位 fd；reader 活得和 dsh 一样久，
    # 那两份副本就一直攥着 `$(dsh-ctl start)` 的管道写端，调用者永远等不到 EOF（2026-12-16 真机实测）。
    exec </dev/null >/dev/null 2>&1
    exec 3<"$1" || exit 1
    while IFS= read -r _l <&3; do
        case $_l in
            *http://127.0.0.1:*) printf '%s\n' "$_l" >"$2" 2>/dev/null; break ;;
        esac
    done
    cat >/dev/null 2>&1 <&3
}

rt_parse_port() { printf '%s' "$1" | sed -n 's#.*127\.0\.0\.1:\([0-9][0-9]*\).*#\1#p' | head -n1; }
rt_parse_token() { printf '%s' "$1" | sed -n 's#.*[?&]token=\([A-Za-z0-9._~-]*\).*#\1#p' | head -n1; }

# 收掉后台 reader。它在两条路上会永远卡住：没有写端时卡在 open(fifo)；主壳等超时后没人读
# .boot.res，它卡在写结果 fifo 上。两条路 rm -f 都不解阻塞 —— 不杀就每次失败泄漏一个进程（审计 #14）。
rt_reader_stop() {
    [ -n "${RT_READER_PID:-}" ] || return 0
    kill -TERM "$RT_READER_PID" 2>/dev/null || true
    RT_READER_PID=""
}

rt_fail() { # $1=原因
    rt_reader_stop
    _p=$(pid_of)
    if [ -n "$_p" ] && pid_ours; then
        kill -TERM "-$_p" 2>/dev/null || kill -TERM "$_p" 2>/dev/null || true
        sleep 1
        kill -KILL "-$_p" 2>/dev/null || kill -KILL "$_p" 2>/dev/null || true
    fi
    rm -f "$PID_FILE" "$PID_STAMP" "$RUN_DIR/.boot.fifo" "$RUN_DIR/.boot.res" 2>/dev/null || true
    [ "$DSH_RUNTIME" = "real" ] && rt_mounts_down
    log "runtime: 起不来（$1）"
    return 1
}

# manifest 的 runtime.*：四个标量 + permission_mode 真读（审计 #17：原来整个 runtime 段是死配置）。
# 值不合法就用默认值 —— 不猜、不让一个坏字段把启动搞崩。
# 不读的有：extra_args / trusted_hosts（JSON 数组，mksh 里没法稳妥解析）、host（本版固定 127.0.0.1，
# 局域网访问要另开决定，见 E-L4U-HOST-001 / ADR-006）。模板的 _unwired 里都列着。
rt_runtime_opts() { # 设置 RT_CMD / RT_PROFILE / RT_PORT / RT_SSH_PORT / RT_PERM_MODE
    RT_CMD=dsh; RT_PROFILE=web; RT_PORT=0; RT_SSH_PORT=22; RT_PERM_MODE=
    [ -n "$MANIFEST_FILE" ] || return 0
    _ro=$(json_field "$MANIFEST_FILE" dsh_cmd)
    case $_ro in ''|*[!A-Za-z0-9._-]*) ;; *) RT_CMD=$_ro ;; esac
    _ro=$(json_field "$MANIFEST_FILE" web_profile)
    case $_ro in ''|*[!A-Za-z0-9._-]*) ;; *) RT_PROFILE=$_ro ;; esac
    _ro=$(json_num "$MANIFEST_FILE" port)
    case $_ro in
        ''|*[!0-9]*|[0-9][0-9][0-9][0-9][0-9][0-9]*) ;;      # 空 / 非数字 / 六位以上：不可信
        *) if [ "$_ro" -le 65535 ]; then RT_PORT=$_ro; fi ;;
    esac
    # sshd 的端口（ADR-033）：默认 22；监听地址写死 127.0.0.1（局域网留到 2.0.0 / 3.0.0）。0 不放行。
    _ro=$(json_num "$MANIFEST_FILE" ssh_port)
    case $_ro in
        ''|*[!0-9]*|[0-9][0-9][0-9][0-9][0-9][0-9]*) ;;
        *) if [ "$_ro" -ge 1 ] && [ "$_ro" -le 65535 ]; then RT_SSH_PORT=$_ro; fi ;;
    esac
    # DSH 的权限模式（变体，2026-12-21）：approval 包写 workspace-write（DSH 的出厂默认），
    # fullaccess 包写 danger-full-access（默认不审批）。DSH 用这一个变量同时决定沙箱模式与审批策略
    # （dsh-base/cordis.patch.yml：mode 与 approval 都读它）。只放行 DSH 认得的三个值；别的值不传 ——
    # 空串会被 DSH 当成模式名用（`process.env.X ?? 'workspace-write'` 只挡 undefined），宁可退回它的默认值。
    _ro=$(json_field "$MANIFEST_FILE" permission_mode)
    case $_ro in
        read-only|workspace-write|danger-full-access) RT_PERM_MODE=$_ro ;;
        '') ;;
        *) log "runtime: manifest 的 permission_mode=\"$_ro\" 不是 DSH 认得的模式，不传 DSH_PERMISSION_MODE" ;;
    esac
    return 0
}

# 起容器前准备挂载点。壳跑在 umask 0 下（开机钩子、root shell），mkdir -p 落成的目录是 777。
# 宿主侧：data/ 是 777 时，能进 /data/local 的任何应用都能把 .dsh 整个改名换掉（改名只看父目录的写权限），
# 壳随后会把换掉的那份 bind 进容器给 root 跑 —— data/ 与 .dsh 一起钉成 700。
rt_prepare_dirs() { # $1=rootfs
    _pd=$1
    mkdir -p "$DSH_HOME_HOST" "$DSH_WS_HOST" 2>/dev/null || true
    chmod 700 "$DSH_ROOT/data" "$DSH_HOME_HOST" "$DSH_WS_HOST" 2>/dev/null || true
    mkdir -p "$_pd$RT_NODE" "$_pd$RT_DSH" "$_pd$RT_HOME_IN" "$_pd/proc" 2>/dev/null || true
    # rootfs 里的挂载点同样是 umask 0 下 mkdir -p 出来的 777：容器里任何用户都能往 /opt/dsh 下面塞东西、
    # 把挂载点本身换掉，而层是 bind 进来给 root 跑的。/opt/dsh 三个钉 755，DSH_HOME 的挂载点跟宿主侧一样 700。
    chmod 755 "$_pd$RT_ROOT" "$_pd$RT_NODE" "$_pd$RT_DSH" 2>/dev/null || true
    chmod 700 "$_pd$RT_HOME_IN" 2>/dev/null || true
    # 工作区挂载点（ADR-031）：宿主侧 workspace 700（工作文件不是公共目录）；rootfs 里 /home 本来就有（755）
    # 就不碰它，是壳顺手建出来的（umask 0 → 777）才钉回 755。
    _pd_had_home=1
    [ -d "$_pd/home" ] || _pd_had_home=0
    mkdir -p "$_pd$RT_WS_IN" 2>/dev/null || true
    [ "$_pd_had_home" -eq 1 ] || chmod 755 "$_pd/home" 2>/dev/null || true
    chmod 700 "$_pd$RT_WS_IN" 2>/dev/null || true
    # ssh（ADR-033）：层装了的才准备。模块域的 ssh 状态 700（authorized_keys 600、hostkeys/ 700）；
    # rootfs 里的两个挂载点：层 755，/root/.ssh 700。
    if ssh_ok; then
        mkdir -p "$SSH_STATE_DIR/hostkeys" "$_pd$RT_SSH" "$_pd$RT_SSH_STATE_IN" 2>/dev/null || true
        chmod 700 "$SSH_STATE_DIR" "$SSH_STATE_DIR/hostkeys" "$_pd$RT_SSH_STATE_IN" 2>/dev/null || true
        chmod 755 "$_pd$RT_SSH" 2>/dev/null || true
    fi
    # bridge（ADR-034）：层装了的才准备。rootfs 里的挂载点 755，放连接信息的目录 700。
    if bridge_ok; then
        mkdir -p "$_pd$RT_BRIDGE" "$_pd$RT_DSN_DIR" 2>/dev/null || true
        chmod 755 "$_pd$RT_BRIDGE" 2>/dev/null || true
        chmod 700 "$_pd$RT_DSN_DIR" 2>/dev/null || true
    fi
    # tools（ADR-035）：层装了的才准备。rootfs 里的挂载点 755（/opt/dsh 本身在上面的 755 里）。
    if tools_ok; then
        mkdir -p "$_pd$RT_TOOLS" 2>/dev/null || true
        chmod 755 "$_pd$RT_TOOLS" 2>/dev/null || true
    fi
}

# 默认工作区落进工作区挂载点（ADR-031）。DSH 的默认工作区是 <Documents>/deepseek-harness/default-workspace，
# Linux 上 <Documents> 取自 `xdg-user-dir DOCUMENTS` —— 精简 rootfs 里没有这个命令，不配的话首次使用直接失败。
# 用 --patch overlay 覆盖 web bundle 里 workspace-controller 这一行的 config；文件放 rootfs 的 /etc/dsh-chroot
# （模块域、容器里可读），不写进 DSH_HOME（那是用户数据）。壳每次启动重写，内容由 RT_WS_IN 推出来。
rt_workspace_patch() { # $1=rootfs
    _wp=$1
    _wp_dir=$_wp${RT_WS_PATCH%/*}
    _wp_file=$_wp$RT_WS_PATCH
    _wp_body="# DSH-Chroot 写入（ADR-031）：默认工作区落在挂载进来的 $RT_WS_IN 下。壳每次启动重写。
- id: workspace-controller
  config:
    documentsDirectory: $RT_WS_IN/Documents"
    mkdir -p "$_wp_dir" 2>/dev/null || return 1
    chmod 755 "$_wp_dir" 2>/dev/null || true
    if [ -f "$_wp_file" ] && [ "$(cat "$_wp_file" 2>/dev/null)" = "$_wp_body" ]; then return 0; fi
    _wp_tmp="$_wp_file.tmp.$$"
    ( umask 022; printf '%s\n' "$_wp_body" >"$_wp_tmp" ) 2>/dev/null || { rm -f "$_wp_tmp" 2>/dev/null; return 1; }
    mv "$_wp_tmp" "$_wp_file" 2>/dev/null || { rm -f "$_wp_tmp" 2>/dev/null; return 1; }
    return 0
}

# 工作区在 web 端目录选择器里的入口（ADR-031 补记）。DSH 的目录选择器默认列宿主账户的家目录，
# 容器里是 /root：里面只有隐藏项（.dsh、.ssh），隐藏项默认不显示，列表看起来是空的，工作区又不在
# 它下面（真机 2026-12-18：后端 directoryPicker/list 对 /home/workspace 正常，只是从家目录点不到）。
# 起容器时在家目录建一条指向挂载点的符号链接，停容器时撤掉 —— 只删自己建的那条；同名的真目录、
# 指向别处的链接都不动。
rt_workspace_link_up() { # $1=rootfs
    _wl=$1
    [ -n "$_wl" ] || return 0
    _wlp="$_wl$RT_WS_LINK"
    if [ -L "$_wlp" ]; then
        [ "$(readlink "$_wlp" 2>/dev/null)" = "$RT_WS_IN" ] && return 0
        log "runtime: $_wlp 已是指向别处的符号链接 —— 不动它"
        return 0
    fi
    if [ -e "$_wlp" ]; then
        log "runtime: $_wlp 已存在且不是符号链接 —— 不动它"
        return 0
    fi
    ln -sfn "$RT_WS_IN" "$_wlp" 2>/dev/null || log "runtime: 建不了 $_wlp（web 端得用铅笔改路径）"
    return 0
}

rt_workspace_link_down() { # $1=rootfs
    _wl=$1
    [ -n "$_wl" ] || return 0
    if [ -L "$_wl$RT_WS_LINK" ] && [ "$(readlink "$_wl$RT_WS_LINK" 2>/dev/null)" = "$RT_WS_IN" ]; then
        rm -f "$_wl$RT_WS_LINK" 2>/dev/null || true
    fi
    return 0
}

# 会话日志上传默认关闭（ADR-032）。dsh-base 给每个 profile 都挂了 session-log-deepseek（默认 enabled: true），
# 会把会话日志事件（dsh_session_log 字段）随发往官方 DeepSeek 模型 API 的请求上传。模块用 --patch overlay 把这一行
# 钉成 enabled: false。overlay 优先于 profile patch：Web 开关（设置 → 通用）想改成 true 会被 DSH 拒绝
# （插件 README：「home patch 和命令行 overlay 保持更高优先级，会拒绝与其冲突的表单写入」）。
# 要放开：建 $STATE_DIR/session-log-deepseek 再重启容器 —— 有了它，壳不写这个 overlay、也不传它的 --patch，
# DSH 回到自己的默认值与 Web 开关。关着的时候事件照样记在本地会话里，放开后会把关期间记的也补传上去。
rt_session_log_patch() { # $1=rootfs
    _sp=$1
    _sp_file=$_sp$RT_SL_PATCH
    if [ -f "$STATE_DIR/session-log-deepseek" ]; then
        rm -f "$_sp_file" 2>/dev/null || true
        return 0
    fi
    _sp_dir=$_sp${RT_SL_PATCH%/*}
    _sp_body="# DSH-Chroot 写入（ADR-032）：会话日志不上传（隐私）。壳每次启动重写；放开见 service.sh 里的说明。
- id: session-log-deepseek
  config:
    enabled: false"
    mkdir -p "$_sp_dir" 2>/dev/null || return 1
    chmod 755 "$_sp_dir" 2>/dev/null || true
    if [ -f "$_sp_file" ] && [ "$(cat "$_sp_file" 2>/dev/null)" = "$_sp_body" ]; then return 0; fi
    _sp_tmp="$_sp_file.tmp.$$"
    ( umask 022; printf '%s\n' "$_sp_body" >"$_sp_tmp" ) 2>/dev/null || { rm -f "$_sp_tmp" 2>/dev/null; return 1; }
    mv "$_sp_tmp" "$_sp_file" 2>/dev/null || { rm -f "$_sp_tmp" 2>/dev/null; return 1; }
    return 0
}

# 启动命令行上的 --patch（启动器自己的 flag，必须排在应用参数之前）。会话日志的 overlay 只在钉成关时才存在，
# 不存在就不传 —— dsh 遇到不存在的 overlay 文件会直接报错。
rt_patch_args() {
    printf '%s' "--patch $RT_WS_PATCH"
    if [ -f "$(rt_container_rootfs)$RT_SL_PATCH" ]; then printf ' %s' "--patch $RT_SL_PATCH"; fi
    return 0
}

# 给容器里 dsh 的 DSH_PERMISSION_MODE（变体：默认审批 / 默认不审批）。manifest 没给合法值就不输出 ——
# 调用处是未加引号的 $(rt_perm_env)，空输出展开成零个词，env -i 后面不会多出一个空参数。
rt_perm_env() {
    [ -n "$RT_PERM_MODE" ] || return 0
    printf '%s\n' "DSH_PERMISSION_MODE=$RT_PERM_MODE"
}

# 撤桥接在容器里留下的两样（ADR-034）：壳建的 dsh-bridge 符号链接（只删自己建的那个）与连接信息。
rt_bridge_down() { # $1=rootfs
    _br=$1
    [ -n "$_br" ] || return 0
    if [ -L "$_br$RT_BRIDGE_LINK" ] && [ "$(readlink "$_br$RT_BRIDGE_LINK" 2>/dev/null)" = "$RT_BRIDGE/dsh-bridge" ]; then
        rm -f "$_br$RT_BRIDGE_LINK" 2>/dev/null || true
    fi
    rm -f "$_br$RT_DSN_FILE" 2>/dev/null || true
    rmdir "$_br$RT_DSN_DIR" 2>/dev/null || true
    return 0
}

# 把 DSH web 的连接信息写进容器（0600 root:root）：桥接读它连本机的 DSH。token 只进这个文件与 run/dsh.json。
rt_dsn_up() { # $1=rootfs $2=端口 $3=token
    _dr=$1
    mkdir -p "$_dr$RT_DSN_DIR" 2>/dev/null || true
    chmod 700 "$_dr$RT_DSN_DIR" 2>/dev/null || true
    _dt="$RUN_DIR/.dsn.json.tmp"
    ( umask 077; printf '{"port":%s,"token":"%s"}\n' "$2" "$3" >"$_dt" ) || return 1
    chmod 600 "$_dt" 2>/dev/null || true
    if ! mv "$_dt" "$_dr$RT_DSN_FILE" 2>/dev/null; then
        rm -f "$_dt" 2>/dev/null || true
        return 1
    fi
    chmod 600 "$_dr$RT_DSN_FILE" 2>/dev/null || true
    return 0
}

# 停 sshd（ADR-033）。幂等：没起、pid 已被别人复用、连 pid 文件都没有，都只是清掉状态文件。
rt_sshd_stop() {
    if sshd_ours; then
        _ss=$(cat "$SSHD_PID_FILE" 2>/dev/null)
        kill -TERM "$_ss" 2>/dev/null || true
        _si=0
        while [ "$_si" -lt 5 ] && kill -0 "$_ss" 2>/dev/null; do sleep 1; _si=$((_si + 1)); done
        kill -0 "$_ss" 2>/dev/null && kill -KILL "$_ss" 2>/dev/null || true
    fi
    rm -f "$SSHD_PID_FILE" "$SSHD_PID_STAMP" 2>/dev/null || true
    # 壳建的 sftp 符号链接：只删自己建的那个（指向层里的 sftp-server）
    _sr=$(rt_container_rootfs)
    if [ -n "$_sr" ] && [ -L "$_sr$RT_SFTP_LINK" ] \
       && [ "$(readlink "$_sr$RT_SFTP_LINK" 2>/dev/null)" = "$RT_SSH/bin/sftp-server" ]; then
        rm -f "$_sr$RT_SFTP_LINK" 2>/dev/null || true
    fi
    return 0
}

# 起 sshd（ADR-033）：dropbear，只听 127.0.0.1，root + 仅密钥。返回非 0 = 没起来（DSH 不受影响）。
rt_sshd_start() { # $1=rootfs
    _sr=$1
    _sl="$LOG_DIR/sshd.log"
    : >"$_sl" 2>/dev/null || true
    chmod 600 "$_sl" 2>/dev/null || true
    # SFTP 子系统：dropbear 写死 /usr/lib/sftp-server，rootfs 里没有 → 符号链接进层里
    if [ -e "$_sr$RT_SFTP_LINK" ] && [ ! -L "$_sr$RT_SFTP_LINK" ]; then
        log "runtime: $_sr$RT_SFTP_LINK 已存在且不是符号链接 —— 不动它，sftp 可能不可用"
    else
        ln -sfn "$RT_SSH/bin/sftp-server" "$_sr$RT_SFTP_LINK" 2>/dev/null \
            || log "runtime: 建不了 $_sr$RT_SFTP_LINK，sftp 可能不可用"
    fi
    # 预检：层的二进制在容器里能不能加载（缺库就起不来）。-V 把版本打到 **stderr** 再以 0 退出
    # （真机实测：只看 stdout 会把「加载得好好的」误判成「加载不了」），所以两路输出一起收，认版本行。
    mkdir -p "$RUN_DIR/tmp" 2>/dev/null || true
    _svf="$RUN_DIR/tmp/.sshd-version.$$"
    timeout 20 chroot "$_sr" /usr/bin/env -i PATH="$RT_SSH/bin:/usr/bin:/bin" LD_LIBRARY_PATH="$RT_SSH/lib" \
        "$RT_SSH/bin/dropbear" -V >"$_svf" 2>&1
    _svr=$?
    _sv=$(head -n1 "$_svf" 2>/dev/null)
    rm -f "$_svf" 2>/dev/null || true
    case "$_sv" in
        *Dropbear*) : ;;
        *)
            printf 'preflight: dropbear -V 退出码 %s，输出：%s\n' "$_svr" "${_sv:-（空）}" >>"$_sl" 2>/dev/null || true
            log "runtime: ssh 层的 dropbear 在容器里加载不了（退出码 $_svr；看 $_sl）—— 不起 sshd"
            return 1
            ;;
    esac
    # 主机密钥：模块域里现成的就用，没有才生成（ed25519 + rsa 3072）。容器里生成（glibc 二进制），写进挂载点。
    for _hk in ed25519 rsa; do
        _hf="$SSH_STATE_DIR/hostkeys/dropbear_${_hk}_host_key"
        if [ ! -s "$_hf" ]; then
            case $_hk in rsa) _hb="-s 3072" ;; *) _hb="" ;; esac
            timeout 60 chroot "$_sr" /usr/bin/env -i PATH="$RT_SSH/bin:/usr/bin:/bin" LD_LIBRARY_PATH="$RT_SSH/lib" \
                "$RT_SSH/bin/dropbearkey" -t "$_hk" $_hb -f "$RT_SSH_STATE_IN/hostkeys/dropbear_${_hk}_host_key" >>"$_sl" 2>&1 \
                || { log "runtime: 生成 $_hk 主机密钥失败（看 $_sl）"; return 1; }
        fi
        chmod 600 "$_hf" 2>/dev/null || true
    done
    # -F 前台（pid 就是 dropbear）· -E 日志进 stderr · -m 不显示 motd · -s -g 禁密码（仅密钥）· -K 60 保活
    # · -T 6 认证次数 · -j -k 禁本地/远程端口转发（容器与宿主共用网络，不做隧道出口）· -p 只听 127.0.0.1
    # · -r 指定主机密钥（2022.83 是 -r；给了 -r 就不读 /etc/dropbear 的默认路径）。
    # pid 文件与启动时刻戳写不出来就不起：写不出来 → 停容器时认不出它 → 会留下孤儿 sshd。
    setsid sh -c 'umask 022; printf "%s\n" "$$" >"$1" || exit 1; awk "{print \$22}" "/proc/$$/stat" >"$2" || exit 1; shift 2; exec "$@"' sh "$SSHD_PID_FILE" "$SSHD_PID_STAMP" \
        chroot "$_sr" /usr/bin/env -i \
        PATH="$RT_SSH/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        LD_LIBRARY_PATH="$RT_SSH/lib" HOME=/root \
        "$RT_SSH/bin/dropbear" -F -E -m -s -g -K 60 -T 6 -j -k -p "127.0.0.1:$RT_SSH_PORT" \
        -r "$RT_SSH_STATE_IN/hostkeys/dropbear_ed25519_host_key" \
        -r "$RT_SSH_STATE_IN/hostkeys/dropbear_rsa_host_key" \
        </dev/null >>"$_sl" 2>&1 &
    rt_sshd_wait 10
}

# 等 sshd 真的在 127.0.0.1:<port> 上听（端口被占时 dropbear 会立刻退出）。/proc/net/tcp 是宿主的（网络共享）。
# 三种情况要分清 —— 真机 2026-12-17 踩过：刚 fork 出去时 pid 文件**还没写出来**，把「文件不存在」当成
# 「sshd 立刻退出了」会删掉 pid 文件、判失败，sshd 却照常起来 → 停容器时认不出它，留下孤儿（占着 22 端口）。
#   ① pid 文件还没出现（正在写）→ 继续等；② 有了 pid、进程没了 → 真退出了（端口被占）→ 失败；
#   ③ 进程在、端口在听 → 就绪。RT_TCP_FILE 只是给契约测试换掉 /proc/net/tcp 用。
rt_sshd_wait() { # $1=最多等几秒
    _sx=$(awk -v p="$RT_SSH_PORT" 'BEGIN { printf "%04X", p }')
    _si=0
    while [ "$_si" -lt "$1" ]; do
        _sp=$(cat "$SSHD_PID_FILE" 2>/dev/null)
        if [ -z "$_sp" ]; then
            :
        elif ! kill -0 "$_sp" 2>/dev/null; then
            log "runtime: sshd 立刻退出了（127.0.0.1:$RT_SSH_PORT 被占？看 $_sl）"
            rm -f "$SSHD_PID_FILE" "$SSHD_PID_STAMP" 2>/dev/null || true
            return 1
        elif awk -v a="0100007F:$_sx" '$2 == a && $4 == "0A" { found = 1 } END { exit !found }' "${RT_TCP_FILE:-/proc/net/tcp}" 2>/dev/null; then
            log "runtime: sshd 就绪 pid=$_sp port=$RT_SSH_PORT（root + 仅密钥，只听 127.0.0.1）"
            return 0
        fi
        sleep 1; _si=$((_si + 1))
    done
    log "runtime: sshd $1s 内没在 127.0.0.1:$RT_SSH_PORT 上听（看 $_sl）"
    rt_sshd_stop
    return 1
}

# ---------- tools 层：起容器时把 .deb 装进 rootfs（ADR-035） ----------
# 层的 .deb 挂到容器 /opt/dsh/tools，在容器里跑层里的 install.sh（dpkg --configure -a → 过滤 →
# apt-get install，索引指到空目录）。装没装成看 rootfs 里的戳；装失败不算 DSH 起不来。
tools_layer_stamp() { # 想要的戳：<版本> <tarball sha256>
    printf '%s %s\n' "$(json_field "$TOOLS_DIR/.layer" version)" "$(json_field "$TOOLS_DIR/.layer" sha256)"
}
tools_applied() { # $1=rootfs -> 0 = rootfs 里的戳与当前层一致
    [ -f "$1$RT_TOOLS_STAMP" ] || return 1
    [ "$(cat "$1$RT_TOOLS_STAMP" 2>/dev/null)" = "$(tools_layer_stamp)" ]
}
# rootfs 的 os-release：读 /usr/lib/os-release 这个真文件（/etc/os-release 常是指向它的符号链接，
# 绝对链接从宿主看会跑到宿主的同名路径去）。
rt_os_release() { # $1=rootfs
    _or="$1/usr/lib/os-release"
    if [ ! -f "$_or" ] && [ -f "$1/etc/os-release" ] && [ ! -L "$1/etc/os-release" ]; then _or="$1/etc/os-release"; fi
    [ -f "$_or" ] || return 1
    cat "$_or" 2>/dev/null
}
tools_distro_ok() { # $1=rootfs -> 0 = Ubuntu 24.04（noble）；这一层只按它烘
    _od=$(rt_os_release "$1") || return 1
    printf '%s\n' "$_od" | grep -q '^ID=ubuntu$' || return 1
    printf '%s\n' "$_od" | grep -q '^VERSION_CODENAME=noble$' || return 1
    return 0
}
tools_apply_fail() { # $1=原因：记账（status / diag 读）+ 记一行日志
    ( umask 077; printf '%s\n' "$1" >"$TOOLS_FAIL_FILE" ) 2>/dev/null || true
    log "runtime: ⚠️ tools 层没装进 rootfs（$1）—— 容器里没有 git / curl 这些，DSH 不受影响（看 $LOG_DIR/tools.log）"
    return 1
}
rt_tools_apply() { # $1=rootfs -> 0 已在 / 装好了；非 0 = 没装成（原因已记进 run/tools.failed）
    _ta=$1
    rm -f "$TOOLS_FAIL_FILE" 2>/dev/null || true
    tools_ok || return 0
    tools_applied "$_ta" && { log "runtime: tools 层 $(json_field "$TOOLS_DIR/.layer" version) 已在 rootfs 里（跳过）"; return 0; }
    if ! grep -q " $_ta$RT_TOOLS " "$MOUNTS_FILE" 2>/dev/null; then
        tools_apply_fail "层没挂到 $_ta$RT_TOOLS"; return 1
    fi
    if ! tools_distro_ok "$_ta"; then
        tools_apply_fail "rootfs 不是 Ubuntu 24.04（noble），这一层只按它烘的"; return 1
    fi
    _ta_log="$LOG_DIR/tools.log"
    : >"$_ta_log" 2>/dev/null || true
    chmod 600 "$_ta_log" 2>/dev/null || true
    if ! chroot "$_ta" /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
        DEBIAN_FRONTEND=noninteractive /bin/sh "$RT_TOOLS/install.sh" >>"$_ta_log" 2>&1; then
        tools_apply_fail "install.sh 失败（看 $_ta_log）"; return 1
    fi
    mkdir -p "$_ta${RT_TOOLS_STAMP%/*}" 2>/dev/null || true
    _ta_tmp="$_ta$RT_TOOLS_STAMP.tmp.$$"
    if ! ( umask 022; printf '%s\n' "$(tools_layer_stamp)" >"$_ta_tmp" ) 2>/dev/null \
        || ! mv "$_ta_tmp" "$_ta$RT_TOOLS_STAMP" 2>/dev/null; then
        rm -f "$_ta_tmp" 2>/dev/null || true
        tools_apply_fail "写不了 $_ta$RT_TOOLS_STAMP"; return 1
    fi
    log "runtime: tools 层 $(json_field "$TOOLS_DIR/.layer" version) 已装进 rootfs"
    return 0
}

rt_real_start() {
    rt_runtime_opts
    _r=$(rt_container_rootfs)
    if [ ! -d "$_r" ]; then
        log "runtime: 容器 rootfs 不存在（$_r）—— 先 chroot-distro install <distro>"
        return 1
    fi
    if [ ! -x "$_r/bin/sh" ]; then
        log "runtime: $_r 不像 rootfs（缺 /bin/sh）"
        return 1
    fi
    rt_prepare_dirs "$_r"
    if ! rt_workspace_patch "$_r"; then
        log "runtime: 写不了 $_r$RT_WS_PATCH —— 默认工作区落不到 $RT_WS_IN，不起（少这个 overlay，容器里的 dsh 会直接报错）"
        return 1
    fi
    if ! rt_session_log_patch "$_r"; then
        log "runtime: 写不了 $_r$RT_SL_PATCH —— 会话日志上传钉不成关（隐私），不起"
        return 1
    fi

    rt_mounts_down                     # 清上一次的残留（幂等）
    rm -f "$RUN_DIR/layers-rw" 2>/dev/null || true
    rt_mounts_up "$_r" || { rt_mounts_down; return 1; }
    rt_resolv_up "$_r" || log "runtime: ⚠️ 容器里没有可用的 /etc/resolv.conf，DNS 不可用"
    if _fsum=$(rt_foreign_summary "$_r"); then
        log "runtime: ⚠️ rootfs 下有 $_fsum 壳没登记的挂载（chroot-distro 的 android-bind？）—— 容器里的进程能碰到它们"
    fi
    # tools 层（ADR-035）：挂载完成之后、起 DSH 之前装进 rootfs。装不成不算 DSH 起不来。
    rt_tools_apply "$_r" || true
    # sshd 与 DSH 谁先起都行；放在 DSH 前面：DSH 起不来时还能 ssh 进去看。sshd 起不来不算 DSH 起不来。
    if ssh_ok; then
        rt_sshd_start "$_r" || log "runtime: ⚠️ sshd 没起来（看 $LOG_DIR/sshd.log）；DSH 不受影响"
    fi

    rm -f "$RUN_DIR/.boot.fifo" "$RUN_DIR/.boot.res" 2>/dev/null || true
    ( umask 077; mkfifo "$RUN_DIR/.boot.fifo" "$RUN_DIR/.boot.res" ) 2>/dev/null || {
        log "runtime: mkfifo 失败"; rt_mounts_down; return 1
    }

    _dshlog="$LOG_DIR/dsh.log"
    : >"$_dshlog" 2>/dev/null || true
    chmod 600 "$_dshlog" 2>/dev/null || true

    # 校验链⑤：跑起来的那个东西是不是它 —— 容器内 dsh --version 必须等于这一层的版本。
    # payload.md §5 说这是「最重要、也最容易跳过」的一道：之前从没做过。
    _want_ver=$(json_field "$(dsh_dir_of "$_layer")/.layer" version)
    # 容器里的 node 要 libatomic.so.1（Node 26 的官方二进制），精简 rootfs 里没有：node 层的 lib/
    # 带着一份，容器里在 /opt/dsh/node/lib。两处进容器都得把 LD_LIBRARY_PATH 指过去 —— 少一处，
    # 容器里的 node 就起不来（真机 2026-12-16：dsh --version = 空，dsh.log 里
    # node: libatomic.so.1: cannot open shared object file）。
    _got_ver=$(timeout "$RT_VERIFY_TIMEOUT" chroot "$_r" /usr/bin/env -i \
        PATH="$RT_NODE/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        LD_LIBRARY_PATH="$RT_NODE/lib" \
        HOME=/root DSH_HOME="$RT_HOME_IN" \
        "$RT_DSH/bin/$RT_CMD" --version 2>>"$_dshlog" | head -n1 | tr -d ' \r')
    _got_ver=${_got_ver#v}
    if [ "$_got_ver" != "$_want_ver" ]; then
        rt_fail "容器内 dsh --version = ${_got_ver:-空}，与层版本 ${_want_ver:-空} 不符（看 $LOG_DIR/dsh.log）"
        return 1
    fi

    # pid 与启动时刻都由子 shell 自己写（setsid 可能会 fork，$! 不一定等于 dsh 的 pid）；
    # 启动时刻在 exec 之前取，exec 之后 pid 与 starttime 都不变
    # ADR-031：dsh 以工作区为运行目录启动（容器里的 sh 先 cd 再 exec，pid 不变）；--patch 是启动器自己的
    # flag，必须排在应用参数（--port 等）之前 —— 启动器把第一个不认识的 token 当作应用参数的开始。
    # umask 022：壳跑在 umask 0 下（开机钩子、root shell），dsh 继承它 —— 真机 2026-12-17 实测默认工作区
    # 那三层目录都建成了 777。宿主侧 workspace 是 0700，外人进不来，但按普通用户 shell 的默认钉成 022。
    setsid sh -c 'printf "%s\n" "$$" >"$1"; awk "{print \$22}" "/proc/$$/stat" >"$2"; shift 2; exec "$@"' sh "$PID_FILE" "$PID_STAMP" \
        chroot "$_r" /usr/bin/env -i \
        PATH="$RT_NODE/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        LD_LIBRARY_PATH="$RT_NODE/lib" \
        HOME=/root DSH_HOME="$RT_HOME_IN" TMPDIR=/tmp SHELL=/bin/bash LANG=C.UTF-8 TERM=xterm-256color \
        $(rt_perm_env) \
        /bin/sh -c 'umask 022; cd "$1" || { echo "runtime: 进不了工作区 $1" >&2; exit 1; }; shift; exec "$@"' sh "$RT_WS_IN" \
        "$RT_DSH/bin/$RT_CMD" "$RT_PROFILE" $(rt_patch_args) --port "$RT_PORT" --no-open --host 127.0.0.1 \
        </dev/null >"$RUN_DIR/.boot.fifo" 2>>"$_dshlog" &
    # reader 自己用 exec 切到 /dev/null（见 rt_reader）。调用点不能再带重定向：mksh 会把调用者的
    # stdout/stderr 另存一份给 reader 攥着，`$(dsh-ctl start)` 就永远等不到 EOF（2026-12-16 真机实测）。
    rt_reader "$RUN_DIR/.boot.fifo" "$RUN_DIR/.boot.res" &
    RT_READER_PID=$!

    _line=$(timeout "$RT_READY_TIMEOUT" sh -c 'IFS= read -r l <"$1" && printf "%s" "$l"' sh "$RUN_DIR/.boot.res" 2>/dev/null)
    if [ -z "$_line" ]; then
        rt_fail "dsh 在 ${RT_READY_TIMEOUT}s 内没报出端口（看 $LOG_DIR/dsh.log）"
        return 1
    fi

    _port=$(rt_parse_port "$_line")
    _token=$(rt_parse_token "$_line")
    case $_port in ''|*[!0-9]*) rt_fail "启动行里没解析出端口"; return 1 ;; esac
    if [ "$_port" -lt 1 ] || [ "$_port" -gt 65535 ]; then rt_fail "端口越界：$_port"; return 1; fi
    if [ -z "$_token" ]; then rt_fail "启动行里没有 token"; return 1; fi

    _pid=$(pid_of)
    if [ -z "$_pid" ] || ! kill -0 "$_pid" 2>/dev/null; then rt_fail "dsh 进程没起来"; return 1; fi

    _tmp="$RUN_DIR/.dsh.json.tmp"
    ( umask 077
      printf '{"schema":1,"port":%s,"url":"http://127.0.0.1:%s/","token":"%s","pid":%s,"layer":"%s","runtime":"real","started_at":"%s"}\n' \
          "$_port" "$_port" "$_token" "$_pid" "$_layer" "$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo -)" >"$_tmp" )
    chmod 600 "$_tmp" 2>/dev/null || true
    if ! mv "$_tmp" "$RUN_DIR/dsh.json" 2>/dev/null; then rt_fail "写 run/dsh.json 失败"; return 1; fi

    if bridge_ok && ! rt_dsn_up "$_r" "$_port" "$_token"; then
        log "runtime: ⚠️ 写不了 $_r$RT_DSN_FILE —— 桥接连不上 DSH（DSH 本身不受影响）"
    fi

    log "runtime: dsh 就绪 pid=$_pid port=$_port（token 只进 run/dsh.json，不进日志）"
    return 0
}

runtime_start() {
    case $DSH_RUNTIME in
        real) rt_real_start ;;
        fake)
            # 测试缝：不起容器，只占一个进程位
            setsid sleep 600 >/dev/null 2>&1 &
            echo $! >"$PID_FILE"
            proc_starttime $! >"$PID_STAMP"
            return 0
            ;;
        *)
            # 拼错就直说，不猜：以前任何非 fake 的值都会掉进 real
            log "runtime: 不认识的 DSH_RUNTIME=$DSH_RUNTIME（只认 real / fake）"
            return 1
            ;;
    esac
}

runtime_stop() {
    _p=$(pid_of)
    if [ -z "$_p" ] || ! pid_ours; then
        rm -f "$PID_FILE" "$PID_STAMP" 2>/dev/null || true
        [ "$DSH_RUNTIME" = "real" ] && rt_mounts_down
        return 10
    fi
    # 先按进程组杀（setsid 起的会话首进程 = pgid），再兜底单杀
    kill -TERM "-$_p" 2>/dev/null || kill -TERM "$_p" 2>/dev/null || true
    _i=0
    while [ "$_i" -lt 10 ]; do
        kill -0 "$_p" 2>/dev/null || break
        sleep 1
        _i=$((_i + 1))
    done
    kill -0 "$_p" 2>/dev/null && { kill -KILL "-$_p" 2>/dev/null || kill -KILL "$_p" 2>/dev/null || true; sleep 1; }
    kill -0 "$_p" 2>/dev/null && return 20
    rm -f "$PID_FILE" "$PID_STAMP" "$RUN_DIR/dsh.json" 2>/dev/null || true
    [ "$DSH_RUNTIME" = "real" ] && rt_mounts_down
    return 0
}

# ---------- 动词 ----------
do_start() {
    if pid_alive; then
        log "already running (pid $(pid_of))"; mark "START already-running"; return 10
    fi
    _layer=$(active_layer) || _layer=""
    if [ -z "$_layer" ] && _raw=$(active_raw) && [ -n "$_raw" ]; then
        log "active 指针里不是版本号（$_raw）：先 bootstrap"; mark "START payload-missing"; return 30
    fi
    if ! layer_ok "$_layer"; then
        log "DSH 层未就绪（active=${_layer:-空}）：先 bootstrap"; mark "START payload-missing"; return 30
    fi
    if ! node_ok; then
        log "Node 层未就绪（base/node）：先 bootstrap"; mark "START payload-missing"; return 30
    fi
    version_gate || return $?
    runtime_start || { mark "START runtime-failed"; return 60; }
    log "started (pid $(pid_of), dsh=$_layer)"; mark "START ok"; return 0
}

do_stop() {
    if [ "$DSH_FAULT" = "stop" ]; then
        log "fault injected: stop 失败"; mark "STOP failed"; return 20
    fi
    if ! pid_alive; then
        # 进程已经不在了（崩溃 / 被杀 / 重启后的残留）：挂载与运行态文件照样要清。
        # 旧实现在这里直接回 10 —— 容器挂载会一直挂到下次 start，
        # run/dsh.json 里的 token 也留在盘上。
        _p=$(pid_of)
        _rt=$(runtime_actual 2>/dev/null) || _rt=""
        rm -f "$PID_FILE" "$PID_STAMP" "$RUN_DIR/dsh.json" 2>/dev/null || true
        if [ -n "$_p" ] && [ -d "/proc/$_p" ]; then
            # PID 被别的进程复用了：只清文件，不卸载挂载（容器若其实还在跑，卸载会把它挂空）
            log "run/dsh.pid 指向的不是本壳起的进程（pid $_p）—— 只清运行态文件，不卸载挂载"
        else
            [ -n "$_rt" ] || _rt=$DSH_RUNTIME
            [ "$_rt" = "real" ] && rt_mounts_down
        fi
        log "already stopped"; mark "STOP already-stopped"; return 10
    fi
    runtime_stop || { log "stop 失败：仍有活跃实例"; mark "STOP failed"; return 20; }
    log "stopped"; mark "STOP ok"; return 0
}

runtime_actual() { # 实际运行态取自 run/dsh.json（没有文件 = 没在跑）
    [ -f "$RUN_DIR/dsh.json" ] || return 1
    json_field "$RUN_DIR/dsh.json" runtime 2>/dev/null
}

# runtime 行：配置值与 run/dsh.json 里的实际值都报；
# dsh.json 在但进程没了 = 上次留下的旧记录，明说，不让它冒充现状
print_runtime_line() {
    _rt_act=$(runtime_actual 2>/dev/null) || _rt_act=""
    if [ -z "$_rt_act" ]; then
        printf 'runtime   : %s（未在运行）\n' "$DSH_RUNTIME"
    elif pid_alive; then
        printf 'runtime   : %s（run/dsh.json: %s）\n' "$DSH_RUNTIME" "$_rt_act"
    else
        printf 'runtime   : %s（未在运行；run/dsh.json: %s 是旧记录）\n' "$DSH_RUNTIME" "$_rt_act"
    fi
}

do_status() {
    _layer=$(active_layer) || _layer=""
    if [ -z "$_layer" ]; then
        # 指针文件在、但内容不是版本号：说清楚，别让它看起来像「从没装过」
        if _raw=$(active_raw) && [ -n "$_raw" ]; then
            _layer=$_raw; _lstate="invalid（不是版本号）"
        else
            _lstate="none"
        fi
    elif layer_ok "$_layer"; then
        _lstate="ok"
    else
        _lstate="missing"
    fi
    if node_ok; then _nstate="ok"; else _nstate="missing"; fi
    if pid_alive; then _proc="running pid $(pid_of)"; else _proc="stopped"; fi
    printf 'root      : %s\n' "$DSH_ROOT"
    printf 'path      : %s\n' "$PATH"
    printf 'home      : %s\n' "$HOME"
    printf 'node      : %s\n' "$_nstate"
    printf 'layer     : %s (%s)\n' "$_layer" "$_lstate"
    printf 'manifest  : %s\n' "${MANIFEST_FILE:-missing}"
    printf 'version   : %s\n' "$(version_state)"
    printf 'dsh       : %s\n' "$_proc"
    print_runtime_line
    if [ -d "$DSH_WS_HOST" ]; then
        printf 'workspace : %s → %s\n' "$DSH_WS_HOST" "$RT_WS_IN"
    else
        printf 'workspace : 未建（起容器时创建）\n'
    fi
    rt_runtime_opts
    if ! ssh_ok; then
        printf 'ssh       : 未装（可选层：inbox 里放 ssh-*.tar.gz + ssh.json 再 bootstrap）\n'
    elif sshd_ours; then
        printf 'ssh       : running pid %s port %s（127.0.0.1，仅密钥）\n' "$(cat "$SSHD_PID_FILE" 2>/dev/null)" "$RT_SSH_PORT"
    else
        printf 'ssh       : stopped（port %s）\n' "$RT_SSH_PORT"
    fi
    if bridge_ok; then
        printf 'bridge    : 已装（%s，ro；ssh root@127.0.0.1 dsh-bridge）\n' "$RT_BRIDGE"
    else
        printf 'bridge    : 未装（可选层：inbox 里放 bridge-*.tar.gz + bridge.json 再 bootstrap）\n'
    fi
    if ! tools_ok; then
        printf 'tools     : 未装（可选层：inbox 里放 tools-*.tar.gz + tools.json 再 bootstrap）\n'
    elif tools_applied "$(rt_container_rootfs)"; then
        printf 'tools     : 已装（%s；已装进 rootfs）\n' "$(json_field "$TOOLS_DIR/.layer" version)"
    elif [ -f "$TOOLS_FAIL_FILE" ]; then
        printf 'tools     : 已装（%s；没装进 rootfs：%s）\n' "$(json_field "$TOOLS_DIR/.layer" version)" "$(cat "$TOOLS_FAIL_FILE" 2>/dev/null)"
    else
        printf 'tools     : 已装（%s；还没装进 rootfs：起容器时装）\n' "$(json_field "$TOOLS_DIR/.layer" version)"
    fi
    if [ -f "$RUN_DIR/layers-rw" ]; then
        printf 'layers    : rw（只读挂载失败：版本层完整性保护缺失，见 ADR-009/ADR-029）\n'
    fi
    if _fsum=$(rt_foreign_summary "$(rt_container_rootfs)"); then
        printf 'mounts    : ⚠️ rootfs 下有 %s 壳没登记的挂载（容器里能碰到，见 diag E-L1C-MNT-002）\n' "$_fsum"
    fi
    if [ -f "$RUN_DIR/dsh.json" ]; then
        if pid_alive; then
            printf 'port      : %s\n' "$(json_num "$RUN_DIR/dsh.json" port)"
        else
            printf 'port      : -（run/dsh.json 是旧记录：进程没在跑）\n'
        fi
    fi
    printf 'bootstrap : %s\n' "$(boot_state)"
    printf 'mode      : local\n'
    mark "STATUS ok"; return 0
}

# status --json：与文本版同一批事实，字段见 docs/webui.md §5.2。不含 token。
# 缺值一律 null（不拿空串冒充）：module / manifest / layer.name / active / layers[].version|sha256|pinned
do_status_json() {
    _mf=${MANIFEST_FILE:-}
    _layer=$(active_layer) || _layer=""
    if [ -z "$_layer" ]; then
        if _raw=$(active_raw) && [ -n "$_raw" ]; then _layer=$_raw; _lstate=invalid; else _lstate=none; fi
    elif layer_ok "$_layer"; then _lstate=ok; else _lstate=missing; fi
    if node_ok; then _nstate=ok; else _nstate=missing; fi
    _alive=0; _pid=""; if pid_alive; then _alive=1; _pid=$(pid_of); fi
    _hasjson=0; [ -f "$RUN_DIR/dsh.json" ] && _hasjson=1
    _rt_act=""; [ "$_hasjson" = 1 ] && _rt_act=$(runtime_actual 2>/dev/null)
    _stale=0; [ "$_hasjson" = 1 ] && [ "$_alive" = 0 ] && _stale=1
    _port=""; [ "$_alive" = 1 ] && _port=$(json_num "$RUN_DIR/dsh.json" port)
    _started=""; [ "$_hasjson" = 1 ] && _started=$(json_field "$RUN_DIR/dsh.json" started_at)
    _wse=0; [ -d "$DSH_WS_HOST" ] && _wse=1
    rt_runtime_opts
    _sshstate=missing; _sshpid=""
    if ssh_ok; then
        if sshd_ours; then _sshstate=running; _sshpid=$(cat "$SSHD_PID_FILE" 2>/dev/null); else _sshstate=stopped; fi
    fi
    _sshport=""; [ "$_sshstate" != missing ] && _sshport=$RT_SSH_PORT
    _brok=0; bridge_ok && _brok=1
    _rf=$(rt_container_rootfs)
    _tok=0; _tver=""; _tap=0
    if tools_ok; then
        _tok=1
        _tver=$(json_field "$TOOLS_DIR/.layer" version)
        tools_applied "$_rf" && _tap=1
    fi
    _lrw=0; [ -f "$RUN_DIR/layers-rw" ] && _lrw=1
    version_collect
    _active=$(active_raw 2>/dev/null) || _active=""

    J=""
    jr '{"schema":1,"module":'
    if [ -n "$_mf" ]; then
        jr '{"id":'; js "$(json_field "$_mf" id)"; jr ',"name":'; js "$(json_field "$_mf" name)"
        jr ',"version":'; js "$(json_field "$_mf" version)"; jr ',"versionCode":'; jn "$(json_num "$_mf" versionCode)"; jr '}'
    else
        jr null
    fi
    jr ',"root":'; js "$DSH_ROOT"
    jr ',"node":{"state":'; jt "$_nstate"; jr '},"layer":{"name":'; jsn "$_layer"; jr ',"state":'; jt "$_lstate"; jr '},"manifest":'; jsn "$_mf"
    # 版本闸门：kind 非空（读不到 manifest / 闸门库）时 verdict 为空，页面按 kind 显示「判不了」
    jr ',"version":{"kind":'; js "$VS_KIND"; jr ',"verdict":'; jt "$VS_VERDICT"; jr ',"reason":'; jt "$VS_REASON"
    jr ',"installed":'; jt "$VS_INSTALLED"; jr ',"floor":'; jt "$VS_FLOOR"; jr ',"baked":'; jt "$VS_BAKED"; jr ',"safeMode":'; jb "$VS_SAFE"
    jr ',"node":'; jt "$VS_NODE"; jr ',"nodeState":'; jt "$VS_NODE_STATE"; jr ',"note":'; js "$VS_NOTE"; jr '}'
    jr ',"dsh":{"running":'; jb "$_alive"; jr ',"pid":'; jn "$_pid"; jr '},"runtime":{"configured":'; jt "$DSH_RUNTIME"
    jr ',"actual":'; jsn "$_rt_act"; jr ',"stale":'; jb "$_stale"; jr '}'
    jr ',"workspace":{"exists":'; jb "$_wse"; jr ',"host":'; js "$DSH_WS_HOST"; jr ',"container":'; js "$RT_WS_IN"; jr '}'
    jr ',"ssh":{"state":'; jt "$_sshstate"; jr ',"pid":'; jn "$_sshpid"; jr ',"port":'; jn "$_sshport"; jr ',"keys":['
    # 已授权公钥：类型 + 注释 + base64 末 12 位（不整把吐）
    if [ -f "$SSH_STATE_DIR/authorized_keys" ]; then
        _keys=$(J=""; _sep=""; while IFS=' 	' read -r _kt _kb _kc; do
            case $_kt in ''|'#'*) continue ;; esac
            jr "$_sep"; _sep=','
            _kid=$_kb; [ "${#_kb}" -gt 12 ] && _kid=${_kb#"${_kb%????????????}"}
            jr '{"type":'; jt "$_kt"; jr ',"comment":'; js "$_kc"; jr ',"id":'; jt "$_kid"; jr '}'
        done <"$SSH_STATE_DIR/authorized_keys"; printf '%s' "$J")
        jcat "$_keys"
    fi
    jr ']},"bridge":{"installed":'; jb "$_brok"; jr '},"tools":{"installed":'; jb "$_tok"; jr ',"version":'; jsn "$_tver"; jr ',"applied":'; jb "$_tap"; jr '},"layersRw":'; jb "$_lrw"; jr ',"foreignMounts":['
    # 壳没登记的挂载（相对 rootfs）
    _fm=$(rt_foreign_mounts "$_rf" | { J=""; _sep=""; while IFS= read -r _m; do
        [ -n "$_m" ] || continue
        jr "$_sep"; _sep=','; js "${_m#"$_rf"}"
    done; printf '%s' "$J"; })
    jcat "$_fm"
    jr '],"port":'; jn "$_port"; jr ',"dshJsonStale":'; jb "$_stale"; jr ',"startedAt":'; jsn "$_started"
    jr ',"bootstrap":'; jt "$(boot_state)"; jr ',"mode":"local","active":'; jsn "$_active"; jr ',"layers":['
    # 五层
    _sep=""
    for _pair in "node node" "dsh dsh-${_active}" "ssh ssh" "bridge bridge" "tools tools"; do
        _kind=${_pair%% *}; _ldir=${_pair#* }
        _lver=""; _lsha=""; _lst=missing; _lpin=""; _lmatch=null
        if [ -f "$BASE_DIR/$_ldir/.layer" ]; then
            _lst=ok
            _lver=$(json_field "$BASE_DIR/$_ldir/.layer" version)
            _lsha=$(json_field "$BASE_DIR/$_ldir/.layer" sha256)
            if [ -n "$_mf" ]; then _lpin=$(json_field "$_mf" "base/$_ldir"); fi
            if [ -n "$_lpin" ]; then
                if [ "$_lpin" = "$_lsha" ]; then _lmatch=true; else _lmatch=false; fi
            fi
        fi
        jr "$_sep"; _sep=','
        jr '{"kind":'; jt "$_kind"; jr ',"dir":'; js "$_ldir"; jr ',"state":'; jt "$_lst"; jr ',"version":'; jsn "$_lver"
        jr ',"sha256":'; jsn "$_lsha"; jr ',"pinned":'; jsn "$_lpin"; jr ',"match":'; jr "$_lmatch"; jr '}'
    done
    jr '],"inbox":['
    _sep=""
    for _f in "$INBOX_DIR"/*; do
        [ -f "$_f" ] || continue
        _st=$(stat -c '%s %y' "$_f" 2>/dev/null) || _st=""
        _fs=${_st%% *}
        _mt=""; [ -n "$_st" ] && _mt=${_st#* }; _mt=${_mt%:*}      # 「2026-12-19 20:38:12.1 +0800」→「2026-12-19 20:38」
        jr "$_sep"; _sep=','
        jr '{"name":'; js "${_f##*/}"; jr ',"size":'; jn "$_fs"; jr ',"mtime":'; js "$_mt"; jr '}'
    done
    jr ']}'
    json_out
    mark_err "STATUS ok"
    return 0
}

# open：把 DSH 网页交给浏览器。暂行不带任何凭据（docs/webui.md §7.1 方案甲）：
# 浏览器有登录 cookie 就直接进，没有就停在 DSH 自己的「连接到此 Host」页。
do_open() {
    if [ ! -f "$RUN_DIR/dsh.json" ]; then
        log "open: DSH 没在运行（run/dsh.json 不在）"; mark "OPEN not-running"; return 60
    fi
    if ! pid_alive; then
        log "open: run/dsh.json 是旧记录，进程没在跑"; mark "OPEN stale"; return 60
    fi
    _op_port=$(json_num "$RUN_DIR/dsh.json" port)
    case $_op_port in ''|*[!0-9]*|0) log "open: run/dsh.json 里没有可用的 port"; mark "OPEN bad-port"; return 30 ;; esac
    _op_url="http://127.0.0.1:$_op_port/"
    if ! command -v am >/dev/null 2>&1; then
        log "open: 找不到 am（不是 Android？）"; mark "OPEN no-am"; return 60
    fi
    if ! am start --user 0 -a android.intent.action.VIEW -d "$_op_url" >/dev/null 2>&1; then
        log "open: am start 失败（没有应用能打开 $_op_url？）"; mark "OPEN am-failed"; return 60
    fi
    log "open: 已交给浏览器 $_op_url"; mark "OPEN ok"; return 0
}

promote_layer() { # $1=staging $2=target
    _stage=$1; _tgt=$2
    if [ "$DSH_FAULT" = "switch" ]; then
        log "fault injected: 切换失败（${_tgt}）"
        return 1
    fi
    rm -rf "${_tgt}.old" 2>/dev/null || true
    if [ -d "$_tgt" ]; then mv "$_tgt" "${_tgt}.old" 2>/dev/null || return 1; fi
    mv "$_stage" "$_tgt" 2>/dev/null || return 1
    # staging 是 umask 0 下 mkdir 的（777）：不钉住，层根目录谁都能写，bin/node、bin/dsh 就能被换掉
    chmod 755 "$_tgt" 2>/dev/null || true
    return 0
}

install_node_layer() { # $1=tarball $2=版本 $3=sha256（写进 .layer，下次自举靠它对账）
    _sn="$BASE_DIR/.staging-node"
    rm -rf "$_sn" 2>/dev/null || true
    mkdir -p "$_sn" 2>/dev/null || true
    tar -xzf "$1" -C "$_sn" 2>/dev/null || return 1
    printf '{"layer":"node","version":"%s","sha256":"%s"}\n' "$2" "${3-}" >"$_sn/.layer" 2>/dev/null || true
    chmod 644 "$_sn/.layer" 2>/dev/null || true
    promote_layer "$_sn" "$NODE_DIR"
}

install_ssh_layer() { # $1=tarball $2=版本 $3=sha256（写进 .layer，下次自举靠它对账）
    _ss="$BASE_DIR/.staging-ssh"
    rm -rf "$_ss" 2>/dev/null || true
    mkdir -p "$_ss" 2>/dev/null || true
    tar -xzf "$1" -C "$_ss" 2>/dev/null || return 1
    printf '{"layer":"ssh","version":"%s","sha256":"%s"}\n' "$2" "${3-}" >"$_ss/.layer" 2>/dev/null || true
    chmod 644 "$_ss/.layer" 2>/dev/null || true
    promote_layer "$_ss" "$SSH_DIR"
}
install_bridge_layer() { # $1=tarball $2=版本 $3=sha256（写进 .layer，下次自举靠它对账）
    _bs="$BASE_DIR/.staging-bridge"
    rm -rf "$_bs" 2>/dev/null || true
    mkdir -p "$_bs" 2>/dev/null || true
    tar -xzf "$1" -C "$_bs" 2>/dev/null || return 1
    printf '{"layer":"bridge","version":"%s","sha256":"%s"}\n' "$2" "${3-}" >"$_bs/.layer" 2>/dev/null || true
    chmod 644 "$_bs/.layer" 2>/dev/null || true
    promote_layer "$_bs" "$BRIDGE_DIR"
}

install_tools_layer() { # $1=tarball $2=版本 $3=sha256（写进 .layer，下次自举靠它对账）
    _ts="$BASE_DIR/.staging-tools"
    rm -rf "$_ts" 2>/dev/null || true
    mkdir -p "$_ts" 2>/dev/null || true
    tar -xzf "$1" -C "$_ts" 2>/dev/null || return 1
    printf '{"layer":"tools","version":"%s","sha256":"%s"}\n' "$2" "${3-}" >"$_ts/.layer" 2>/dev/null || true
    chmod 644 "$_ts/.layer" 2>/dev/null || true
    promote_layer "$_ts" "$TOOLS_DIR"
}

# 校验链①：旁挂清单必须存在、schema/layer 要认得、sha256 要对得上。
# 缺清单就等于不校验 —— 不放行（原来没有清单时直接跳过校验）。
verify_sidecar() { # $1=kind(node|dsh) $2=tarball $3=实际 sha256 -> 0 通过 / 1 失败
    _vk=$1; _vt=$2; _vs=$3
    _vj="$INBOX_DIR/$_vk.json"
    if [ ! -f "$_vj" ]; then
        boot_write failed verifying 40 "manifest-missing" ""
        log "$_vk 层缺旁挂清单 $_vj —— 没有它就无从校验，不放行"
        return 1
    fi
    _vschema=$(json_num "$_vj" schema)
    _vlayer=$(json_field "$_vj" layer)
    if [ "$_vschema" != "1" ] || [ "$_vlayer" != "$_vk" ]; then
        boot_write failed verifying 40 "manifest-invalid" ""
        log "$_vk 层旁挂清单不认识：schema=${_vschema:-空} layer=${_vlayer:-空}（要 schema=1 layer=$_vk）"
        return 1
    fi
    _vwant=$(json_field "$_vj" sha256)
    if [ -z "$_vwant" ] || [ "$_vwant" != "$_vs" ]; then
        boot_write failed verifying 40 "sha256-mismatch" ""
        log "$_vk 层校验失败：期望 ${_vwant:-空} 实得 ${_vs:-无}"
        return 1
    fi
    return 0
}

# 校验链②：归档内 <kind>.meta.json 要与旁挂清单对得上（schema / layer / version|baked / pnpm）。
# 只取 meta 这一个成员，不解整包。
layer_meta_check() { # $1=kind $2=tarball $3=旁挂清单 -> 0 一致 / 1 不一致
    _uk=$1; _ut=$2; _uj=$3
    _us="$RUN_DIR/tmp/.meta-$_uk"
    rm -rf "$_us" 2>/dev/null || true
    mkdir -p "$_us" 2>/dev/null || true
    _umn=$(tar -tzf "$_ut" 2>/dev/null | grep -E "(^|/)$_uk\.meta\.json\$" | head -n1)
    if [ -z "$_umn" ] || ! tar -xzf "$_ut" -C "$_us" "$_umn" 2>/dev/null; then
        log "$_uk 层归档里没有 $_uk.meta.json —— 无从与旁挂清单对账"
        rm -rf "$_us" 2>/dev/null || true
        return 1
    fi
    _um="$_us/$_umn"
    if [ "$(json_num "$_um" schema)" != "1" ] || [ "$(json_field "$_um" layer)" != "$_uk" ]; then
        log "$_uk 层归档内 meta 不认识：schema=$(json_num "$_um" schema) layer=$(json_field "$_um" layer)"
        rm -rf "$_us" 2>/dev/null || true
        return 1
    fi
    case $_uk in
        node)
            _ua="version=$(json_field "$_um" version) pnpm=$(json_field "$_um" pnpm)"
            _ub="version=$(json_field "$_uj" version) pnpm=$(json_field "$_uj" pnpm)"
            ;;
        ssh|bridge|tools)
            _ua="version=$(json_field "$_um" version)"
            _ub="version=$(json_field "$_uj" version)"
            ;;
        *)
            _ua="baked=$(json_field "$_um" baked)"
            _ub="baked=$(json_field "$_uj" baked)"
            ;;
    esac
    if [ "$_ua" != "$_ub" ]; then
        log "$_uk 层归档内 meta 与旁挂清单不一致：归档 [$_ua] / 清单 [$_ub]"
        rm -rf "$_us" 2>/dev/null || true
        return 1
    fi
    rm -rf "$_us" 2>/dev/null || true
    return 0
}

# 旧层清理（审计 #21）：每换一次层，promote_layer 就留一份 <层>.old，base/ 下还会多一棵不再被引用的
# dsh-<旧版本> —— 手机上几轮升级就能把磁盘吃满。只在换层**成功**后清，保留三样：
#   active（刚装的）· manifest 的 baked（闸门回落的目标）· 换层前那一层（ADR-009 的回退目标）。
# 此刻实例已按契约④停下，旧层上不会有挂载。
prune_layers() { # $1=换层前的 active（可空）
    _pl_cur=$(active_layer 2>/dev/null || true)
    _pl_baked=""
    [ -n "$MANIFEST_FILE" ] && _pl_baked=$(json_field "$MANIFEST_FILE" baked)
    _pl_prev=${1:-}
    for _pl_d in "$BASE_DIR"/dsh-* "$BASE_DIR"/*.old "$BASE_DIR"/.staging-*; do
        [ -e "$_pl_d" ] || continue
        _pl_n=${_pl_d##*/}
        case $_pl_n in
            "dsh-$_pl_cur"|"dsh-$_pl_baked"|"dsh-$_pl_prev") continue ;;
        esac
        rm -rf "$_pl_d" 2>/dev/null || true
        log "清理旧层：$_pl_n"
    done
    return 0
}

# 可选层（ssh / bridge，ADR-033 / ADR-034）的校验链：① 旁挂清单 sha256 ② 归档内 meta 与清单对账
# ③ 版本号合法 ④ manifest.layers 的 base/<层名>（没有这一行 / 还是 REPLACE_ME → 跳过并明说）。
# 通过后把版本写进 _opt_ver；失败时把原因写进 _opt_err 并已经 log + mark，调用方直接 return 30。
opt_layer_verify() { # $1=层名 $2=tarball $3=sha256
    _ov_kind=$1; _ov_tar=$2; _ov_sha=$3
    _opt_ver=""; _opt_err=""
    verify_sidecar "$_ov_kind" "$_ov_tar" "$_ov_sha" || { _opt_err="sha256-mismatch"; mark "BOOTSTRAP verify-failed"; return 30; }
    layer_meta_check "$_ov_kind" "$_ov_tar" "$INBOX_DIR/$_ov_kind.json" || { _opt_err="meta-mismatch"; mark "BOOTSTRAP verify-failed"; return 30; }
    _opt_ver=$(json_field "$INBOX_DIR/$_ov_kind.json" version)
    if ! ver_ok "$_opt_ver"; then
        _opt_err="version-invalid"
        log "$_ov_kind.json 的 version 不是合法版本号（${_opt_ver:-空}）"
        mark "BOOTSTRAP verify-failed"; return 30
    fi
    if [ -n "$MANIFEST_FILE" ] && [ "$(json_bool "$MANIFEST_FILE" verify_layer_hashes)" != "false" ]; then
        _ov_m=$(json_field "$MANIFEST_FILE" "base/$_ov_kind")
        _ov_m=${_ov_m#sha256:}
        if [ -z "$_ov_m" ]; then
            log "manifest.layers 里没有 base/$_ov_kind → 跳过 $_ov_kind 层的清单比对（发布前把它填上，与 node / dsh 同样对待）"
        elif [ "$_ov_m" = "REPLACE_ME" ]; then
            log "manifest.layers 的 base/$_ov_kind 还是 REPLACE_ME（开发包）→ 跳过 $_ov_kind 层的清单比对"
        elif [ "$_ov_m" != "$_ov_sha" ]; then
            _opt_err="sha256-mismatch"
            log "$_ov_kind 层与 manifest.layers 不符：base/$_ov_kind 清单 $_ov_m 实得 $_ov_sha"
            mark "BOOTSTRAP verify-failed"; return 30
        else
            log "$_ov_kind 层 sha256 与 manifest.layers 一致"
        fi
    fi
    return 0
}

# 可选层装进它的目录：已装层的版本与内容哈希都和 inbox 的 tarball 相同才复用（与 Node 层同一个规矩）。
# 失败时已经 mark，调用方直接 return 40。
# 版本由调用方按层传进来（$7），**不读全局 `_opt_ver`**：完整自举是「先验两层、再装两层」，验完 `_opt_ver`
# 停在最后一层 —— 真机 2026-12-20：inbox 同时有 ssh 与 bridge 时，ssh 层的 .layer 被写成 bridge 的 1.0.1。
opt_layer_install() { # $1=层名 $2=层目录 $3=ok 函数名 $4=安装函数名 $5=tarball $6=sha256 $7=版本
    _oi_kind=$1; _oi_dir=$2; _oi_ok=$3; _oi_install=$4; _oi_tar=$5; _oi_sha=$6; _oi_want=${7:-}
    if [ -z "$_oi_want" ]; then
        log "$_oi_kind 层没有版本号（调用方没传）—— 不装"
        mark "BOOTSTRAP switch-failed"; return 40
    fi
    _oi_ver=$(json_field "$_oi_dir/.layer" version)
    _oi_cur=$(json_field "$_oi_dir/.layer" sha256)
    if "$_oi_ok" && [ -n "$_oi_ver" ] && [ "$_oi_ver" = "$_oi_want" ] \
        && [ -n "$_oi_sha" ] && [ "$_oi_sha" = "$_oi_cur" ]; then
        log "$_oi_kind 层已是 $_oi_ver（sha256 与 inbox 一致），复用（不重装）"
        chmod 644 "$_oi_dir/.layer" 2>/dev/null || true
    else
        if ! "$_oi_install" "$_oi_tar" "$_oi_want" "$_oi_sha"; then
            log "$_oi_kind 层安装失败（解包或切换）"
            mark "BOOTSTRAP switch-failed"; return 40
        fi
    fi
    # 旧层（promote_layer 挪到 .old 的那份）不留：完整自举在收尾由 prune_layers 清，「只有可选层」那条链
    # 没有收尾，不清就会一直躺在 base/ 里（真机 2026-12-18：bridge 1.0.0 → 1.0.1 后留下 bridge.old）。
    # rm -rf 之前确认它不是挂载点 —— 穿过挂载点删的是底层目录的内容。
    if [ -d "$_oi_dir.old" ] && ! grep -qF " $_oi_dir.old " /proc/mounts 2>/dev/null; then
        rm -rf "$_oi_dir.old" 2>/dev/null || true
        log "清理旧层：${_oi_dir##*/}.old"
    fi
    return 0
}

do_bootstrap() {
    _offline=0
    for a in "$@"; do [ "$a" = "--offline" ] && _offline=1; done

    _node_tar=$(first_match "$INBOX_DIR/node-*.tar.gz") || _node_tar=""
    _dsh_tar=$(first_match "$INBOX_DIR/dsh-*.tar.gz") || _dsh_tar=""
    _ssh_tar=$(first_match "$INBOX_DIR/ssh-*.tar.gz") || _ssh_tar=""            # 可选层（ADR-033）
    _bridge_tar=$(first_match "$INBOX_DIR/bridge-*.tar.gz") || _bridge_tar=""   # 可选层（ADR-034）
    _tools_tar=$(first_match "$INBOX_DIR/tools-*.tar.gz") || _tools_tar=""      # 可选层（ADR-035）
    _ssh_ver=""; _bridge_ver=""; _tools_ver=""
    _ready=0
    [ "$(boot_state)" = "ready" ] && _ready=1
    # 可选层：inbox 里新放了一份（已装的那份哈希对不上）也算「没就绪」，要走到下面去装
    _ssh_sha=""; _ssh_same=1
    if [ -n "$_ssh_tar" ]; then
        _ssh_sha=$(sha256sum "$_ssh_tar" 2>/dev/null | cut -d' ' -f1)
        if [ -z "$_ssh_sha" ] || [ "$_ssh_sha" != "$(json_field "$SSH_DIR/.layer" sha256)" ]; then _ssh_same=0; fi
        # 版本号也要对得上才算「一致」：只比哈希的话，被写错版本号的层（真机 2026-12-20：ssh 层记成
        # bridge 的 1.0.1）永远一致，再自举也改不回来。
        if [ "$_ssh_same" -eq 1 ] \
           && [ "$(json_field "$INBOX_DIR/ssh.json" version)" != "$(json_field "$SSH_DIR/.layer" version)" ]; then _ssh_same=0; fi
    fi
    _bridge_sha=""; _bridge_same=1
    if [ -n "$_bridge_tar" ]; then
        _bridge_sha=$(sha256sum "$_bridge_tar" 2>/dev/null | cut -d' ' -f1)
        if [ -z "$_bridge_sha" ] || [ "$_bridge_sha" != "$(json_field "$BRIDGE_DIR/.layer" sha256)" ]; then _bridge_same=0; fi
        if [ "$_bridge_same" -eq 1 ] \
           && [ "$(json_field "$INBOX_DIR/bridge.json" version)" != "$(json_field "$BRIDGE_DIR/.layer" version)" ]; then _bridge_same=0; fi
    fi

    _tools_sha=""; _tools_same=1
    if [ -n "$_tools_tar" ]; then
        _tools_sha=$(sha256sum "$_tools_tar" 2>/dev/null | cut -d' ' -f1)
        if [ -z "$_tools_sha" ] || [ "$_tools_sha" != "$(json_field "$TOOLS_DIR/.layer" sha256)" ]; then _tools_same=0; fi
        # 版本号也要对得上才算「一致」（与 ssh / bridge 同一个规矩）
        if [ "$_tools_same" -eq 1 ] \
           && [ "$(json_field "$INBOX_DIR/tools.json" version)" != "$(json_field "$TOOLS_DIR/.layer" version)" ]; then _tools_same=0; fi
    fi

    if [ -z "$_node_tar" ] || [ -z "$_dsh_tar" ]; then
        if [ "$_ready" -eq 1 ]; then
            # 装完就把 inbox 里的 tarball 删掉省空间是常见做法：已装层保留，不算缺件
            if [ -z "$_ssh_tar" ] && [ -z "$_bridge_tar" ] && [ -z "$_tools_tar" ]; then
                log "inbox 里没有完整的 payload，已装层保留；要换层就把四个文件都放回 inbox"
                mark "BOOTSTRAP already-ready"; return 10
            fi
            if [ "$_ssh_same" -eq 1 ] && [ "$_bridge_same" -eq 1 ] && [ "$_tools_same" -eq 1 ]; then
                log "inbox 里没有 node / dsh 的 tarball（已装层保留），可选层与已装的一致：already ready"
                mark "BOOTSTRAP already-ready"; return 10
            fi
            # inbox 里只有可选层（node / dsh 的 tarball 早删了）：node / dsh 一律不动，单独走可选层那条链。
            # 先校验、后停实例、再装 —— 校验不过时正在跑的容器不受影响，bootstrap.json 也保持原样
            # （verify_sidecar 会往里写 failed，那说的是 node / dsh，不是这里）。
            log "inbox 里只有可选层：只装可选层，node / dsh 不动"
            _sb_keep=""
            [ -f "$BOOT_FILE" ] && _sb_keep=$(cat "$BOOT_FILE" 2>/dev/null)
            _sb_ok=1
            if [ "$_ssh_same" -eq 0 ]; then
                opt_layer_verify ssh "$_ssh_tar" "$_ssh_sha" || _sb_ok=0
                _ssh_ver=$_opt_ver
            fi
            if [ "$_sb_ok" -eq 1 ] && [ "$_bridge_same" -eq 0 ]; then
                opt_layer_verify bridge "$_bridge_tar" "$_bridge_sha" || _sb_ok=0
                _bridge_ver=$_opt_ver
            fi
            if [ "$_sb_ok" -eq 1 ] && [ "$_tools_same" -eq 0 ]; then
                opt_layer_verify tools "$_tools_tar" "$_tools_sha" || _sb_ok=0
                _tools_ver=$_opt_ver
            fi
            if [ "$_sb_ok" -ne 1 ]; then
                if [ -n "$_sb_keep" ]; then
                    printf '%s\n' "$_sb_keep" >"$BOOT_FILE" 2>/dev/null || true
                    chmod 600 "$BOOT_FILE" 2>/dev/null || true
                fi
                return 30
            fi
            if pid_alive; then
                log "有活跃实例，先停再换层"
                do_stop >/dev/null 2>&1
                if pid_alive; then
                    log "停不掉活跃实例，可选层没装"; mark "BOOTSTRAP stop-failed"; return 20
                fi
            fi
            _sb_done=""
            if [ "$_ssh_same" -eq 0 ]; then
                opt_layer_install ssh "$SSH_DIR" ssh_ok install_ssh_layer "$_ssh_tar" "$_ssh_sha" "$_ssh_ver" || return 40
                _sb_done="ssh=$_ssh_ver"
            fi
            if [ "$_bridge_same" -eq 0 ]; then
                opt_layer_install bridge "$BRIDGE_DIR" bridge_ok install_bridge_layer "$_bridge_tar" "$_bridge_sha" "$_bridge_ver" || return 40
                _sb_done="${_sb_done:+$_sb_done }bridge=$_bridge_ver"
            fi
            if [ "$_tools_same" -eq 0 ]; then
                opt_layer_install tools "$TOOLS_DIR" tools_ok install_tools_layer "$_tools_tar" "$_tools_sha" "$_tools_ver" || return 40
                _sb_done="${_sb_done:+$_sb_done }tools=$_tools_ver"
                log "tools 层已就位；.deb 装进 rootfs 在起容器时做（start / 重启 / 开机）"
            fi
            log "bootstrap 完成（只装了可选层）：$_sb_done"
            mark "BOOTSTRAP ok"; return 0
        fi
        boot_write running downloading 0 "" ""
        if [ "$_offline" -eq 1 ]; then
            boot_write failed failed 0 "payload-missing" ""
            log "缺 payload 层（node 与 dsh 都要），且 --offline 禁止联网"
            mark "BOOTSTRAP payload-missing"; return 30
        fi
        boot_write failed downloading 0 "download-not-implemented" ""
        log "缺 payload 层；联网自举尚未实现（curl 已确认可用，见 ADR-024），请先用 install 投递"
        mark "BOOTSTRAP payload-missing"; return 30
    fi

    # 走到这里说明 inbox 里 node / dsh 两层的 tarball 都在：拿它们的 sha256 与已装层对账。
    # 相同 = 真的就绪（幂等，回 10）；不同 = 有新层要换。
    # 旧实现只看 bootstrap.json 的 state，一旦 ready 就永远回 10 —— install 新层后再 bootstrap
    # 永远是 no-op，升级路径不通（测试里靠手动删 bootstrap.json 绕过）。
    _node_sha=$(sha256sum "$_node_tar" 2>/dev/null | cut -d' ' -f1)
    _dsh_sha=$(sha256sum "$_dsh_tar" 2>/dev/null | cut -d' ' -f1)
    _cur_node_sha=$(json_field "$NODE_DIR/.layer" sha256)
    _cur_dsh_sha=$(json_field "$(dsh_dir_of "$(active_layer 2>/dev/null || true)")/.layer" sha256)
    if [ "$_ready" -eq 1 ] && [ -n "$_node_sha" ] && [ "$_node_sha" = "$_cur_node_sha" ] \
        && [ -n "$_dsh_sha" ] && [ "$_dsh_sha" = "$_cur_dsh_sha" ] && [ "$_ssh_same" -eq 1 ] && [ "$_bridge_same" -eq 1 ] && [ "$_tools_same" -eq 1 ]; then
        log "bootstrap already ready"; mark "BOOTSTRAP already-ready"; return 10
    fi
    if [ "$_ready" -eq 1 ]; then
        log "inbox 里的 payload 与已装层不同 → 重新自举"
    fi

    boot_write running downloading 0 "" ""
    boot_write running verifying 40 "" ""

    # 校验链（payload.md §5）：① 旁挂清单 ② 归档内 meta 对账 —— 都过了才动已装层
    verify_sidecar node "$_node_tar" "$_node_sha" || { mark "BOOTSTRAP verify-failed"; return 30; }
    verify_sidecar dsh "$_dsh_tar" "$_dsh_sha" || { mark "BOOTSTRAP verify-failed"; return 30; }
    layer_meta_check node "$_node_tar" "$INBOX_DIR/node.json" \
        || { boot_write failed verifying 40 "meta-mismatch" ""; mark "BOOTSTRAP verify-failed"; return 30; }
    layer_meta_check dsh "$_dsh_tar" "$INBOX_DIR/dsh.json" \
        || { boot_write failed verifying 40 "meta-mismatch" ""; mark "BOOTSTRAP verify-failed"; return 30; }

    # 版本号要拼进 base/dsh-<ver> 的路径（promote_layer 会在那里 mv / rm -rf），还要写进 .layer 与
    # bootstrap.json 的 JSON —— 先校验，不合法就到此为止（审计 #16）。也不再从文件名猜、不再填 unknown：
    # 旁挂清单里没有版本号，就是清单残缺。
    _ver=$(json_field "$INBOX_DIR/dsh.json" baked)
    _node_ver=$(json_field "$INBOX_DIR/node.json" version)
    if ! ver_ok "$_ver"; then
        boot_write failed verifying 40 "version-invalid" ""
        log "dsh.json 的 baked 不是合法版本号（${_ver:-空}）—— 不拿它拼路径"
        mark "BOOTSTRAP verify-failed"; return 30
    fi
    if ! ver_ok "$_node_ver"; then
        boot_write failed verifying 40 "version-invalid" ""
        log "node.json 的 version 不是合法版本号（${_node_ver:-空}）—— 不拿它拼路径"
        mark "BOOTSTRAP verify-failed"; return 30
    fi
    # 可选层（ssh / bridge）：inbox 里有就按同一套校验链走；没有就跳过，不算缺件。
    if [ -n "$_ssh_tar" ]; then
        opt_layer_verify ssh "$_ssh_tar" "$_ssh_sha" \
            || { [ -n "$_opt_err" ] && boot_write failed verifying 40 "$_opt_err" ""; return 30; }
        _ssh_ver=$_opt_ver
    fi
    if [ -n "$_bridge_tar" ]; then
        opt_layer_verify bridge "$_bridge_tar" "$_bridge_sha" \
            || { [ -n "$_opt_err" ] && boot_write failed verifying 40 "$_opt_err" ""; return 30; }
        _bridge_ver=$_opt_ver
    fi
    if [ -n "$_tools_tar" ]; then
        opt_layer_verify tools "$_tools_tar" "$_tools_sha" \
            || { [ -n "$_opt_err" ] && boot_write failed verifying 40 "$_opt_err" ""; return 30; }
        _tools_ver=$_opt_ver
    fi

    # manifest.layers 里 base/node 与 base/dsh-<ver> 的哈希是发布时钉死的真值，
    # 带真值就必须对得上；
    # REPLACE_ME（开发包）或压根没有这一项时跳过并明说 —— 发布模式的生成器不会让 REPLACE_ME 出模块包。
    if [ -n "$MANIFEST_FILE" ] && [ "$(json_bool "$MANIFEST_FILE" verify_layer_hashes)" != "false" ]; then
        _mnode=$(json_field "$MANIFEST_FILE" "base/node")
        _mdsh=""
        [ "$_ver" = "$(json_field "$MANIFEST_FILE" baked)" ] && _mdsh=$(json_field "$MANIFEST_FILE" "base/dsh-$_ver")
        _mnode=${_mnode#sha256:}
        _mdsh=${_mdsh#sha256:}
        if [ -z "$_mnode" ] || [ -z "$_mdsh" ]; then
            log "manifest.layers 里没有可对账的哈希（base/node=${_mnode:-无} · base/dsh-$_ver=${_mdsh:-无}）→ 跳过清单比对"
        elif [ "$_mnode" = "REPLACE_ME" ] || [ "$_mdsh" = "REPLACE_ME" ]; then
            log "manifest.layers 还是 REPLACE_ME（开发包）→ 跳过清单比对；发布前必须填真值"
        elif [ "$_mnode" != "$_node_sha" ] || [ "$_mdsh" != "$_dsh_sha" ]; then
            boot_write failed verifying 40 "sha256-mismatch" ""
            log "层与 manifest.layers 不符：base/node 清单 $_mnode 实得 $_node_sha · base/dsh-$_ver 清单 $_mdsh 实得 $_dsh_sha"
            mark "BOOTSTRAP verify-failed"; return 30
        else
            log "两层 sha256 与 manifest.layers 一致"
        fi
    fi

    # 契约④ 先停后换
    if pid_alive; then
        log "有活跃实例，先停再换层"
        do_stop >/dev/null 2>&1
        if pid_alive; then
            boot_write failed unpacking 50 "stop-failed" ""; mark "BOOTSTRAP stop-failed"; return 20
        fi
    fi

    # --- Node 层：已装层的版本与内容哈希都和 inbox 的 tarball 相同才复用（两层的收益就在这） ---
    # 只看版本号不够：同版本、不同内容的 node 层永远换不上。1.0.27.3 给 node 层加了 libatomic.so.1，
    # 版本号没动；旧实现在这里「复用」，还把 .layer 的 sha256 改写成新 tarball 的哈希 —— 新层没装上，
    # 下次自举却 already ready。真机 2026-12-17：已装旧 node 层的设备刷 1.0.28.3 后容器因缺 libatomic 起不来。
    boot_write running unpacking 60 "" "$_ver"
    _cur_ver=$(json_field "$NODE_DIR/.layer" version)
    if node_ok && [ -n "$_cur_ver" ] && [ "$_cur_ver" = "$_node_ver" ] \
        && [ -n "$_node_sha" ] && [ "$_node_sha" = "$_cur_node_sha" ]; then
        log "Node 层已是 $_cur_ver（sha256 与 inbox 一致），复用（不重装）"
        # 旧版本装出来的 .layer 可能是 666（umask 0）：复用不改内容，只把权限钉回 644
        chmod 644 "$NODE_DIR/.layer" 2>/dev/null || true
    else
        if node_ok && [ "$_cur_ver" = "$_node_ver" ]; then
            log "Node 层版本同为 $_cur_ver，但内容与 inbox 的 tarball 不同（已装 ${_cur_node_sha:-无 sha256} · inbox $_node_sha）→ 重装"
        fi
        if ! install_node_layer "$_node_tar" "$_node_ver" "$_node_sha"; then
            boot_write failed unpacking 60 "switch-failed" ""; mark "BOOTSTRAP switch-failed"; return 40
        fi
    fi

    # --- 可选层：版本与内容哈希都对得上才复用，和 Node 层同一个规矩 ---
    if [ -n "$_ssh_tar" ]; then
        opt_layer_install ssh "$SSH_DIR" ssh_ok install_ssh_layer "$_ssh_tar" "$_ssh_sha" "$_ssh_ver" \
            || { boot_write failed unpacking 70 "switch-failed" ""; return 40; }
    elif [ -d "$SSH_DIR" ]; then
        log "inbox 里没有 ssh-*.tar.gz，已装的 ssh 层保留"
    else
        log "inbox 里没有 ssh-*.tar.gz，base/ssh 也没有：sshd 不会起（可选层，ADR-033）"
    fi
    if [ -n "$_bridge_tar" ]; then
        opt_layer_install bridge "$BRIDGE_DIR" bridge_ok install_bridge_layer "$_bridge_tar" "$_bridge_sha" "$_bridge_ver" \
            || { boot_write failed unpacking 70 "switch-failed" ""; return 40; }
    elif [ -d "$BRIDGE_DIR" ]; then
        log "inbox 里没有 bridge-*.tar.gz，已装的 bridge 层保留"
    else
        log "inbox 里没有 bridge-*.tar.gz，base/bridge 也没有：桥接不可用（可选层，ADR-034）"
    fi
    if [ -n "$_tools_tar" ]; then
        opt_layer_install tools "$TOOLS_DIR" tools_ok install_tools_layer "$_tools_tar" "$_tools_sha" "$_tools_ver" \
            || { boot_write failed unpacking 70 "switch-failed" ""; return 40; }
        log "tools 层已就位；.deb 装进 rootfs 在起容器时做（start / 重启 / 开机）"
    elif [ -d "$TOOLS_DIR" ]; then
        log "inbox 里没有 tools-*.tar.gz，已装的 tools 层保留"
    else
        log "inbox 里没有 tools-*.tar.gz，base/tools 也没有：容器里没有 git / curl 这些（可选层，ADR-035）"
    fi


    _prev_layer=$(active_layer 2>/dev/null || true)

    # --- DSH 层 ---
    boot_write running unpacking 80 "" "$_ver"
    _sd="$BASE_DIR/.staging-dsh-$_ver"
    rm -rf "$_sd" 2>/dev/null || true
    mkdir -p "$_sd" 2>/dev/null || true
    if ! tar -xzf "$_dsh_tar" -C "$_sd" 2>/dev/null; then
        boot_write failed unpacking 80 "unpack-failed" ""; mark "BOOTSTRAP unpack-failed"; return 30
    fi
    printf '{"layer":"dsh","version":"%s","sha256":"%s"}\n' "$_ver" "$_dsh_sha" >"$_sd/.layer" 2>/dev/null || true
    chmod 644 "$_sd/.layer" 2>/dev/null || true
    if ! promote_layer "$_sd" "$(dsh_dir_of "$_ver")"; then
        boot_write failed unpacking 90 "switch-failed" ""; mark "BOOTSTRAP switch-failed"; return 40
    fi

    if ! printf '%s\n' "$_ver" >"$ACTIVE_FILE" 2>/dev/null; then
        boot_write failed unpacking 90 "pointer-failed" ""; mark "BOOTSTRAP switch-failed"; return 40
    fi
    chmod 644 "$ACTIVE_FILE" 2>/dev/null || true

    boot_write ready ready 100 "" "$_ver"
    prune_layers "$_prev_layer"
    log "bootstrap 完成：node=$_node_ver dsh=$_ver${_ssh_ver:+ ssh=$_ssh_ver}${_bridge_ver:+ bridge=$_bridge_ver}${_tools_ver:+ tools=$_tools_ver}"
    mark "BOOTSTRAP ok"; return 0
}

do_install() {
    _f=${1:-}
    if [ -z "$_f" ] || [ ! -f "$_f" ]; then
        log "install: 文件不存在: ${_f:-<空>}"; mark "INSTALL bad-arg"; return 30
    fi
    # 只看**文件名**：拿整条路径去匹配，会把 /sdcard/node-stuff/dsh-0.3.0-rc.2.tar.gz 认成 node 层
    #（然后顺手删掉 inbox 里的 node tarball）；任意 *.json 也会被收下（审计 #18）。
    _b=$(basename "$_f")
    case $_b in
        node-*.tar.gz) _kind=node ;;
        dsh-*.tar.gz)  _kind=dsh ;;
        ssh-*.tar.gz)  _kind=ssh ;;
        bridge-*.tar.gz) _kind=bridge ;;
        tools-*.tar.gz) _kind=tools ;;
        node.json|dsh.json|ssh.json|bridge.json|tools.json) _kind=json ;;
        *) log "install: 只接受 node-*.tar.gz / dsh-*.tar.gz / ssh-*.tar.gz / bridge-*.tar.gz / tools-*.tar.gz / node.json / dsh.json / ssh.json / bridge.json / tools.json（看的是文件名：$_b）"; mark "INSTALL bad-arg"; return 30 ;;
    esac
    # 先拷到临时名，成功了才轮换：cp 失败（空间不够 / 源文件读不了）时 inbox 里的旧件原封不动。
    # 旧实现先 rm 旧 tarball 再 cp，cp 一失败 inbox 就空了。代价是峰值空间 = 旧 + 新。
    rm -f "$INBOX_DIR"/.incoming-* 2>/dev/null || true      # 上次被打断留下的半截文件
    _tmp="$INBOX_DIR/.incoming-$_b.$$"
    if [ "$DSH_FAULT" = "copy" ]; then
        log "fault injected: 拷贝失败（$_b）"; mark "INSTALL copy-failed"; return 30
    fi
    if ! cp "$_f" "$_tmp" 2>/dev/null; then
        rm -f "$_tmp" 2>/dev/null || true
        log "install: 拷贝失败（$_b）—— inbox 保持原样（先看看空间）"; mark "INSTALL copy-failed"; return 30
    fi
    # inbox 只保留"下一份待装"的同类产物：否则 bootstrap 会挑到旧的那个。
    # 同名的不用先删（mv 直接原子替换）；不同名的先删旧的再落位 —— 宁可在这一瞬间没有 tarball，
    # 也不要让并发的 bootstrap 挑到旧版本。
    case $_kind in
        node) for _old in "$INBOX_DIR"/node-*.tar.gz; do [ "$_old" = "$INBOX_DIR/$_b" ] || rm -f "$_old" 2>/dev/null || true; done ;;
        dsh)  for _old in "$INBOX_DIR"/dsh-*.tar.gz; do [ "$_old" = "$INBOX_DIR/$_b" ] || rm -f "$_old" 2>/dev/null || true; done ;;
        ssh)  for _old in "$INBOX_DIR"/ssh-*.tar.gz; do [ "$_old" = "$INBOX_DIR/$_b" ] || rm -f "$_old" 2>/dev/null || true; done ;;
        bridge) for _old in "$INBOX_DIR"/bridge-*.tar.gz; do [ "$_old" = "$INBOX_DIR/$_b" ] || rm -f "$_old" 2>/dev/null || true; done ;;
        tools) for _old in "$INBOX_DIR"/tools-*.tar.gz; do [ "$_old" = "$INBOX_DIR/$_b" ] || rm -f "$_old" 2>/dev/null || true; done ;;
    esac
    if ! mv -f "$_tmp" "$INBOX_DIR/$_b" 2>/dev/null; then
        rm -f "$_tmp" 2>/dev/null || true
        log "install: 落位失败（$_b）"; mark "INSTALL copy-failed"; return 30
    fi
    log "installed: $_b -> inbox"; mark "INSTALL ok"; return 0
}

do_logs() {
    _n=40
    while [ "$#" -gt 0 ]; do
        case $1 in
            --tail) _n=${2:-40}; shift 2 2>/dev/null || shift ;;
            *) shift ;;
        esac
    done
    [ -f "$LOG_FILE" ] || { mark "LOGS empty"; return 0; }
    tail -n "$_n" "$LOG_FILE"; mark "LOGS ok"; return 0
}

# ---------- diag：把「证据 → 结论」搬到设备侧（ADR-030） ----------
# 退出码: 0 没发现已知问题 / 1 命中了已知问题 / 2 无法判读（缺 lib/errors.sh）
# 纪律: 只读 —— 不改任何状态、不起进程、不 mount/umount。
# --json：同一批证据与结论，输出一个对象（字段见 docs/webui.md §5.3）；标记行走 stderr，stdout 保持纯 JSON。
DIAG_HIT=""
DIAG_JSON=0
DIAG_EV=""

diag_add() {
    case " $DIAG_HIT " in
        *" $1 "*) ;;
        *) DIAG_HIT="$DIAG_HIT${DIAG_HIT:+ }$1" ;;
    esac
}

diag_has() {
    case " $DIAG_HIT " in
        *" $1 "*) return 0 ;;
    esac
    return 1
}


# 一条证据：文本模式打一行（与旧版逐字相同）；JSON 模式往记录流里加一条
diag_ev() { # $1=键 $2=ok|bad|na $3=文本
    if [ "$DIAG_JSON" = 1 ]; then
        if [ -n "$DIAG_EV" ]; then jr ','; fi
        jr '{"key":'; jt "$1"; jr ',"mark":'; jt "$2"; jr ',"text":'; js "$3"; jr '}'
        # 证据单独攒在 DIAG_EV 里（diag_json_out 收尾时 J 要清空重写）；别拿它当「有没有」的标志位用
        DIAG_EV="$DIAG_EV$J"; J=""
        return 0
    fi
    case $2 in
        ok) _dm='✓' ;;
        bad) _dm='✗' ;;
        *) _dm='-' ;;
    esac
    printf '%-9s : %s %s\n' "$1" "$_dm" "$3"
}


# 无法判读（退出码 2）。JSON 模式输出 {"schema":1,"error":…}，标记走 stderr
diag_fail() { # $1=标记后缀 $2=文本
    if [ "$DIAG_JSON" = 1 ]; then
        J=""; jr '{"schema":1,"error":'; js "$2"; jr '}'; json_out
        mark_err "DIAG $1"
    else
        say "$2"
        mark "DIAG $1"
    fi
    return 2
}


# diag --json 的收尾：命中与签名各攒一段记录，输出一个对象（字段见 docs/webui.md §5.3）
diag_json_out() { # $1=rootfs
    _hits=""; _sigs=""; _note="没发现已知故障（表里任何一条都没命中）。"
    if [ -n "$DIAG_HIT" ]; then
        _note="（只列命中的签名；一条都没列 = 这些证据的组合还没登记，按「自证」逐条确认，别猜）"
        _hits=$(emit_errors | { J=""; _sep=""; while IFS='|' read -r _c _l _st _t _exp _fix _probe; do
            [ -n "$_c" ] || continue
            diag_has "$_c" || continue
            jr "$_sep"; _sep=','
            jr '{"code":'; jt "$_c"; jr ',"layer":'; jt "$_l"; jr ',"status":'; jt "$_st"
            jr ',"title":'; js "$_t"; jr ',"fix":'; js "$_fix"; jr ',"probe":'; js "$_probe"; jr ',"expect":'; js "$_exp"; jr '}'
        done; printf '%s' "$J"; })
        _sigs=$(emit_signatures | { J=""; _sep=""; while IFS='|' read -r _sid _when _vd _nx; do
            [ -n "$_sid" ] || continue
            _miss=""
            for _c in $_when; do
                diag_has "$_c" || _miss=1
            done
            [ -n "$_miss" ] && continue
            jr "$_sep"; _sep=','
            jr '{"id":'; jt "$_sid"; jr ',"verdict":'; js "$_vd"; jr ',"next":'; js "$_nx"; jr '}'
        done; printf '%s' "$J"; })
    fi
    _dj_act=$(runtime_actual 2>/dev/null) || _dj_act=""
    _dj_stale=0
    if [ -n "$_dj_act" ] && ! pid_alive; then _dj_stale=1; fi
    J=""
    jr '{"schema":1,"subject":{"root":'; js "$DSH_ROOT"; jr ',"rootfs":'; js "$1"
    jr ',"runtime":{"configured":'; jt "$DSH_RUNTIME"; jr ',"actual":'; jsn "$_dj_act"; jr ',"stale":'; jb "$_dj_stale"; jr '}}'
    jr ',"evidence":['; jcat "$DIAG_EV"
    jr '],"hits":['; jcat "$_hits"; jr '],"signatures":['; jcat "$_sigs"; jr '],"clean":'
    if [ -z "$DIAG_HIT" ]; then jr true; else jr false; fi
    jr ',"note":'; js "$_note"; jr '}'
    json_out
    if [ -z "$DIAG_HIT" ]; then
        mark_err "DIAG clean"; return 0
    fi
    mark_err "DIAG hit"; return 1
}

do_diag() {
    _lib=""
    for _cand in "$SELF_DIR/lib/errors.sh" "$DSH_ROOT/lib/errors.sh"; do
        [ -f "$_cand" ] && { _lib=$_cand; break; }
    done
    if [ -z "$_lib" ]; then
        diag_fail no-table "diag: 找不到 lib/errors.sh（模块装坏了？）"
        return 2
    fi
    . "$_lib"
    if ! command -v emit_errors >/dev/null 2>&1; then
        diag_fail no-table "diag: lib/errors.sh 是旧格式（没有 emit_errors）——重新生成"
        return 2
    fi

    DIAG_HIT=""
    DIAG_EV=""
    _rf=$(rt_container_rootfs)
    if [ "$DIAG_JSON" != 1 ]; then
        echo "== 被测对象 =="
        printf 'root      : %s\n' "$DSH_ROOT"
        printf 'rootfs    : %s\n' "$_rf"
        print_runtime_line
        echo
        echo "== 证据 =="
    fi

    # 1) payload / 层就绪  → E-L3S-PAY-001
    _al=$(active_layer) || _al=""
    if [ -z "$_al" ]; then
        diag_add E-L3S-PAY-001
        diag_ev payload bad "active 为空（从未 bootstrap）"
    elif ! layer_ok "$_al"; then
        diag_add E-L3S-PAY-001
        diag_ev payload bad "层 $_al 不完整（缺目录或 .layer）"
    elif ! node_ok; then
        diag_add E-L3S-PAY-001
        diag_ev payload bad "Node 层 base/node 不完整"
    else
        diag_ev payload ok "node + layer $_al"
    fi

    if [ ! -d "$_rf" ]; then
        diag_add E-L1C-DEV-001
        diag_ev dev/null bad "rootfs 不存在（$_rf）"
    elif pid_alive; then
        # 2) /dev 可信  → E-L1C-DEV-001（只在容器跑着时判，见下面的 else）
        if [ -c "$_rf/dev/null" ]; then
            diag_ev dev/null ok "字符设备"
        elif [ ! -e "$_rf/dev/null" ]; then
            diag_add E-L1C-DEV-001
            diag_ev dev/null bad "不存在（rootfs 的 /dev 是空的）—— 哈希再对，功能也是死的"
        else
            diag_add E-L1C-DEV-001
            _dn_size=$(wc -c <"$_rf/dev/null" 2>/dev/null | tr -d ' ')
            diag_ev dev/null bad "是 $(ls -ld "$_rf/dev/null" 2>/dev/null | cut -d' ' -f1)、${_dn_size:-?} 字节，不是字符设备 —— 哈希再对，功能也是死的"
        fi

        # 3) devpts  → E-L1C-PTY-001
        if grep -q " $_rf/dev/pts " "$MOUNTS_FILE" 2>/dev/null; then
            diag_ev devpts ok "已挂载"
        elif [ -d "$_rf/dev/pts" ] && [ -c "$_rf/dev/ptmx" ]; then
            diag_ev devpts na "目录与 ptmx 都在，但未见挂载（容器没起时正常）"
        else
            diag_add E-L1C-PTY-001
            diag_ev devpts bad "缺 /dev/pts 或 /dev/ptmx（PTY 会报 out of pty devices）"
        fi

    else
        # 停机：/dev 与 devpts 都是 rt_mounts_up 每次启动重建的（tmpfs + mknod + devpts），
        # 磁盘上看到的是 tarball 自带的普通文件，不代表运行时的状态 —— 这时判故障是误报（审计 #15）。
        diag_ev dev/null na "容器没起（/dev 每次启动重建，停机时不判）"
        diag_ev devpts na "容器没起（devpts 每次启动挂载，停机时不判）"
    fi

    if [ -d "$_rf" ]; then
        # 4) 层只读  → E-L1C-MNT-001（宿主侧的挂载事实，停机时也成立）
        if grep -q " $_rf$RT_DSH " "$MOUNTS_FILE" 2>/dev/null; then
            if rt_is_ro "$_rf$RT_DSH"; then
                diag_ev layers ok "current 是 ro"
            else
                diag_add E-L1C-MNT-001
                diag_ev layers bad "current 是 rw（完整性保护缺失）"
            fi
        else
            diag_ev layers na "current 未挂载（容器没起时正常）"
        fi
    fi

    # 4b) 壳没登记的挂载 → E-L1C-MNT-002
    if _fsum=$(rt_foreign_summary "$_rf"); then
        diag_add E-L1C-MNT-002
        diag_ev mounts bad "rootfs 下有 $_fsum 壳没登记的挂载"
    else
        diag_ev mounts ok "没有壳没登记的挂载"
    fi

    # 5) 版本闸门  → E-L3S-VER-001
    _vs=$(version_state 2>/dev/null || echo "-")
    case $_vs in
        ok*) diag_ev version ok "$_vs" ;;
        *) diag_add E-L3S-VER-001; diag_ev version bad "$_vs" ;;
    esac

    # 6) 端口 / 运行态  → E-L2D-PORT-001
    if [ -f "$RUN_DIR/dsh.json" ]; then
        _pt=$(json_num "$RUN_DIR/dsh.json" port)
        if ! pid_alive; then
            # 容器崩了 / 被杀了：dsh.json 是上次留下的，端口上什么都没有。
            # 旧实现只看「能不能读出数字」→ 死掉的容器照样全绿。
            diag_add E-L2D-PORT-001
            diag_ev port bad "run/dsh.json 在（port ${_pt:-?}）但进程没了 —— 是上次运行留下的旧记录"
        elif [ -z "$_pt" ]; then
            diag_add E-L2D-PORT-001
            diag_ev port bad "run/dsh.json 里没有 port"
        else
            diag_ev port ok "$_pt"
        fi
    elif pid_alive; then
        diag_add E-L2D-PORT-001
        diag_ev port bad "进程在（pid $(pid_of)）却没有 run/dsh.json"
    else
        diag_ev port na "未运行（没在跑就不算故障）"
    fi

    # 7) tools 层（可选）→ E-L1C-PKG-001。层装进 base/tools 不等于装进 rootfs：两件事分开报。
    if ! tools_ok; then
        diag_ev tools na "未装（可选层：容器里没有 git / curl / pip 这些）"
    elif tools_applied "$_rf"; then
        diag_ev tools ok "$(json_field "$TOOLS_DIR/.layer" version)（已装进 rootfs）"
    elif [ -f "$TOOLS_FAIL_FILE" ]; then
        diag_add E-L1C-PKG-001
        diag_ev tools bad "层在，但没装进 rootfs：$(cat "$TOOLS_FAIL_FILE" 2>/dev/null)"
    else
        diag_ev tools na "层已就位，还没装进 rootfs（起容器时装）"
    fi

    if [ "$DIAG_JSON" = 1 ]; then
        diag_json_out "$_rf"
        return $?
    fi
    echo

    if [ -z "$DIAG_HIT" ]; then
        echo "== 结论 =="
        echo "没发现已知故障（表里任何一条都没命中）。"
        mark "DIAG clean"
        return 0
    fi

    echo "== 命中 =="
    emit_errors | while IFS='|' read -r _c _l _st _t _exp _fix _probe; do
        [ -n "$_c" ] || continue
        diag_has "$_c" || continue
        printf '%s [%s/%s]\n' "$_c" "$_l" "$_st"
        printf '  症状 : %s\n' "$_t"
        printf '  处置 : %s\n' "$_fix"
        printf '  自证 : %s  → 期望 %s\n' "$_probe" "$_exp"
    done
    echo

    echo "== 结论 =="
    emit_signatures | while IFS='|' read -r _sid _when _vd _nx; do
        [ -n "$_sid" ] || continue
        _miss=""
        for _c in $_when; do
            diag_has "$_c" || _miss=1
        done
        [ -n "$_miss" ] && continue
        printf '%s：%s\n' "$_sid" "$_vd"
        printf '下一步：%s\n' "$_nx"
    done
    echo "（只列命中的签名；一条都没列 = 这些证据的组合还没登记，按「自证」逐条确认，别猜）"
    mark "DIAG hit"
    return 1
}

# dsh-ctl ssh authorize <公钥文件>：把公钥写进模块域的 authorized_keys（ADR-033）。
# 只收「干净的公钥行」：<类型> <base64> [注释]。带 options（command=…、no-pty…）的行、类型不认识的、
# base64 不合法的，一律整份拒绝、一个字节都不写 —— 文件里有一行不对就不放行。
do_ssh() {
    _sub=${1:-}
    [ "$#" -gt 0 ] && shift
    if [ "$_sub" != authorize ]; then
        log "ssh: 只认 ssh authorize <公钥文件>（收到: ${_sub:-<空>}）"; mark "SSH bad-arg"; return 30
    fi
    _kf=${1:-}
    if [ -z "$_kf" ] || [ -L "$_kf" ] || [ ! -f "$_kf" ]; then
        log "ssh authorize: 公钥文件不存在、是符号链接或不是普通文件: ${_kf:-<空>}"; mark "SSH bad-arg"; return 30
    fi
    _ksize=$(wc -c <"$_kf" 2>/dev/null | tr -d ' ')
    case $_ksize in ''|*[!0-9]*) _ksize=0 ;; esac
    if [ "$_ksize" -lt 32 ] || [ "$_ksize" -gt 16384 ]; then
        log "ssh authorize: 文件大小不对（$_ksize 字节；要的是 authorized_keys 格式的公钥，≤ 16 KiB）"; mark "SSH bad-arg"; return 30
    fi
    _kt_re='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com) [A-Za-z0-9+/]+=*([[:space:]].*)?$'
    _cnt=$(awk -v re="$_kt_re" '
        /^[[:space:]]*$/ || /^#/ { next }
        { n++; if ($0 ~ re) ok++; else bad++ }
        END { printf "%d %d %d\n", n, ok + 0, bad + 0 }' "$_kf" 2>/dev/null)
    _n=${_cnt%% *}; _rest=${_cnt#* }; _okc=${_rest%% *}; _badc=${_rest#* }
    case $_n in ''|*[!0-9]*) _n=0 ;; esac
    case $_okc in ''|*[!0-9]*) _okc=0 ;; esac
    case $_badc in ''|*[!0-9]*) _badc=0 ;; esac
    if [ "$_n" -eq 0 ] || [ "$_badc" -gt 0 ]; then
        log "ssh authorize: 拒绝 —— 共 $_n 行，其中 $_badc 行不是干净的公钥（带 options / 类型不认识 / base64 不合法）；什么都没写"
        mark "SSH bad-key"; return 30
    fi
    mkdir -p "$SSH_STATE_DIR" 2>/dev/null || true
    chmod 700 "$SSH_STATE_DIR" 2>/dev/null || true
    _ak="$SSH_STATE_DIR/authorized_keys"
    if [ ! -f "$_ak" ]; then ( umask 077; : >"$_ak" ) 2>/dev/null || { log "ssh authorize: 建不了 $_ak"; mark "SSH failed"; return 30; }; fi
    chmod 600 "$_ak" 2>/dev/null || true
    _tmp="$RUN_DIR/tmp/.ssh-authorize.$$"
    awk -v re="$_kt_re" '/^[[:space:]]*$/ || /^#/ { next } $0 ~ re { print }' "$_kf" >"$_tmp" 2>/dev/null \
        || { rm -f "$_tmp" 2>/dev/null; log "ssh authorize: 读不了 $_kf"; mark "SSH failed"; return 30; }
    # 已经有了的不重复写（按 类型+base64 认；同一份文件里重复的也只写一次）
    _new="$RUN_DIR/tmp/.ssh-authorize-new.$$"
    # 已有的先读进 seen（getline：authorized_keys 是空文件时 NR==FNR 会把新行全当成「已存在」）
    awk -v ak="$_ak" '
        BEGIN { while ((getline line < ak) > 0) { split(line, f, " "); seen[f[1] " " f[2]] = 1 } }
        { k = $1 " " $2; if (!(k in seen)) { print; seen[k] = 1 } }' "$_tmp" >"$_new" 2>/dev/null \
        || { rm -f "$_tmp" "$_new" 2>/dev/null; log "ssh authorize: 对账失败"; mark "SSH failed"; return 30; }
    _added=$(wc -l <"$_new" 2>/dev/null | tr -d ' ')
    case $_added in ''|*[!0-9]*) _added=0 ;; esac
    if [ "$_added" -gt 0 ]; then
        ( umask 077; cat "$_new" >>"$_ak" ) 2>/dev/null || { rm -f "$_tmp" "$_new" 2>/dev/null; log "ssh authorize: 写 $_ak 失败"; mark "SSH failed"; return 30; }
    fi
    rm -f "$_tmp" "$_new" 2>/dev/null || true
    chmod 600 "$_ak" 2>/dev/null || true
    log "ssh authorize: 新增 $_added 把、已存在 $((_okc - _added)) 把（共 $_okc 行公钥）→ $_ak"
    mark "SSH ok"; return 0
}

usage() { sed -n '2,19p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//'; mark "HELP ok"; return 0; }

main() {
    _verb=${1:-}
    [ "$#" -gt 0 ] && shift
    case $_verb in
        boot)
            # 开机也走一遍对账：inbox 里要是有新层（install 之后重启），顺手换掉；
            # 没有新层 / inbox 已清空时 do_bootstrap 回 10，不解包
            do_bootstrap "$@"; _rc=$?
            [ "$_rc" -eq 0 ] || [ "$_rc" -eq 10 ] || return "$_rc"
            do_start; return $?
            ;;
        start) do_start ;;
        stop) do_stop ;;
        restart)
            do_stop >/dev/null 2>&1; _rc=$?
            [ "$_rc" -eq 20 ] && { log "restart 中止：停不掉"; return 20; }
            do_start ;;
        # 下面 $1 / $2 是动词**之后**的参数（进 case 前已经 shift 掉动词）
        status)
            if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != "--json" ]; }; then
                say "status: 不认这个参数: ${2:-$1}"; mark "STATUS bad-arg"; return 2
            fi
            if [ "${1-}" = "--json" ]; then do_status_json; else do_status; fi ;;
        diag)
            if [ "${1-}" = "--json" ]; then DIAG_JSON=1; fi
            if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != "--json" ]; }; then
                diag_fail bad-arg "diag: 不认这个参数: ${2:-$1}"
            else
                do_diag
            fi ;;
        open) do_open ;;
        bootstrap) do_bootstrap "$@" ;;
        install) do_install "$@" ;;
        ssh) do_ssh "$@" ;;
        logs) do_logs "$@" ;;
        help|--help|-h|"") usage ;;
        *) log "未知动词: $_verb"; mark "ERROR bad-verb"; return 2 ;;
    esac
}

main "$@"
