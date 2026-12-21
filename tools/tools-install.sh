#!/bin/sh
# tools/tools-install.sh —— tools 层的安装脚本：在**容器里**以 root 跑（ADR-035）。
#
# 由 service.sh 的 rt_tools_apply 调（起容器时、挂载完成之后、起 DSH 之前）：
#     chroot <rootfs> /usr/bin/env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
#         DEBIAN_FRONTEND=noninteractive /bin/sh /opt/dsh/tools/install.sh
#
# 做什么：把层里的 .deb（Ubuntu 24.04 arm64；apt --no-install-recommends 解出的依赖闭包）装进 rootfs。
# 三步，任何一步失败都整体失败：
#   1. dpkg --configure -a   上次被打断的收尾（dpkg 干净时什么都不做）
#   2. 过滤                 rootfs 里已装、且版本不低于层里的包不带 —— 绝不降级
#   3. apt-get install       索引指到空目录（没有任何能联网的索引；缺一个依赖就整体不装）·
#                            --no-remove（不删任何包）
#
# 退出码：0 成功（含「没有要装的包」）· 1 dpkg / apt 失败 · 2 层里没有 debs/ · 3 容器里缺命令
# 幂等：同一个层再跑一次，没有要装的包，直接 0。
# 不做的：不卸载任何包；不碰 /usr/lib/python3.12/EXTERNALLY-MANAGED（PEP 668 保持原样）；不联网。
#
# 环境变量 DSH_TOOLS_LISTS：第 3 步那个空索引目录的位置（默认 /var/cache/dsh-chroot-tools/lists）。
# 壳用 env -i 调本脚本，不传它；单测用它在临时目录里跑。

set -u

DEBS_DIR=${1:-/opt/dsh/tools/debs}

# 输出只用 echo：dash 与 mksh 的 echo 都是内建，mksh 的 printf 却是外部命令（PATH 收窄时找不到）
die() { # $1=原因 $2=退出码
    echo "tools-install: $1" >&2
    exit "${2:-1}"
}

[ -d "$DEBS_DIR" ] || die "层里没有 $DEBS_DIR" 2
for _c in dpkg dpkg-deb dpkg-query apt-get; do
    command -v "$_c" >/dev/null 2>&1 || die "容器里没有 $_c（这不是 Ubuntu rootfs？）" 3
done

# 1) 上次被打断的收尾
dpkg --configure -a || die "dpkg --configure -a 失败（dpkg 状态不干净，先在容器里修好）"

# 2) 过滤：只带「没装的 / 装得比层里旧的 / 装了一半的」
#    dpkg-query 一次给出状态与版本：只有 installed 才算「已装」。
#    config-files（被 apt remove 过、只剩配置）要重装；half-* / unpacked 交给 apt 收拾。
set --
_skipped=0
_total=0
for _f in "$DEBS_DIR"/*.deb; do
    [ -f "$_f" ] || die "$DEBS_DIR 里没有 .deb" 2
    _total=$((_total + 1))
    _p=$(dpkg-deb -f "$_f" Package) || die "读不了 $_f 的包名"
    _v=$(dpkg-deb -f "$_f" Version) || die "读不了 $_f 的版本"
    _st=$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$_p" 2>/dev/null) || _st=""
    case $_st in
        "installed "*)
            _iv=${_st#installed }
            if dpkg --compare-versions "$_iv" ge "$_v"; then
                _skipped=$((_skipped + 1))
                continue
            fi
            ;;
    esac
    set -- "$@" "$_f"
done
echo "tools-install: 层里 $_total 个包；$_skipped 个已装且版本不低于层里（跳过），$# 个要装"
[ "$#" -gt 0 ] || { echo "tools-install: 没有要装的包"; exit 0; }

# 3) 装。-y 之外的四条护栏：
#    索引指到空目录      apt 只看得见 dpkg 状态 + 层里的 .deb（为什么，见下）
#    --no-install-recommends  层是按「不要推荐」解出来的，别在这一步把推荐拉进来
#    --no-remove          哪一步要删包就失败，不替用户删 rootfs 里的东西
#    confdef / confold     配置文件有冲突时保留现有的
#
#    为什么要把索引指到空目录：apt 挑下载源时，签名过的仓库索引优先，命令行给的本地 .deb
#    （local-deb，没签名）排在后面。同一个版本两边都有时它会去仓库取（2026-12-21 真机干跑撞到
#    的：带 --no-download 报「Unable to fetch some archives」，不带则悄悄联网装了仓库里的同名
#    文件）。索引指空后每个包只剩 local-deb 一个来源：装的一定是层里钉死的文件，也没有任何能
#    联网的索引 —— 「不联网」靠的就是这个空索引，下面那几行保证它真的是空的。闭包是按这个
#    rootfs 解出来的，真缺依赖时 apt 在动手之前就整体失败。
#
#    为什么不用 --no-download：它只认 apt 缓存目录（/var/cache/apt/archives）里已有的 .deb。
#    层里的 .deb 在 /opt/dsh/tools/debs，apt 在装之前会把待取项全清掉，到真装时按缓存里的
#    名字重新排，路径成了相对名 —— 2026-12-21 真装时报「Internal Error, Pathname to install
#    is not absolute」（一个包都没装上）。模拟（-s）不跑取包这一步，所以干跑没发现。
LISTS_DIR=${DSH_TOOLS_LISTS:-/var/cache/dsh-chroot-tools/lists}
mkdir -p "$LISTS_DIR/partial" "$LISTS_DIR/auxfiles" || die "建不了 $LISTS_DIR"
chmod 700 "$LISTS_DIR" || die "改不了 $LISTS_DIR 的权限"
for _e in "$LISTS_DIR"/* "$LISTS_DIR"/.[!.]*; do
    [ -e "$_e" ] || continue
    case ${_e##*/} in
        lock | partial | auxfiles) ;;
        *) die "$LISTS_DIR 不是空的（有 ${_e##*/}），不装" ;;
    esac
done
DEBIAN_FRONTEND=noninteractive apt-get install -y \
    --no-install-recommends --no-remove \
    -o Dir::State::lists="$LISTS_DIR" \
    -o APT::Sandbox::User=root \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    "$@" || die "apt-get install 失败（退出码 $?）"
echo "tools-install: 完成"
