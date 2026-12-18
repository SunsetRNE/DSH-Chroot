#!/bin/sh
# tools/bake.sh —— payload 两层的烘焙脚本（docs/payload.md §4 / §8、vendor/README.md「更新流程」）
#
# 跑在 GitHub Actions 的 ubuntu-24.04-arm 上（.github/workflows/bake.yml）：arm64 + glibc，
# 与容器发行版（Ubuntu 24.04）一致。两层都只用**仓库里钉死的上游**，不碰发行版仓库：
#   node 层：Node 官方 linux-arm64 tarball（sha256 钉死）+ pnpm（registry integrity 钉死）
#            + libatomic.so.1（烘焙机的；Node 26 要它，精简 rootfs 里没有）
#   dsh  层：npm install -g @deepseek-ai/dsh@<baked>，做两次独立安装，树哈希必须相同
#   ssh  层：发行版的包（dropbear-bin / openssh-sftp-server / libtomcrypt1 / libtommath1，
#            URL + sha256 钉死）→ 最小集：三个二进制 + rootfs 里没有的两个库（ADR-033）
#   bridge 层：仓库 bridge/ 的桥接代码 + 三个 npm 包（dsh-client-store / zustand / immer，
#            版本 + sha512 钉死）—— DSH 层里没有它们（ADR-034）
#
# 产出（$BAKE_OUT，默认 build/bake/out）：
#   payload/node-<ver>.tar.gz + node.json · payload/dsh-<baked>.tar.gz + dsh.json
#   payload/ssh-<ver>.tar.gz + ssh.json · payload/bridge-<ver>.tar.gz + bridge.json
#   tree-baseline/{npm-shrinkwrap.json,tree.sha256,SOURCE.json}   ← 回写 vendor/dsh 用
#   smoke/*.log · bake-report.txt
#
# 退出码：0 = 四层烘好且冒烟全过；1 = 有冒烟项没过（产物照样产出，便于诊断）；2 = 前置 / 输入不对
#
# 冒烟跑的是**宿主路径**（不是 chroot）：它只能说明「层在 arm64 glibc 上能跑」，
# 真机容器里的结论以 tools/verify-runtime.sh 与四件复验为准（docs/baseline.md §6）。

set -eu

ROOT=$(cd -- "$(dirname -- "$0")/.." && pwd)
WORK=${BAKE_WORK:-$ROOT/build/bake}
OUT=${BAKE_OUT:-$WORK/out}

# ---- 钉死的上游（docs/payload.md §8）----
NODE_VER=26.15.0
NODE_TARBALL=node-v${NODE_VER}-linux-arm64.tar.xz
NODE_SHA256=9e5b85bcf94d014fa1790a3215f9d72974ad5832fa9f9b9459fa01d415fd30af
PNPM_VER=11.28.5
PNPM_INTEGRITY=sha512-SEVj0wtMKtJ8tIqpT/KzAtvOvI/2vyiBbCWJiG4UbOf3bzVPO8GkOOb16XaMMCqgpvet2CMpA81M+BQmy8FNng==
# npm 11 默认拦装脚本：漏了它，层里的 node-pty / koffi 就是死的，而树哈希照样「自洽」。
ALLOW_SCRIPTS=@deepseek-ai/dsh-subprocess-local,koffi,node-pty,@google/genai,protobufjs
# ssh 层（ADR-033）：包名|版本|pool 路径|sha256。openssh-client 只为它的 copyright（sftp-server 的
# /usr/share/doc/openssh-sftp-server 是指向 openssh-client 的符号链接）。
SSH_VER=1.0.0
SSH_DEB_BASE=http://ports.ubuntu.com/ubuntu-ports
SSH_DEBS="dropbear-bin|2022.83-4|pool/universe/d/dropbear/dropbear-bin_2022.83-4_arm64.deb|db7bed0ccb7e57b5a2010db03ba397c2559dd036a873a5d608c762c2109f9f26
openssh-sftp-server|1:9.6p1-3ubuntu13.20|pool/main/o/openssh/openssh-sftp-server_9.6p1-3ubuntu13.20_arm64.deb|220408901f4b9960702348902ba68d9c9b685866f21af5b45fe1d3532a11d2da
openssh-client|1:9.6p1-3ubuntu13.20|pool/main/o/openssh/openssh-client_9.6p1-3ubuntu13.20_arm64.deb|dd4d13da0e74697b4827073e1f2769ea7ca6031add96220111f2d1d955b06a0d
libtomcrypt1|1.18.2+dfsg-7build1|pool/universe/libt/libtomcrypt/libtomcrypt1_1.18.2+dfsg-7build1_arm64.deb|2990082a7c46e0304d84e062185aacd69e9958a87689203505cce9b66afd94b5
libtommath1|1.2.1-2build1|pool/main/libt/libtommath/libtommath1_1.2.1-2build1_arm64.deb|614cbc9042e5306c0b2868c0a34f1e497e67f45afe19579d64d42ad2e65e2757"
# bridge 层（ADR-034）：DSH 层里没有的真 dsh-client-store 与它运行时 import 的 zustand / immer。
# 名字|版本|sha512（base64，即 npm registry 的 dist.integrity）。实测 zustand/vanilla + zustand/middleware
# + immer 只带 zustand 与 immer 就能跑，不需要 use-sync-external-store。
BRIDGE_VER=1.0.1
BRIDGE_NPM_BASE=https://registry.npmjs.org
BRIDGE_NPMS="@deepseek-ai/dsh-client-store|0.3.0-rc.2|MIS3HAvXRXwQJHGNJFkr/SAHYrltdo6mW97AJkpCFZqlspuV/hKXPcLriCYSfuTNwZNzQaAfCPj8oSUM7NrojA==
zustand|4.5.7|CHOUy7mu3lbD6o6LJLfllpjkzhHXSBlX8B9+qPddUsIfeF5S/UZ5q0kmCsnRqT1UHFQZchNFDDzMbQsuesHWlw==
immer|10.2.0|d/+XTN3zfODyjr89gM3mPq1WNX2B8pYsu7eORitdwyA2sBubnTl3laYlBk4sXY5FUa5qTZGBDPJICVbvqzjlbw=="

SOFT_FAIL=0

step() { printf '\n== %s ==\n' "$*"; }
fail() {
    printf 'bake: %s\n' "$*" >&2
    exit 2
}
soft_fail() {
    printf 'bake: 冒烟未过 —— %s\n' "$*" >&2
    SOFT_FAIL=$((SOFT_FAIL + 1))
}

# ============================================================================
step "0/7 前置检查"
# ============================================================================
[ "$(uname -m)" = aarch64 ] || fail "烘焙机必须是 arm64（当前 $(uname -m)）"
for _cmd in python3 curl tar xz sha256sum cmp diff dpkg-deb install openssl; do
    command -v "$_cmd" >/dev/null 2>&1 || fail "缺命令: $_cmd"
done
[ -n "${BAKE_KEEP:-}" ] || rm -rf "$WORK"
mkdir -p "$WORK/dl" "$WORK/smoke" "$OUT/payload" "$OUT/tree-baseline" "$OUT/smoke"

# baked 取自烘焙台账最后一条（与 gen-version.py / build-payload.py 同一个来源，ADR-025）；
# 顺带核三件事：vendor 的包版本 = baked、钉死的 Node 不低于 NODE_FLOOR、tarball 哈希没变。
BAKED=$(python3 - "$ROOT" "$NODE_VER" <<'PY'
import hashlib
import json
import os
import sys

root, node_ver = sys.argv[1], sys.argv[2]
bakes = json.load(open(os.path.join(root, "baseline", "bake-ledger.json"), encoding="utf-8"))["bakes"]
baked = bakes[-1]["baked"]
src = json.load(open(os.path.join(root, "vendor", "dsh", "SOURCE.json"), encoding="utf-8"))
if src["version"] != baked:
    sys.exit("vendor/dsh/SOURCE.json 的 version(%s) 与烘焙台账最后一条 baked(%s) 不一致" % (src["version"], baked))

floor = None
with open(os.path.join(root, "baseline", "dsh.env"), encoding="utf-8") as fh:
    for line in fh:
        if line.startswith("NODE_FLOOR="):
            floor = line.split("=", 1)[1].strip()
sys.path.insert(0, os.path.join(root, "tools"))
import semver  # noqa: E402

if not floor or not semver.gte(node_ver, floor):
    sys.exit("钉死的 Node %s 低于 NODE_FLOOR %s" % (node_ver, floor))

tarball = os.path.join(root, "vendor", "dsh", "dsh-%s.tgz" % src["version"])
h = hashlib.sha256()
with open(tarball, "rb") as fh:
    for chunk in iter(lambda: fh.read(1 << 20), b""):
        h.update(chunk)
if h.hexdigest() != src["tarball_sha256"]:
    sys.exit("vendor/dsh 的 tarball sha256 与 SOURCE.json 不一致")
print(baked)
PY
) || fail "前置检查未过（见上）"
printf 'baked=%s · node=%s · pnpm=%s\n' "$BAKED" "$NODE_VER" "$PNPM_VER"

# ============================================================================
step "1/7 node 层：官方 tarball + pnpm"
# ============================================================================
NODE_STAGE="$WORK/stage-node"
mkdir -p "$NODE_STAGE"
curl -fsSL --retry 3 --retry-delay 2 -o "$WORK/dl/$NODE_TARBALL" \
    "https://nodejs.org/dist/v${NODE_VER}/${NODE_TARBALL}"
(cd "$WORK/dl" && printf '%s  %s\n' "$NODE_SHA256" "$NODE_TARBALL" | sha256sum -c -) \
    || fail "Node tarball sha256 与钉死值不符"
tar -xJf "$WORK/dl/$NODE_TARBALL" -C "$NODE_STAGE" --strip-components=1

# Node 26 的官方二进制要 libatomic.so.1，chroot-distro 的精简 rootfs 里没有（真机 2026-12-16：
# 起容器报「dsh --version = 空」，容器里 node: libatomic.so.1: cannot open shared object file）。
# 把烘焙机（Ubuntu 24.04，与容器发行版同款）的 libatomic 放进 node 层的 lib/，
# 壳起容器时用 LD_LIBRARY_PATH=/opt/dsh/node/lib 指过去。
# 许可证：GPL-3.0-or-later + GCC Runtime Library Exception 3.1（见 NOTICE）。
ATOMIC_REAL=""
for _atomic_f in /usr/lib/aarch64-linux-gnu/libatomic.so.1.*; do
    [ -f "$_atomic_f" ] && ATOMIC_REAL=$_atomic_f && break
done
[ -n "$ATOMIC_REAL" ] || fail "烘焙机上没有 libatomic.so.1.*（先装 libatomic1）"
cp "$ATOMIC_REAL" "$NODE_STAGE/lib/$(basename "$ATOMIC_REAL")"
ln -sf "$(basename "$ATOMIC_REAL")" "$NODE_STAGE/lib/libatomic.so.1"
[ -e "$NODE_STAGE/lib/libatomic.so.1" ] || fail "libatomic 没放进 node 层"
ATOMIC_PKG=$(dpkg-query -W -f='${Version}' libatomic1 2>/dev/null || echo 未知)
# node 必须真的从层里加载它（LD_LIBRARY_PATH 先于系统默认目录）：让 ld.so 报出解析到的实际文件。
# 2026-12-16 第一次烘焙：这里写的是 PATH 里的 node —— 那时 PATH 还没指向 node 层，用的是烘焙机
# 自带的 node，它不依赖 libatomic，自检落空。必须用 node 层自己的二进制。
_atomic_from=$(LD_TRACE_LOADED_OBJECTS=1 LD_LIBRARY_PATH="$NODE_STAGE/lib" "$NODE_STAGE/bin/node" 2>&1 |
    grep -m1 'libatomic.so.1 =>' || true)
case $_atomic_from in
    *" $NODE_STAGE/lib/"*) ;;
    *) fail "node 没有从 node 层加载 libatomic（实得：${_atomic_from:-空}）" ;;
esac
printf 'libatomic %s（libatomic1 %s）→ node 层 lib/libatomic.so.1\n' "$(basename "$ATOMIC_REAL")" "$ATOMIC_PKG"

PATH="$NODE_STAGE/bin:$PATH"
export PATH
[ "$(node -v)" = "v${NODE_VER}" ] || fail "node -v = $(node -v)，不是 v${NODE_VER}"
NPM_VER=$(npm -v)

_got_integrity=$(npm view "pnpm@${PNPM_VER}" dist.integrity)
[ "$_got_integrity" = "$PNPM_INTEGRITY" ] \
    || fail "pnpm@${PNPM_VER} 的 integrity 与钉死值不符：${_got_integrity}"
npm install -g --prefix "$NODE_STAGE" --no-audit --no-fund "pnpm@${PNPM_VER}"
[ "$(pnpm -v)" = "$PNPM_VER" ] || fail "pnpm -v = $(pnpm -v)，不是 ${PNPM_VER}"
printf 'node %s · npm %s · pnpm %s\n' "$(node -v)" "$NPM_VER" "$(pnpm -v)"

# ============================================================================
step "2/7 dsh 层：全局安装 + 从已装好的树生成锁文件"
# ============================================================================
# 锁文件从**已装好的树**生成（vendor/README.md：不要用 --package-lock-only 重新 resolve，那会漂）。
install_dsh() {
    _prefix="$1"
    rm -rf "$_prefix"
    mkdir -p "$_prefix"
    npm install -g --prefix "$_prefix" --no-audit --no-fund \
        --allow-scripts="$ALLOW_SCRIPTS" "@deepseek-ai/dsh@${BAKED}"
    (cd "$_prefix/lib/node_modules/@deepseek-ai/dsh" && npm shrinkwrap)
    [ -f "$_prefix/lib/node_modules/@deepseek-ai/dsh/npm-shrinkwrap.json" ] \
        || fail "npm shrinkwrap 没有生成锁文件（$_prefix）"
}

install_dsh "$WORK/dsh-a"

# ============================================================================
step "3/7 第二次独立安装 + 树哈希对账"
# ============================================================================
install_dsh "$WORK/dsh-b"
TREE_A="$WORK/dsh-a/lib/node_modules/@deepseek-ai/dsh"
TREE_B="$WORK/dsh-b/lib/node_modules/@deepseek-ai/dsh"

python3 "$ROOT/tools/vendor-check.py" --write-tree "$TREE_A"
cp "$ROOT/vendor/dsh/tree.sha256" "$WORK/tree.a.sha256"
python3 "$ROOT/tools/vendor-check.py" --write-tree "$TREE_B"
if ! cmp -s "$WORK/tree.a.sha256" "$ROOT/vendor/dsh/tree.sha256"; then
    diff "$WORK/tree.a.sha256" "$ROOT/vendor/dsh/tree.sha256" | head -20 >&2 || true
    fail "两次独立安装的树不同 —— 哪一棵都不当基线"
fi
TREE_ENTRIES=$(grep -c -v '^#' "$ROOT/vendor/dsh/tree.sha256")
TREE_AGG=$(tail -n1 "$ROOT/vendor/dsh/tree.sha256" | awk '{print $3}')
printf '两次安装树相同：%s 项 · aggregate %s\n' "$TREE_ENTRIES" "$TREE_AGG"

# ============================================================================
step "4/7 组装 dsh 层（dsh/ + bin/dsh wrapper）"
# ============================================================================
DSH_STAGE="$WORK/stage-dsh"
rm -rf "$DSH_STAGE"
mkdir -p "$DSH_STAGE/bin"
mv "$TREE_B" "$DSH_STAGE/dsh"
cat >"$DSH_STAGE/bin/dsh" <<'WRAP'
#!/bin/sh
# dsh wrapper —— payload 烘焙时由 tools/bake.sh 生成，不要手改。
# 层内布局：bin/dsh（本文件）· dsh/（@deepseek-ai/dsh 的完整安装树）。
# node 不在 dsh 层里：壳把 node 层挂到 /opt/dsh/node 并放进 PATH（service.sh）。
set -eu
here=$(cd -- "$(dirname -- "$0")/.." && pwd)
if command -v node >/dev/null 2>&1; then
    NODE=node
elif [ -x /opt/dsh/node/bin/node ]; then
    NODE=/opt/dsh/node/bin/node
else
    echo "dsh: 找不到 node（PATH 里没有，/opt/dsh/node/bin/node 也不在）" >&2
    exit 127
fi
exec "$NODE" "$here/dsh/lib/bin.js" "$@"
WRAP
chmod 755 "$DSH_STAGE/bin/dsh"

# ============================================================================
step "5/7 冒烟（宿主路径，不是 chroot）"
# ============================================================================
# 任何一项不过都**继续把层打完**（exit 1），这样一次运行既能拿到可诊断的产物，
# 又不会让一个「壳会拒绝的层」悄悄混过去。
mkdir -p "$WORK/home" "$WORK/sdk-cwd"

# 校验链⑤（service.sh）要求：容器内 `dsh --version` 的第一行去掉空格与前导 v 之后，必须等于层版本。
DSH_VER=$("$DSH_STAGE/bin/dsh" --version 2>"$WORK/smoke/dsh-version.err" | head -n1 | tr -d ' \r' || true)
DSH_VER=${DSH_VER#v}
printf 'dsh --version → %s\n' "${DSH_VER:-空}"
if [ "$DSH_VER" = "$BAKED" ]; then
    echo "ok   dsh --version = $BAKED"
else
    soft_fail "dsh --version = ${DSH_VER:-空}，壳的校验链⑤会拒绝这一层（期望 $BAKED）"
fi

PTY_RC=0
HOME="$WORK/home" sh "$ROOT/tools/verify-pty.sh" "$DSH_STAGE/dsh/node_modules" \
    >"$WORK/smoke/pty.log" 2>&1 || PTY_RC=$?
if [ "$PTY_RC" -eq 0 ]; then
    echo "ok   node-pty 起 PTY"
else
    soft_fail "node-pty 起不了 PTY（rc=$PTY_RC，见 smoke/pty.log）"
fi

SDK_RC=0
HOME="$WORK/home" DSH_HOME="$WORK/home/.dsh" \
    DSH_BIN="$DSH_STAGE/bin/dsh" DSH_NODE="$NODE_STAGE/bin/node" DSH_SDK_CWD="$WORK/sdk-cwd" \
    sh "$ROOT/tools/verify-sdk-protocol.sh" >"$WORK/smoke/sdk.log" 2>&1 || SDK_RC=$?
if [ "$SDK_RC" -eq 0 ]; then
    echo "ok   sdk profile 的 stdio JSON-RPC 握手"
else
    soft_fail "sdk profile 握手失败（rc=$SDK_RC，见 smoke/sdk.log）"
fi
cp "$WORK/smoke/"*.log "$OUT/smoke/" 2>/dev/null || true

# ============================================================================
step "5.5/7 ssh 层：发行版的包（URL + sha256 钉死）→ 最小集"
# ============================================================================
SSH_STAGE="$WORK/stage-ssh"
mkdir -p "$SSH_STAGE/bin" "$SSH_STAGE/lib" "$SSH_STAGE/licenses" "$WORK/deb"
printf '%s\n' "$SSH_DEBS" | while IFS='|' read -r _pkg _ver _path _sha; do
    [ -n "$_pkg" ] || continue
    _deb="$WORK/deb/$(basename "$_path")"
    curl -fsSL --retry 3 --retry-delay 2 -o "$_deb" "$SSH_DEB_BASE/$_path" || fail "下载 $_pkg 失败"
    (cd "$WORK/deb" && printf '%s  %s\n' "$_sha" "$(basename "$_path")" | sha256sum -c -) \
        || fail "$_pkg sha256 与钉死值不符"
    dpkg-deb -x "$_deb" "$WORK/deb/x-$_pkg" || fail "解包 $_pkg 失败"
    printf '  %s %s\n' "$_pkg" "$_ver"
done
# --components 要的是 JSON 对象：awk 拼的是不带花括号的成员串，外面补上 {}。
# （2026-12-18 烘焙机首跑：少了花括号，6/7 打 ssh 层时报「--components 不是合法 JSON」。）
# openssh-client 只为它的 copyright 进层，不算层的组件 —— 与手工搭的那一层（ssh.json）一致。
SSH_COMPONENTS=$(printf '{%s}' "$(printf '%s\n' "$SSH_DEBS" | awk -F'|' 'NF == 4 && $1 != "openssh-client" { printf "%s\"%s\":\"%s\"", (n++ ? "," : ""), $1, $2 }')")
# 只拿用得上的：dropbear / dropbearkey / sftp-server 三个二进制，rootfs 里没有的两个库（libtomcrypt /
# libtommath；libc / libz / libcrypt / libgmp 用 rootfs 自己的），四份 copyright。
install -m 755 "$WORK/deb/x-dropbear-bin/usr/sbin/dropbear" "$SSH_STAGE/bin/dropbear"
install -m 755 "$WORK/deb/x-dropbear-bin/usr/bin/dropbearkey" "$SSH_STAGE/bin/dropbearkey"
install -m 755 "$WORK/deb/x-openssh-sftp-server/usr/lib/openssh/sftp-server" "$SSH_STAGE/bin/sftp-server"
install -m 644 "$WORK/deb/x-libtomcrypt1/usr/lib/aarch64-linux-gnu/libtomcrypt.so.1" "$SSH_STAGE/lib/libtomcrypt.so.1"
install -m 644 "$WORK/deb/x-libtommath1/usr/lib/aarch64-linux-gnu/libtommath.so.1" "$SSH_STAGE/lib/libtommath.so.1"
install -m 644 "$WORK/deb/x-dropbear-bin/usr/share/doc/dropbear-bin/copyright" "$SSH_STAGE/licenses/dropbear-bin.copyright"
install -m 644 "$WORK/deb/x-openssh-client/usr/share/doc/openssh-client/copyright" "$SSH_STAGE/licenses/openssh-sftp-server.copyright"
install -m 644 "$WORK/deb/x-libtomcrypt1/usr/share/doc/libtomcrypt1/copyright" "$SSH_STAGE/licenses/libtomcrypt1.copyright"
install -m 644 "$WORK/deb/x-libtommath1/usr/share/doc/libtommath1/copyright" "$SSH_STAGE/licenses/libtommath1.copyright"
# 冒烟（宿主路径）：二进制能加载、版本报得出来；能生成一把 ed25519 主机密钥。
# dropbear -V 把版本打在 stderr（真机实测），两路一起收
SSH_SMOKE_VER=$(LD_LIBRARY_PATH="$SSH_STAGE/lib" "$SSH_STAGE/bin/dropbear" -V 2>&1 | head -n1 || true)
case "$SSH_SMOKE_VER" in
    *Dropbear*) : ;;
    *) soft_fail "ssh 层 dropbear -V 没有版本行（实得：${SSH_SMOKE_VER:-空}）" ;;
esac
if LD_LIBRARY_PATH="$SSH_STAGE/lib" "$SSH_STAGE/bin/dropbearkey" -t ed25519 -f "$WORK/smoke/ssh_host_ed25519" \
    >"$WORK/smoke/ssh-key.log" 2>&1; then
    :
else
    soft_fail "ssh 层 dropbearkey 生成不了主机密钥（看 smoke/ssh-key.log）"
fi

# ============================================================================
step "5.6/7 bridge 层：仓库 bridge/ + 三个 npm 包（版本 + sha512 钉死）"
# ============================================================================
BRIDGE_STAGE="$WORK/stage-bridge"
mkdir -p "$BRIDGE_STAGE/lib" "$WORK/npm"
install -m 755 "$ROOT/bridge/dsh-bridge" "$BRIDGE_STAGE/dsh-bridge"
for _f in "$ROOT"/bridge/lib/*.mjs; do
    install -m 644 "$_f" "$BRIDGE_STAGE/lib/$(basename "$_f")"
done
printf '%s\n' "$BRIDGE_NPMS" | while IFS='|' read -r _name _ver _sha; do
    [ -n "$_name" ] || continue
    _base=${_name##*/}
    _tgz="$WORK/npm/$_base-$_ver.tgz"
    curl -fsSL --retry 3 --retry-delay 2 -o "$_tgz" "$BRIDGE_NPM_BASE/$_name/-/$_base-$_ver.tgz" || fail "下载 $_name@$_ver 失败"
    _got=$(openssl dgst -sha512 -binary "$_tgz" | openssl base64 -A)
    [ "$_got" = "$_sha" ] || fail "$_name@$_ver 的 sha512 与钉死值不符"
    mkdir -p "$BRIDGE_STAGE/node_modules/$_name"
    tar -xzf "$_tgz" -C "$BRIDGE_STAGE/node_modules/$_name" --strip-components=1 || fail "解包 $_name@$_ver 失败"
    printf '  %s %s\n' "$_name" "$_ver"
done
# 同上：补上花括号（--components 要的是 JSON 对象）。
BRIDGE_COMPONENTS=$(printf '{%s}' "$(printf '%s\n' "$BRIDGE_NPMS" | awk -F'|' 'NF == 3 { printf "%s\"%s\":\"%s\"", (n++ ? "," : ""), $1, $2 }')")
# 冒烟（宿主路径）：三个模块过 node --check；真 store 能在 node 层自带的 node 里 import 出两个函数。
for _f in "$BRIDGE_STAGE"/lib/*.mjs; do
    if ! "$NODE_STAGE/bin/node" --check "$_f" 2>"$WORK/smoke/bridge-check.err"; then
        soft_fail "bridge 层 $(basename "$_f") 过不了 node --check（看 smoke/bridge-check.err）"
    fi
done
if (cd "$BRIDGE_STAGE" && "$NODE_STAGE/bin/node" --input-type=module -e "
import { createSnapshotStore, notifySubscribers } from '@deepseek-ai/dsh-client-store'
if (typeof createSnapshotStore !== 'function' || typeof notifySubscribers !== 'function') process.exit(1)
" >"$WORK/smoke/bridge-store.log" 2>&1); then
    :
else
    soft_fail "bridge 层的 dsh-client-store 在 node 层自带的 node 里 import 不了（看 smoke/bridge-store.log）"
fi

# ============================================================================
step "6/7 打四层 payload（确定性 gzip）+ 校验"
# ============================================================================
python3 "$ROOT/tools/build-payload.py" --kind node --version "$NODE_VER" --pnpm "$PNPM_VER" \
    --stage "$NODE_STAGE" --out "$OUT/payload"
python3 "$ROOT/tools/build-payload.py" --verify "$OUT/payload/node-${NODE_VER}.tar.gz" \
    --manifest "$OUT/payload/node.json"
python3 "$ROOT/tools/build-payload.py" --kind dsh --baked "$BAKED" \
    --stage "$DSH_STAGE" --out "$OUT/payload"
python3 "$ROOT/tools/build-payload.py" --verify "$OUT/payload/dsh-${BAKED}.tar.gz" \
    --manifest "$OUT/payload/dsh.json"
python3 "$ROOT/tools/build-payload.py" --kind ssh --version "$SSH_VER" --stage "$SSH_STAGE" \
    --out "$OUT/payload" --components "$SSH_COMPONENTS"
python3 "$ROOT/tools/build-payload.py" --verify "$OUT/payload/ssh-${SSH_VER}.tar.gz" \
    --manifest "$OUT/payload/ssh.json"
python3 "$ROOT/tools/build-payload.py" --kind bridge --version "$BRIDGE_VER" --stage "$BRIDGE_STAGE" \
    --out "$OUT/payload" --components "$BRIDGE_COMPONENTS"
python3 "$ROOT/tools/build-payload.py" --verify "$OUT/payload/bridge-${BRIDGE_VER}.tar.gz" \
    --manifest "$OUT/payload/bridge.json"

# ============================================================================
step "7/7 安装树基准（回写 vendor/dsh 用）+ 报告"
# ============================================================================
cp "$DSH_STAGE/dsh/npm-shrinkwrap.json" "$OUT/tree-baseline/npm-shrinkwrap.json"
cp "$ROOT/vendor/dsh/tree.sha256" "$OUT/tree-baseline/tree.sha256"
python3 - "$ROOT" "$OUT" "$DSH_STAGE" "$NODE_VER" "$NPM_VER" <<'PY'
import hashlib
import json
import os
import subprocess
import sys

root, out, stage, node_ver, npm_ver = sys.argv[1:6]


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


lock = os.path.join(out, "tree-baseline", "npm-shrinkwrap.json")
tree = os.path.join(out, "tree-baseline", "tree.sha256")
lines = open(tree, encoding="utf-8").read().splitlines()
aggregate, entries = lines[-1].split()[-1], len(lines) - 1
size_mib = int(subprocess.check_output(["du", "-sm", os.path.join(stage, "dsh")]).split()[0])

src = json.load(open(os.path.join(root, "vendor", "dsh", "SOURCE.json"), encoding="utf-8"))
src["lockfile_sha256"] = sha256_of(lock)
src["tree_manifest_sha256"] = sha256_of(tree)
src["tree_baseline_version"] = src["version"]
src.pop("tree_pending", None)
src["tree_aggregate"] = aggregate
src["tree_entries"] = entries
src["node_modules_size"] = "%d MiB" % size_mib
src["node"] = node_ver
src["npm"] = npm_ver
src["verified"] = (
    "（%s）两次独立安装（npm %s / Node %s）后按 payload 构建器的权限规则归一，树哈希相同"
    "（aggregate %s…，%s 项）。⚠️ npm 11 默认拦装脚本：漏了 --allow-scripts 就会得到一棵"
    "「node-pty / koffi 的二进制缺失」的树，而树哈希照样「自洽」——所以这一行是复现的必需条件，"
    "不是可选优化。"
) % (src["version"], npm_ver, node_ver, aggregate[:8], format(entries, ","))
with open(os.path.join(out, "tree-baseline", "SOURCE.json"), "w", encoding="utf-8") as fh:
    fh.write(json.dumps(src, ensure_ascii=False, indent=2) + "\n")
PY

NODE_TAR="$OUT/payload/node-${NODE_VER}.tar.gz"
DSH_TAR="$OUT/payload/dsh-${BAKED}.tar.gz"
SSH_TAR="$OUT/payload/ssh-${SSH_VER}.tar.gz"
BRIDGE_TAR="$OUT/payload/bridge-${BRIDGE_VER}.tar.gz"
{
    printf 'date        : %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    printf 'runner      : %s\n' "$(uname -srm)"
    printf 'python      : %s · zlib %s\n' "$(python3 -V 2>&1)" \
        "$(python3 -c 'import zlib; print(zlib.ZLIB_VERSION, zlib.ZLIB_RUNTIME_VERSION)')"
    printf 'node        : %s（tarball sha256 %s）\n' "$NODE_VER" "$NODE_SHA256"
    printf 'npm         : %s\n' "$NPM_VER"
    printf 'pnpm        : %s\n' "$PNPM_VER"
    printf 'libatomic   : %s · sha256 %s · libatomic1 %s\n' "$(basename "$ATOMIC_REAL")" \
        "$(sha256sum "$ATOMIC_REAL" | cut -d' ' -f1)" "$ATOMIC_PKG"
    printf 'baked       : %s\n' "$BAKED"
    printf 'tree        : %s 项 · aggregate %s（两次独立安装相同）\n' "$TREE_ENTRIES" "$TREE_AGG"
    printf 'node layer  : %s 字节 · sha256 %s\n' "$(wc -c <"$NODE_TAR" | tr -d ' ')" "$(sha256sum "$NODE_TAR" | cut -d' ' -f1)"
    printf 'dsh layer   : %s 字节 · sha256 %s\n' "$(wc -c <"$DSH_TAR" | tr -d ' ')" "$(sha256sum "$DSH_TAR" | cut -d' ' -f1)"
    printf 'ssh layer   : %s 字节 · sha256 %s（%s）\n' "$(wc -c <"$SSH_TAR" | tr -d ' ')" "$(sha256sum "$SSH_TAR" | cut -d' ' -f1)" "$SSH_COMPONENTS"
    printf 'ssh smoke   : %s（宿主路径，非 chroot）\n' "${SSH_SMOKE_VER:-空}"
    printf 'bridge layer: %s 字节 · sha256 %s（%s）\n' "$(wc -c <"$BRIDGE_TAR" | tr -d ' ')" "$(sha256sum "$BRIDGE_TAR" | cut -d' ' -f1)" "$BRIDGE_COMPONENTS"
    printf 'smoke       : dsh --version=%s · pty rc=%s · sdk rc=%s（宿主路径，非 chroot）\n' \
        "${DSH_VER:-空}" "$PTY_RC" "$SDK_RC"
} >"$OUT/bake-report.txt"
cat "$OUT/bake-report.txt"

if [ "$SOFT_FAIL" -ne 0 ]; then
    printf '\nbake: 四层已产出，但有 %s 项冒烟未过（见上）\n' "$SOFT_FAIL" >&2
    exit 1
fi
printf '\nbake: 完成\n'
