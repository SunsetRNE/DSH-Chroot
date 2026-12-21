#!/bin/sh
# tools/test-tools-install.sh —— tools/tools-install.sh 的单测（dash 与 mksh 两端都该过）
#
# 安装脚本在容器里以 root 跑、动 dpkg，不能拿真 rootfs 测。这里把 dpkg / dpkg-deb /
# dpkg-query / apt-get 换成**记账的桩**：桩只把收到的参数写进 $STUB_LOG，再按一张
# 「假装的已装版本表」和几个故障开关回答。测的是脚本自己的逻辑：
#   先收尾 → 再过滤（只有 installed 且版本不低于层里的才跳过，绝不降级）→ 最后 apt 的护栏
#   （索引指到空目录 / 不带 --no-download / --no-install-recommends / --no-remove）
#
# 用法: sh tools/test-tools-install.sh
#   脚本自己依次用 dash 与 mksh 各跑一遍（找不到的跳过；一个都没有才失败）。
#   也可以用 TOOLS_INSTALL_SHELLS="dash mksh /system/bin/sh" 指定。

set -u

HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/tools-install.sh"

PASS=0
FAIL=0
_ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
_no() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }

T=$(mktemp -d "${TMPDIR:-/tmp}/dsh-tools-install.XXXXXX")
trap 'rm -rf "$T"' EXIT INT TERM
ORIG_PATH=$PATH

# ---------- 桩 ----------
STUB="$T/bin"
mkdir -p "$STUB"

cat >"$STUB/dpkg-deb" <<'EOF'
#!/bin/sh
# dpkg-deb -f FILE Package|Version —— 文件名约定 <包>_<版本>_<架构>.deb（测试里的版本不含 epoch）
[ "${1-}" = -f ] || { echo "stub dpkg-deb: 只支持 -f" >&2; exit 2; }
_f=$2; _k=$3
_b=${_f##*/}; _b=${_b%.deb}
_pkg=${_b%%_*}; _rest=${_b#*_}; _ver=${_rest%%_*}
if [ -n "${STUB_BROKEN:-}" ] && [ "$_f" = "$STUB_BROKEN" ]; then exit 1; fi
case $_k in
    Package) printf '%s\n' "$_pkg" ;;
    Version) printf '%s\n' "$_ver" ;;
    *) exit 2 ;;
esac
EOF

cat >"$STUB/dpkg-query" <<'EOF'
#!/bin/sh
# dpkg-query -W -f='${db:Status-Status} ${Version}' PKG
# 已装版本表：每行 "<包> <状态> <版本>"；表里没有 = not-installed（dpkg-query 退出 1、不输出）
[ "${1-}" = -W ] || exit 2
for _a in "$@"; do _pkg=$_a; done
_line=$(grep "^$_pkg " "$STUB_INSTALLED" 2>/dev/null | head -n1)
[ -n "$_line" ] || exit 1
printf '%s %s\n' "${_line#* }" "${_line#* * }"
EOF

cat >"$STUB/dpkg" <<'EOF'
#!/bin/sh
printf 'dpkg %s\n' "$*" >>"$STUB_LOG"
case ${1-} in
    --configure)
        [ -f "$STUB_DPKG_FAIL" ] && { echo "dpkg: 假装状态不干净" >&2; exit 1; }
        exit 0
        ;;
    --compare-versions)
        _a=$2; _op=$3; _b=$4
        _top=$(printf '%s\n%s\n' "$_a" "$_b" | sort -V | tail -n1)
        case $_op in
            ge) [ "$_a" = "$_b" ] || [ "$_top" = "$_a" ] ;;
            gt) [ "$_a" != "$_b" ] && [ "$_top" = "$_a" ] ;;
            lt) [ "$_a" != "$_b" ] && [ "$_top" = "$_b" ] ;;
            le) [ "$_a" = "$_b" ] || [ "$_top" = "$_b" ] ;;
            eq) [ "$_a" = "$_b" ] ;;
            *) exit 2 ;;
        esac
        ;;
    *) exit 2 ;;
esac
EOF

cat >"$STUB/apt-get" <<'EOF'
#!/bin/sh
printf 'apt-get %s\n' "$*" >>"$STUB_LOG"
[ -f "$STUB_APT_FAIL" ] && { echo "E: 假装装不上" >&2; exit 100; }
exit 0
EOF
chmod +x "$STUB/dpkg-deb" "$STUB/dpkg-query" "$STUB/dpkg" "$STUB/apt-get"

export STUB_LOG="$T/log"
export STUB_INSTALLED="$T/installed"
export STUB_DPKG_FAIL="$T/dpkg.fail"
export STUB_APT_FAIL="$T/apt.fail"
STUB_BROKEN=""

# 每个用例一张干净的现场：四个假 .deb（内容无所谓，桩只看文件名）
DEBS="$T/debs"
mk_case() { # $1=已装版本表的内容（可空）
    rm -rf "$DEBS"; mkdir -p "$DEBS"
    for _n in git_2.43.0-1_arm64 curl_8.5.0-2_arm64 perl_5.38.2-3_arm64 libcurl4_8.5.0-2_arm64; do
        printf 'fake deb\n' >"$DEBS/$_n.deb"
    done
    : >"$STUB_LOG"
    rm -f "$STUB_DPKG_FAIL" "$STUB_APT_FAIL"
    rm -rf "$T/lists"
    printf '%s' "$1" >"$STUB_INSTALLED"
}

# 跑一遍安装脚本：$1=解释器；其余参数原样传给脚本
# 空索引目录指到 $T/lists（真机上默认是 /var/cache/dsh-chroot-tools/lists，这里写不了）
run() { _sh=$1; shift; DSH_TOOLS_LISTS="$T/lists" PATH="$STUB:$ORIG_PATH" "$_sh" "$SCRIPT" "$@" 2>&1; }

# apt-get 那一行里带了几个 .deb
apt_debs() { grep '^apt-get ' "$STUB_LOG" 2>/dev/null | tr ' ' '\n' | grep -c '\.deb$'; }
apt_called() { grep -q '^apt-get ' "$STUB_LOG" 2>/dev/null; }
apt_line() { grep '^apt-get ' "$STUB_LOG" 2>/dev/null | head -n1; }

suite() { # $1=解释器的绝对路径 $2=显示用的名字
    _sh=$1; _name=${2:-$1}
    echo
    echo "== $_name：tools-install.sh =="

    # 1) 什么都没装：收尾在前，apt 在后，四个包全带，护栏齐全
    mk_case ""
    _out=$(run "$_sh" "$DEBS"); _rc=$?
    _first=$(head -n1 "$STUB_LOG")
    if [ "$_rc" -eq 0 ] && [ "$_first" = "dpkg --configure -a" ] && [ "$(apt_debs)" -eq 4 ] \
       && printf '%s' "$_out" | grep -q '4 个要装' && printf '%s' "$_out" | grep -q 'tools-install: 完成' \
       && ! printf '%s' "$_out" | grep -Eq 'not found|inaccessible'; then
        _ok "[$_name] 全部没装：先 dpkg --configure -a，再 apt 带 4 个包，rc=0"
    else
        _no "[$_name] 全部没装" "rc=$_rc 首行=$_first debs=$(apt_debs): $_out"
    fi
    _al=$(apt_line)
    # 不带 --no-download：它只认 apt 缓存目录里已有的 .deb，层里的 .deb 在缓存目录外，真装会失败
    # （2026-12-21 真机：Internal Error, Pathname to install is not absolute）。「不联网」靠空索引。
    if ! printf '%s' "$_al" | grep -q -- '--no-download' && printf '%s' "$_al" | grep -q -- '--no-install-recommends' \
       && printf '%s' "$_al" | grep -q -- '--no-remove' && printf '%s' "$_al" | grep -q -- '-o APT::Sandbox::User=root' \
       && printf '%s' "$_al" | grep -q -- '--force-confdef' && printf '%s' "$_al" | grep -q -- '--force-confold'; then
        _ok "[$_name] apt 的护栏齐全（空索引 / 不拉推荐 / 不删包 / 保留现有配置），不带 --no-download"
    else
        _no "[$_name] apt 的护栏不全" "$_al"
    fi
    # 索引必须指到那个空目录：目录里除了 apt 自己要的 partial / auxfiles 什么都不许有
    _left=$(find "$T/lists" -mindepth 1 -maxdepth 1 ! -name partial ! -name auxfiles ! -name lock 2>/dev/null | tr '\n' ' ')
    if printf '%s' "$_al" | grep -q -- "-o Dir::State::lists=$T/lists " \
       && [ -d "$T/lists/partial" ] && [ -d "$T/lists/auxfiles" ] && [ -z "$_left" ] \
       && [ "$(stat -c %a "$T/lists" 2>/dev/null)" = 700 ]; then
        _ok "[$_name] apt 的索引指到空目录（700，只有 partial / auxfiles）"
    else
        _no "[$_name] apt 的索引没指到空目录" "$_al | 目录里还有: $_left"
    fi

    # 2) 已装同版本、已装更新 → 跳过；已装更旧 → 带上（绝不降级）
    mk_case "git installed 2.43.0-1
curl installed 8.6.0-1
perl installed 5.36.0-1
"
    _out=$(run "$_sh" "$DEBS"); _rc=$?
    _al=$(apt_line)
    if [ "$_rc" -eq 0 ] && [ "$(apt_debs)" -eq 2 ] \
       && printf '%s' "$_al" | grep -q 'perl_5.38.2-3_arm64.deb' \
       && printf '%s' "$_al" | grep -q 'libcurl4_8.5.0-2_arm64.deb' \
       && ! printf '%s' "$_al" | grep -q 'git_' && ! printf '%s' "$_al" | grep -q 'curl_' \
       && printf '%s' "$_out" | grep -q '2 个已装且版本不低于层里（跳过），2 个要装'; then
        _ok "[$_name] 同版本 / 更新跳过，更旧带上：只装 perl 与 libcurl4（不降级）"
    else
        _no "[$_name] 过滤不对" "rc=$_rc debs=$(apt_debs): $_al | $_out"
    fi

    # 3) config-files / half-configured / unpacked 不算「已装」：都要带上
    mk_case "git config-files 2.43.0-1
curl half-configured 8.5.0-2
perl unpacked 5.38.2-3
"
    _out=$(run "$_sh" "$DEBS"); _rc=$?
    if [ "$_rc" -eq 0 ] && [ "$(apt_debs)" -eq 4 ]; then
        _ok "[$_name] 被 remove 过（config-files）与装了一半的包不跳过"
    else
        _no "[$_name] 状态不是 installed 的包被跳过了" "rc=$_rc debs=$(apt_debs): $_out"
    fi

    # 4) 四个都已装且不旧：apt 根本不该被调
    mk_case "git installed 2.43.0-1
curl installed 8.5.0-2
perl installed 5.38.2-3
libcurl4 installed 9.0.0-1
"
    _out=$(run "$_sh" "$DEBS"); _rc=$?
    if [ "$_rc" -eq 0 ] && ! apt_called && printf '%s' "$_out" | grep -q '没有要装的包' \
       && [ ! -d "$T/lists" ]; then
        _ok "[$_name] 没有要装的包：不调 apt，不建索引目录，rc=0"
    else
        _no "[$_name] 没有要装的包时调了 apt" "rc=$_rc: $_out"
    fi

    # 5) apt 失败：整体失败，如实带上退出码
    mk_case ""
    : >"$STUB_APT_FAIL"
    _out=$(run "$_sh" "$DEBS"); _rc=$?
    if [ "$_rc" -eq 1 ] && printf '%s' "$_out" | grep -q 'apt-get install 失败（退出码 100）' \
       && ! printf '%s' "$_out" | grep -q 'tools-install: 完成'; then
        _ok "[$_name] apt 失败：rc=1，不报完成"
    else
        _no "[$_name] apt 失败时没失败" "rc=$_rc: $_out"
    fi

    # 6) dpkg 状态不干净：连 apt 都不该调
    mk_case ""
    : >"$STUB_DPKG_FAIL"
    _out=$(run "$_sh" "$DEBS"); _rc=$?
    if [ "$_rc" -eq 1 ] && ! apt_called && printf '%s' "$_out" | grep -q 'dpkg --configure -a 失败'; then
        _ok "[$_name] dpkg --configure -a 失败：rc=1，不调 apt"
    else
        _no "[$_name] dpkg 收尾失败后还去调 apt" "rc=$_rc: $_out"
    fi

    # 7) 层里没有 debs/（或目录在、里面没有 .deb）：rc=2
    mk_case ""
    mkdir -p "$T/empty"
    _out=$(run "$_sh" "$T/nope"); _rc=$?
    _out2=$(run "$_sh" "$T/empty"); _rc2=$?
    if [ "$_rc" -eq 2 ] && [ "$_rc2" -eq 2 ] && ! apt_called; then
        _ok "[$_name] debs 目录不存在 / 里面没有 .deb：rc=2"
    else
        _no "[$_name] debs 目录不对时的退出码" "rc=$_rc rc2=$_rc2: $_out | $_out2"
    fi

    # 8) 容器里缺命令：rc=3，且不去动 dpkg
    mk_case ""
    mkdir -p "$T/bin-noapt"
    for _c in dpkg dpkg-deb dpkg-query; do ln -sf "$STUB/$_c" "$T/bin-noapt/$_c"; done
    # PATH 里只有三个桩：继承的 PATH 不能带（本机 / 烘焙机上真有 apt-get，会被它找到）
    _out=$(PATH="$T/bin-noapt" "$_sh" "$SCRIPT" "$DEBS" 2>&1); _rc=$?
    if [ "$_rc" -eq 3 ] && printf '%s' "$_out" | grep -q '容器里没有 apt-get' && [ ! -s "$STUB_LOG" ]; then
        _ok "[$_name] 缺 apt-get：rc=3，dpkg 一下都没碰"
    else
        _no "[$_name] 缺命令时的行为" "rc=$_rc: $_out"
    fi

    # 9) 某个 .deb 读不出包名：整体失败，不调 apt
    mk_case ""
    STUB_BROKEN="$DEBS/curl_8.5.0-2_arm64.deb"
    export STUB_BROKEN
    _out=$(run "$_sh" "$DEBS"); _rc=$?
    STUB_BROKEN=""; export STUB_BROKEN
    if [ "$_rc" -eq 1 ] && ! apt_called && printf '%s' "$_out" | grep -q '读不了'; then
        _ok "[$_name] 有 .deb 读不出包名：rc=1，不调 apt"
    else
        _no "[$_name] 坏 .deb 没拦住" "rc=$_rc: $_out"
    fi

    # 10) 不传参数：默认 /opt/dsh/tools/debs（这里不存在 → rc=2）
    mk_case ""
    _out=$(run "$_sh"); _rc=$?
    if [ "$_rc" -eq 2 ] && printf '%s' "$_out" | grep -q '/opt/dsh/tools/debs'; then
        _ok "[$_name] 不传参数时用默认的 /opt/dsh/tools/debs"
    else
        _no "[$_name] 默认 debs 目录不对" "rc=$_rc: $_out"
    fi

    # 11) 空索引目录建不出来（这里：路径穿过一个普通文件）：整体失败，不调 apt
    mk_case ""
    : >"$T/not-a-dir"
    _out=$(DSH_TOOLS_LISTS="$T/not-a-dir/lists" PATH="$STUB:$ORIG_PATH" "$_sh" "$SCRIPT" "$DEBS" 2>&1); _rc=$?
    if [ "$_rc" -eq 1 ] && ! apt_called && printf '%s' "$_out" | grep -q "建不了 $T/not-a-dir/lists"; then
        _ok "[$_name] 索引目录建不出来：rc=1，不调 apt"
    else
        _no "[$_name] 索引目录建不出来时的行为" "rc=$_rc: $_out"
    fi

    # 12) 索引目录不是空的（有人往里放了索引）：「不联网」的前提没了，整体失败，不调 apt
    mk_case ""
    mkdir -p "$T/lists/partial" "$T/lists/auxfiles"
    : >"$T/lists/ubuntu_dists_noble_Packages"
    _out=$(run "$_sh" "$DEBS"); _rc=$?
    if [ "$_rc" -eq 1 ] && ! apt_called \
       && printf '%s' "$_out" | grep -q "不是空的（有 ubuntu_dists_noble_Packages）"; then
        _ok "[$_name] 索引目录里有东西：rc=1，不调 apt"
    else
        _no "[$_name] 索引目录里有东西时的行为" "rc=$_rc: $_out"
    fi
    # 13) 索引目录里只有 apt 自己会放的三样（lock / partial / auxfiles）：照常装
    mk_case ""
    mkdir -p "$T/lists/partial" "$T/lists/auxfiles"
    : >"$T/lists/lock"
    _out=$(run "$_sh" "$DEBS"); _rc=$?
    if [ "$_rc" -eq 0 ] && [ "$(apt_debs)" -eq 4 ]; then
        _ok "[$_name] 索引目录里只有 lock / partial / auxfiles：照常装"
    else
        _no "[$_name] 索引目录里有 lock 时没装成" "rc=$_rc debs=$(apt_debs): $_out"
    fi
}

SHELLS=${TOOLS_INSTALL_SHELLS:-dash mksh}
_ran=0
for _s in $SHELLS; do
    if _abs=$(command -v "$_s" 2>/dev/null) && [ -n "$_abs" ]; then
        suite "$_abs" "$_s"          # 绝对路径：有的用例要把 PATH 收得只剩桩，解释器自己也得找得到
        _ran=$((_ran + 1))
    else
        echo "  （跳过 $_s：找不到）"
    fi
done

echo
if [ "$_ran" -eq 0 ]; then
    echo "  一个解释器都没找到（要 dash 或 mksh）"
    exit 1
fi
printf '结果: %d 通过 / %d 失败（%d 个解释器）\n' "$PASS" "$FAIL" "$_ran"
[ "$FAIL" -eq 0 ]
