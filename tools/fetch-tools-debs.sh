#!/bin/sh
# tools/fetch-tools-debs.sh —— 取 tools 层的 .deb（ADR-035）。
#
# 在 **Ubuntu 24.04（noble）arm64** 环境里以 root 跑：容器里（chroot <rootfs> sh fetch-tools-debs.sh <目录>）
# 或烘焙机上。只下载、不安装（--download-only）。
#
# 用法: sh tools/fetch-tools-debs.sh <输出目录>
#   <输出目录>/debs/*.deb       下载到的包（文件名是 apt 的：版本里的 : 写成 %3a）
#   <输出目录>/expected.txt     每个包在索引里的 URI / 大小 / SHA256（build-tools.py --expected 拿它对账）
#   <输出目录>/print-uris.txt   apt 原样的输出（留档）
#   <输出目录>/work/            apt 的 lists 与 archives（用完可以删）
#
#   sh tools/fetch-tools-debs.sh --selftest   只验「apt 文件名 ↔ 索引 Filename」的对账函数（不要 apt、不要 root）
#
# apt 的 lists 与 archives 都指到 <输出目录>/work 下：不碰系统的那两份（容器里跑时 rootfs 的
# /var/lib/apt/lists 保持原样）。dpkg 的状态照常用系统的 —— 解析依赖要看 rootfs 里已装了什么。
#
# 版本不钉死：取的是「跑这一刻」源里的版本；钉死靠 build-tools.py 写进 packages.json 的版本 + sha256。
# 之后：python3 tools/build-tools.py --debs <输出目录>/debs --expected <输出目录>/expected.txt --version 1.0.0

set -eu

# apt 放进 archives 的文件名里，版本带 epoch 时写成 `1%3a5.45-3build1`；索引里的 Filename 不带
# epoch（pool 里的文件是 libmagic-mgc_5.45-3build1_arm64.deb）。对账时把 apt 文件名里的 epoch 去掉。
no_epoch_name() {
    _n=$(printf '%s' "${1##*/}" | sed 's/%3a/:/g')
    _t=${_n#*_}
    _v=${_t%_*}
    case $_v in *:*) _v=${_v#*:} ;; esac
    echo "${_n%%_*}_${_v}_${_n##*_}"
}

# 一行 --print-uris：'URI' 文件名 大小 MD5Sum:…。结果放进 _uri / _file / _size / _md5；
# 不是 URI 行（apt 的说明文字）时返回 1。
# 注意 URI 要用 `%`（最短后缀）切：行里有两对引号，`%%` 会从第一个引号切起，URI 就没了。
parse_uri_line() {
    case $1 in \'*) ;; *) return 1 ;; esac
    _uri=${1%\'*}; _uri=${_uri#\'}
    _rest=${1#*\' }
    _file=${_rest%% *}; _rest=${_rest#* }
    _size=${_rest%% *}
    _md5=${_rest#* }
}

# --selftest：只验上面两个解析函数，不需要 apt、不需要 root（CI 里也跑）。
if [ "${1:-}" = "--selftest" ]; then
    _bad=0
    _want() { [ "$1" = "$2" ] || { echo "自测失败: $3 应为 $2，实得 $1" >&2; _bad=1; }; }
    for _pair in \
        'libmagic-mgc_1%3a5.45-3build1_arm64.deb libmagic-mgc_5.45-3build1_arm64.deb' \
        'git_1%3a2.43.0-1ubuntu7.5_arm64.deb git_2.43.0-1ubuntu7.5_arm64.deb' \
        'curl_8.5.0-2ubuntu10.17_arm64.deb curl_8.5.0-2ubuntu10.17_arm64.deb' \
        'liberror-perl_0.17029-2_all.deb liberror-perl_0.17029-2_all.deb'; do
        # shellcheck disable=SC2086  # 故意拆成「apt 文件名 索引文件名」两个词
        set -- $_pair
        _want "$(no_epoch_name "$1")" "$2" "no_epoch_name $1"
    done
    parse_uri_line "'http://ports.ubuntu.com/ubuntu-ports/pool/main/x/xz-utils/liblzma5_5.6.1%2breally5.4.5-1ubuntu0.4_arm64.deb' liblzma5_5.6.1+really5.4.5-1ubuntu0.4_arm64.deb 126254 MD5Sum:5f6eeb9cbe7fecb245e950a688426967" \
        || { echo "自测失败: URI 行没被认出来" >&2; _bad=1; }
    _want "$_uri" 'http://ports.ubuntu.com/ubuntu-ports/pool/main/x/xz-utils/liblzma5_5.6.1%2breally5.4.5-1ubuntu0.4_arm64.deb' "URI"
    _want "$_file" 'liblzma5_5.6.1+really5.4.5-1ubuntu0.4_arm64.deb' "文件名"
    _want "$_size" '126254' "大小"
    _want "$_md5" 'MD5Sum:5f6eeb9cbe7fecb245e950a688426967' "MD5"
    parse_uri_line "Reading package lists..." \
        && { echo "自测失败: 说明文字被当成了 URI 行" >&2; _bad=1; }
    [ "$_bad" = 0 ] && echo "自测通过：URI 行解析（5 项）+ apt 文件名对账（4 例，含 epoch 与 all 架构）"
    exit "$_bad"
fi

PKGS="git curl openssh-client python3-pip python3-venv adb unzip zip xz-utils jq file"
OUT=${1:?用法: fetch-tools-debs.sh <输出目录>}

[ "$(uname -m)" = aarch64 ] || { echo "fetch-tools-debs: 要 arm64（当前 $(uname -m)）" >&2; exit 2; }
[ -r /etc/os-release ] || { echo "fetch-tools-debs: 没有 /etc/os-release" >&2; exit 2; }
# shellcheck disable=SC1091
. /etc/os-release
[ "${ID:-}" = ubuntu ] && [ "${VERSION_CODENAME:-}" = noble ] \
    || { echo "fetch-tools-debs: 要 Ubuntu 24.04（noble），当前 ${ID:-?}/${VERSION_CODENAME:-?}" >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo "fetch-tools-debs: 要 root（apt 要写它的 lists / archives）" >&2; exit 2; }
for _c in apt-get apt-cache dpkg sed; do
    command -v "$_c" >/dev/null 2>&1 || { echo "fetch-tools-debs: 缺命令 $_c" >&2; exit 2; }
done

mkdir -p "$OUT/debs" "$OUT/work/lists/partial" "$OUT/work/lists/auxfiles" "$OUT/work/archives/partial" \
    "$OUT/work/archives-uris/partial"
APT="-o Dir::State::lists=$OUT/work/lists -o Dir::Cache::archives=$OUT/work/archives -o APT::Sandbox::User=root"
# 列 URI 时另指一个空的 archives：archives 里已有同名文件时 apt 算「不用取」，--print-uris 一行都不打
# （重跑 / 增量烘焙时必现）。解析用的是同一份索引，要取的包集合不变。
APT_URIS="-o Dir::State::lists=$OUT/work/lists -o Dir::Cache::archives=$OUT/work/archives-uris -o APT::Sandbox::User=root"
export DEBIAN_FRONTEND=noninteractive

# debs/ 只放这一轮取到的包（上一次留下的先清掉，免得混入已经不取了的旧包）
rm -f "$OUT"/debs/*.deb

# 1) 更新索引（只更新 $OUT/work/lists 这一份）
# shellcheck disable=SC2086
apt-get $APT update

# 2) 解析依赖、列出要取的包（不下载）。两次解析用的是同一份索引，结果必然一致。
# shellcheck disable=SC2086
apt-get $APT_URIS install -y --print-uris --no-install-recommends $PKGS >"$OUT/print-uris.txt"

# 3) 下载
# shellcheck disable=SC2086
apt-get $APT install -y --download-only --no-install-recommends $PKGS

# 4) 收拢 + 写 expected：每行 'URI' 文件名 大小 MD5Sum:… SHA256:…
#    apt 2.7 的 --print-uris 只带 MD5Sum；SHA256 从同一份索引里取（apt-cache show <包>=<版本>），
#    顺带核对索引里的文件名与大小 —— 三者对不上就停。
: >"$OUT/expected.txt"
_n=0
while IFS= read -r _line; do
    parse_uri_line "$_line" || continue
    _base=${_file%.deb}
    _pkg=${_base%%_*}
    _tail=${_base#*_}; _ver=${_tail%_*}
    _ver=$(printf '%s' "$_ver" | sed 's/%3a/:/g')
    # shellcheck disable=SC2086
    _show=$(apt-cache $APT show "$_pkg=$_ver" 2>/dev/null) || _show=""
    _sha=$(printf '%s\n' "$_show" | sed -n 's/^SHA256: //p' | head -n1)
    _fn=$(printf '%s\n' "$_show" | sed -n 's/^Filename: //p' | head -n1)
    _fs=$(printf '%s\n' "$_show" | sed -n 's/^Size: //p' | head -n1)
    [ -n "$_sha" ] || { echo "fetch-tools-debs: 索引里没有 $_pkg=$_ver 的 SHA256" >&2; exit 1; }
    [ "$(no_epoch_name "$_file")" = "${_fn##*/}" ] \
        || { echo "fetch-tools-debs: $_pkg=$_ver 的索引文件名对不上（索引 $_fn · apt $_file）" >&2; exit 1; }
    [ "$_fs" = "$_size" ] \
        || { echo "fetch-tools-debs: $_file 的大小对不上（索引 $_fs · apt $_size）" >&2; exit 1; }
    printf "'%s' %s %s %s SHA256:%s\n" "$_uri" "$_file" "$_size" "$_md5" "$_sha" >>"$OUT/expected.txt"
    # 只收拢索引里点名的这些文件（archives 里可能还有以前取、现在不取了的旧包）
    [ -f "$OUT/work/archives/$_file" ] \
        || { echo "fetch-tools-debs: archives 里没有 $_file（下载没成功？）" >&2; exit 1; }
    cp -f "$OUT/work/archives/$_file" "$OUT/debs/$_file"
    _n=$((_n + 1))
done <"$OUT/print-uris.txt"
[ "$_n" -gt 0 ] || { echo "fetch-tools-debs: 索引里没有要取的包（$PKGS 都已装？）" >&2; exit 1; }

_got=0
for _f in "$OUT"/debs/*.deb; do
    [ -f "$_f" ] && _got=$((_got + 1))
done
[ "$_got" -eq "$_n" ] || { echo "fetch-tools-debs: 目录里有 $_got 个 .deb，索引里是 $_n 个" >&2; exit 1; }

echo "fetch-tools-debs: $_n 个包 → $OUT/debs；索引里的期望哈希 → $OUT/expected.txt"
