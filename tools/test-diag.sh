#!/bin/sh
# tools/test-diag.sh —— `diag` 的契约测试（证据 → 命中码 → 组合签名结论）
#
# 为什么要有它：diag 的价值全在"结论正确"，而结论是**推断**——
# 推断错比不做更糟（会把人引到错误的层）。所以每种典型现场都要有一条断言。
#
# 用法: sh tools/test-diag.sh
# 依赖: 无（不需要 root、不联网、不启动容器；假 DSH_ROOT + symlink 造现场）

set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(dirname "$HERE")
SVC="$ROOT/service.sh"
CTL="$ROOT/dsh-ctl"

PASS=0
FAIL=0
_ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
_no() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }

has() { printf '%s' "$1" | grep -q -- "$2"; }

run_has() { # 描述 期望rc 期望出现的串 参数...
    _desc=$1; _want=$2; _needle=$3; shift 3
    _out=$("$@" 2>&1); _rc=$?
    if [ "$_rc" -eq "$_want" ] && has "$_out" "$_needle"; then
        _ok "$_desc (rc=$_rc)"
    else
        _no "$_desc" "期望 rc=$_want 且含 '$_needle'；实得 rc=$_rc；输出: $_out"
    fi
}

run_not() { # 描述 期望rc 不该出现的串 参数...
    _desc=$1; _want=$2; _needle=$3; shift 3
    _out=$("$@" 2>&1); _rc=$?
    if [ "$_rc" -eq "$_want" ] && ! has "$_out" "$_needle"; then
        _ok "$_desc (rc=$_rc)"
    else
        _no "$_desc" "期望 rc=$_want 且不含 '$_needle'；实得 rc=$_rc；输出: $_out"
    fi
}

T=$(mktemp -d /tmp/dsh-diag-test.XXXXXX)
trap 'rm -rf "$T"' EXIT INT TERM

export DSH_RUNTIME=fake
export DSH_PATH_OVERRIDE=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

D() { DSH_ROOT="$1" sh "$SVC" diag; }
# 起 / 停一个假实例：端口与运行态这两项证据的前提是「进程在」
S() { DSH_ROOT="$1" sh "$SVC" start >/dev/null 2>&1; }
X() { DSH_ROOT="$1" sh "$SVC" stop >/dev/null 2>&1; }

# 造一个"看起来都正常"的现场：两层齐 + manifest 对齐 + rootfs 的 /dev/null 借 symlink
# 指向真字符设备（CI 里没 root，不能 mknod——但 [ -c ] 会跟随符号链接，够用）
mk_good() {
    _r=$1
    mkdir -p "$_r/base/node" "$_r/base/dsh-0.2.1-rc.4" "$_r/run" "$_r/log" "$_r/rootfs/dev/pts"
    printf '{"name":"node"}\n' >"$_r/base/node/.layer"
    printf '{"version":"0.2.1-rc.4"}\n' >"$_r/base/dsh-0.2.1-rc.4/.layer"
    printf '0.2.1-rc.4\n' >"$_r/active"
    printf '{"baked":"0.2.1-rc.4","floor":"0.2.1-rc.4","container_rootfs":"%s/rootfs"}\n' \
        "$_r" >"$_r/manifest.json"
    ln -sf /dev/null "$_r/rootfs/dev/null"
    ln -sf /dev/null "$_r/rootfs/dev/ptmx"
    printf '{"port":12345,"token":"x"}\n' >"$_r/run/dsh.json"
}

echo
echo "== 1) 空目录：该报「缺件」而不是一屏现象 =="
mkdir -p "$T/A"
run_has "命中 SIG-MISSING（不是乱猜层）" 1 "SIG-MISSING" D "$T/A"
run_has "同时给出下一步" 1 "dsh-ctl install" D "$T/A"
run_has "命中码里带着自证命令" 1 "自证 :" D "$T/A"

echo
echo "== 2) 一切正常：不许报故障（否则 diag 就是狼来了） =="
mk_good "$T/B"
S "$T/B"
run_has "没发现已知故障" 0 "没发现已知故障" D "$T/B"
X "$T/B"

echo
echo '== 2b) dsh.json 在但进程没了：那是上次留下的旧记录，必须报，不能全绿 =='
mk_good "$T/B2"
run_has "命中 E-L2D-PORT-001" 1 "E-L2D-PORT-001" D "$T/B2"
run_has "明说进程没了" 1 "进程没了" D "$T/B2"

echo
echo "== 3) /dev 不可信 + 端口没报出 = 组合签名 SIG-NOT-ROOTFS =="
mk_good "$T/C"
rm -f "$T/C/rootfs/dev/null"
printf 'not a device\n' >"$T/C/rootfs/dev/null"
printf '{"token":"x"}\n' >"$T/C/run/dsh.json"     # 有 dsh.json 但没有 port
S "$T/C"        # /dev 只在容器跑着时判（审计 #15）
run_has "命中 SIG-NOT-ROOTFS" 1 "SIG-NOT-ROOTFS" D "$T/C"
run_has "结论指向容器而不是 dsh" 1 "不是 dsh 的问题" D "$T/C"
X "$T/C"

echo
echo '== 3b) dev/null 整个不在：要说「不存在」，不能和「类型不对」混为一谈 =='
mk_good "$T/D"
rm -f "$T/D/rootfs/dev/null"
S "$T/D"        # /dev 只在容器跑着时判
run_has "缺文件时明说不存在" 1 "不存在（rootfs 的 /dev 是空的）" D "$T/D"
X "$T/D"

echo '== 3e) 停机时不判 /dev：它是每次启动重建的，磁盘上的普通文件不算故障 =='
mk_good "$T/J"
rm -f "$T/J/rootfs/dev/null"
printf 'not a device\n' >"$T/J/rootfs/dev/null"
rm -f "$T/J/run/dsh.json"      # 没有旧记录，端口那项是「未运行」
_out=$(D "$T/J" 2>&1); _rc=$?
if [ "$_rc" -eq 0 ] && ! has "$_out" "E-L1C-DEV-001" && has "$_out" "dev/null  : - 容器没起"; then
    _ok "停机 + /dev/null 是普通文件：不报 E-L1C-DEV-001，全绿"
else
    _no "停机时误报 /dev" "rc=$_rc: $_out"
fi

echo
echo '== 3c) rootfs 下有壳没登记的挂载（android-bind）：必须报，壳自己挂的那几条不算 =='
mk_good "$T/H"
printf '%s\n' \
    "tmpfs $T/H/rootfs/opt/dsh/node tmpfs ro 0 0" \
    "tmpfs $T/H/rootfs/opt/dsh/current tmpfs ro 0 0" \
    "tmpfs $T/H/rootfs/dev tmpfs rw 0 0" \
    "devpts $T/H/rootfs/dev/pts devpts rw 0 0" \
    "proc $T/H/rootfs/proc proc rw 0 0" \
    "/dev/block/dm-0 $T/H/rootfs/data ext4 rw 0 0" \
    "/dev/block/dm-0 $T/H/rootfs/system ext4 ro 0 0" \
    "/dev/block/dm-0 $T/H/rootfs/sdcard ext4 rw 0 0" >"$T/H/mounts"
_out=$(DSH_ROOT="$T/H" DSH_MOUNTS_FILE="$T/H/mounts" sh "$SVC" diag 2>&1); _rc=$?
# 只看 mounts 那一行证据：命中区会把探针原文打出来，里面本来就有 /opt/dsh/node 这些路径
_line=$(printf '%s\n' "$_out" | grep '^mounts    :')
if [ "$_rc" -eq 1 ] && has "$_out" "E-L1C-MNT-002" && has "$_line" "3 条" \
   && has "$_line" "/rootfs/data" && has "$_line" "/rootfs/system" && has "$_line" "/rootfs/sdcard" \
   && ! has "$_line" "opt/dsh" && ! has "$_line" "rootfs/dev" && ! has "$_line" "rootfs/proc"; then
    _ok "命中 E-L1C-MNT-002，数出 3 条（data / system / sdcard），壳自己的 6 条不算"
else
    _no "壳没登记的挂载" "rc=$_rc: $_out"
fi
# 没有外来挂载时不许报
printf '%s\n' "tmpfs $T/H/rootfs/dev tmpfs rw 0 0" >"$T/H/mounts"
_out=$(DSH_ROOT="$T/H" DSH_MOUNTS_FILE="$T/H/mounts" sh "$SVC" diag 2>&1)
if ! has "$_out" "E-L1C-MNT-002" && has "$_out" "没有壳没登记的挂载"; then
    _ok "只有壳自己的挂载时不报"
else
    _no "误报外来挂载" "$_out"
fi

echo
echo '== 3d) 层只读的判定只问内核：挂载表里同一挂点多行、最后一行是 rw 也不影响结论（2026-12-21）=='
# 旧版按 /proc/mounts 最后一行判，叠层时最后一行不是生效层（真机：17 行，生效层是 ro，判成 rw）。
# 现在 rt_is_ro 用 test -w 问内核；测试里没有真挂载，就用目录权限模拟「只读 / 可写」（非 root 下 555 ≡ 只读）。
mk_good "$T/I"
S "$T/I"        # 有进程在跑，端口那项才是 ✓（否则 rc 被旧记录那项占掉）
mkdir -p "$T/I/rootfs/opt/dsh/current"
if [ "$(id -u)" -eq 0 ]; then
    _ok "（root 下模式位挡不住 root，本节跳过；真机验证见 CHANGELOG）"
else
    printf '%s\n' \
        "/dev/block/dm-0 $T/I/rootfs/opt/dsh/current ext4 rw 0 0" \
        "/dev/block/dm-0 $T/I/rootfs/opt/dsh/current ext4 ro 0 0" \
        "/dev/block/dm-0 $T/I/rootfs/opt/dsh/current ext4 rw 0 0" >"$T/I/mounts"
    chmod 555 "$T/I/rootfs/opt/dsh/current"
    _out=$(DSH_ROOT="$T/I" DSH_MOUNTS_FILE="$T/I/mounts" sh "$SVC" diag 2>&1); _rc=$?
    if [ "$_rc" -eq 0 ] && has "$_out" "current 是 ro"; then
        _ok "目录只读、挂载表三行且最后一行是 rw → 仍判 ro"
    else
        _no "只读层被挂载表的最后一行带偏" "rc=$_rc: $_out"
    fi
    chmod 755 "$T/I/rootfs/opt/dsh/current"
    _out=$(DSH_ROOT="$T/I" DSH_MOUNTS_FILE="$T/I/mounts" sh "$SVC" diag 2>&1); _rc=$?
    if [ "$_rc" -eq 1 ] && has "$_out" "E-L1C-MNT-001" && has "$_out" "current 是 rw"; then
        _ok "目录可写、挂载表最后一行是 ro → 仍判 rw，命中 E-L1C-MNT-001"
    else
        _no "可写层被挂载表的最后一行带偏" "rc=$_rc: $_out"
    fi
fi
X "$T/I"

echo
echo '== 4) 只命中一条、没有签名：必须说「没登记」，不许硬凑结论 =='
mk_good "$T/E"
S "$T/E"        # 先正常起起来（端口那项才是 ✓），再把闸门拧坏
# 把 floor 抬到 installed 之上 → 版本闸门 deny below-floor → 只命中 E-L3S-VER-001。
# 特意不用「删层」造单条：删层正好命中 SIG-MISSING，那是**登记过**的签名，
# 测不出「没登记就别硬凑」这条底线。
printf '{"baked":"0.2.1-rc.4","floor":"0.9.9","container_rootfs":"%s/rootfs"}\n' \
    "$T/E" >"$T/E/manifest.json"
run_has "单条命中仍 exit 1" 1 "E-L3S-VER-001" D "$T/E"
run_has "没有签名就说没登记" 1 "还没登记" D "$T/E"
run_not "不许凭空给签名" 1 "SIG-" D "$T/E"
X "$T/E"

echo
echo '== 4b) tools 层：层装进 base/tools 不等于装进 rootfs（ADR-035），四种状态分开报 =='
mk_tools() { # $1=DSH_ROOT：装一个「层在」的现场（戳与失败记录由调用方决定）
    mkdir -p "$1/base/tools/debs" "$1/rootfs/etc/dsh-chroot"
    printf '{"layer":"tools","version":"1.0.0","sha256":"abc"}\n' >"$1/base/tools/.layer"
    : >"$1/base/tools/packages.json"
    : >"$1/base/tools/install.sh"
}
# (a) 没装层：可选层，证据是 na，不算故障
mk_good "$T/TL"
S "$T/TL"
_out=$(D "$T/TL" 2>&1); _rc=$?
if [ "$_rc" -eq 0 ] && has "$_out" "tools     : - 未装"; then
    _ok "没装 tools 层：证据是 na，不算故障"
else
    _no "没装 tools 层时不对" "rc=$_rc: $_out"
fi
X "$T/TL"
# (b) 层在、rootfs 里的戳与层一致：已装进 rootfs
mk_good "$T/TA"; mk_tools "$T/TA"
printf '1.0.0 abc\n' >"$T/TA/rootfs/etc/dsh-chroot/tools.stamp"
S "$T/TA"
run_has "戳与层一致：已装进 rootfs" 0 "tools     : ✓ 1.0.0（已装进 rootfs）" D "$T/TA"
X "$T/TA"
# (c) 层在、戳不在、没有失败记录：还没起过容器（起容器时才装），na
mk_good "$T/TP"; mk_tools "$T/TP"
S "$T/TP"
run_has "层在、还没装进 rootfs：na，不算故障" 0 "tools     : - 层已就位" D "$T/TP"
X "$T/TP"
# (d) 层在、上次装失败：命中 E-L1C-PKG-001，并带着原因
mk_good "$T/TF"; mk_tools "$T/TF"
printf 'install.sh 失败（看 /x/log/tools.log）\n' >"$T/TF/run/tools.failed"
S "$T/TF"
run_has "上次装失败：命中 E-L1C-PKG-001" 1 "E-L1C-PKG-001" D "$T/TF"
run_has "并带着原因" 1 "层在，但没装进 rootfs：install.sh 失败" D "$T/TF"
X "$T/TF"
# (e) 戳是别的层的（版本或哈希对不上）：不等于「已装」，按没装报
mk_good "$T/TW"; mk_tools "$T/TW"
printf '1.0.0 别的哈希\n' >"$T/TW/rootfs/etc/dsh-chroot/tools.stamp"
S "$T/TW"
run_has "戳里的哈希与层对不上：不算已装" 0 "tools     : - 层已就位" D "$T/TW"
X "$T/TW"

echo
echo "== 5) diag 必须只读：跑完之后现场一个字节都不能变 =="
# 5a) 现场齐的：首跑前后比**内容指纹**。只看目录结构测不出「往 service.log 里添一行」。
#     （旧版这条是「跑两遍比 find」：目录早就建好了、diag 也不写日志，怎么测都过。）
mk_good "$T/F"
S "$T/F"
_fp() { (cd "$1" && find . \( -type f -o -type l \) -exec cksum {} \; 2>/dev/null | sort); }
_before=$(_fp "$T/F")
D "$T/F" >/dev/null 2>&1
_after=$(_fp "$T/F")
if [ "$_before" = "$_after" ]; then
    _ok "首跑前后内容指纹一致（没追加日志、没改文件）"
else
    _no "diag 改动了现场" "$(printf '%s\n---\n%s\n' "$_before" "$_after" | head -n 8)"
fi
X "$T/F"
# 5b) 什么都没装（DSH_ROOT 不存在）：diag 跑完不许把目录树建出来
D "$T/NOPE" >/dev/null 2>&1
if [ ! -e "$T/NOPE" ]; then
    _ok "DSH_ROOT 不存在时，diag 不建任何目录"
else
    _no "diag 建出了目录树" "$(cd "$T/NOPE" && find . | sort | tr '\n' ' ')"
fi

echo
echo "== 6) 公开入口：dsh-ctl diag 应该透传，且不掺 cgroup 搬家噪声 =="
run_has "dsh-ctl diag 透传（SIG-MISSING）" 1 "SIG-MISSING" env DSH_ROOT="$T/A" sh "$CTL" diag
run_not "诊断不该打印 cgroup 搬家" 1 "cgroup" env DSH_ROOT="$T/A" sh "$CTL" diag
# 入口这层也不许留痕：不建 run/ log/、不写 ctl.log
env DSH_ROOT="$T/NOPE2" sh "$CTL" diag >/dev/null 2>&1
if [ ! -e "$T/NOPE2" ]; then
    _ok "dsh-ctl diag 不建目录、不写审计"
else
    _no "dsh-ctl diag 留了痕" "$(cd "$T/NOPE2" && find . | sort | tr '\n' ' ')"
fi

echo
echo '== 7) 表缺失：必须明确说「判不了」（rc=2），而不是静默放过 =='
mkdir -p "$T/G/bin" "$T/G/root"
cp "$SVC" "$T/G/bin/service.sh"
run_has "缺 lib/errors.sh -> rc=2" 2 "no-table" env DSH_ROOT="$T/G/root" sh "$T/G/bin/service.sh" diag
if [ -z "$(ls -A "$T/G/root" 2>/dev/null)" ]; then
    _ok "缺表报错也不留痕（DSH_ROOT 里一个文件都没有）"
else
    _no "缺表报错时建了目录" "$(cd "$T/G/root" && find . | sort | tr '\n' ' ')"
fi

echo
echo '== 8) 临时目录不可用时也要能判读（mksh 的 heredoc 会在 TMPDIR 里建临时文件，建不出来整段变空） =='
_out=$(TMPDIR=/nonexistent-dir-xyz DSH_ROOT="$T/A" sh "$SVC" diag 2>&1); _rc=$?
if [ "$_rc" -eq 1 ] && has "$_out" "SIG-MISSING" && has "$_out" "E-L3S-PAY-001"; then
    _ok "TMPDIR 不可用时命中区照样打得出来"
else
    _no "TMPDIR 不可用时命中区空了" "rc=$_rc: $_out"
fi

echo
echo "== 结论 =="
printf '  通过 %s 条，失败 %s 条\n' "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
    echo "  diag 的判读不可信：先修表或修证据采集，别拿它当结论。"
    exit 1
fi
echo "  diag 按 spec 判读：缺件/组合/无签名/只读/透传/缺表 六种情形都对上了。"
exit 0