# payload 规范（两层 + 可选 ssh / bridge / tools 层）

> 模块 zip 装壳（< 1 MB），payload 装"真正的大件"。**payload 分两层**（2026-10-18 裁决）：
> Node 层不随 DSH 版本变，DSH 层每个 `baked` 一份 —— 换 DSH 时 Node 层**复用、不重装**（版本与内容哈希都对得上才复用）。
> 2026-12-17 起多两个**可选**的第三层：`ssh`（[ADR-033](./decisions.md)；inbox 里没有它，bootstrap 照常成功、sshd 不起）与
> `bridge`（[ADR-034](./decisions.md)；inbox 里没有它，桥接不可用，DSH 照常）。
> 2026-12-21 起再多一个**可选**层：`tools`（[ADR-035](./decisions.md)；Ubuntu 24.04 arm64 的 .deb 包，起容器时装进 rootfs；
> inbox 里没有它，容器里就是没有 git / curl / pip 这些，DSH 照常）。

---

## 1. 两层与落点

| 层 | 内容 | 落点 | 何时变 |
|---|---|---|---|
| **node** | node + npm + pnpm | `base/node/` | 换 Node 版本时 |
| **dsh** | `@deepseek-ai/dsh` 完整树 + `bin/` wrapper | `base/dsh-<baked>/` | 每次换 DSH 基线 |
| **ssh**（可选） | dropbear / dropbearkey / sftp-server + 两个 libtom* | `base/ssh/` | 换 dropbear 版本时 |
| **bridge**（可选） | 桥接代码 `dsh-bridge` + `lib/*.mjs` + `node_modules/{dsh-client-store, zustand, immer}` | `base/bridge/` | 改桥接或换这三个 npm 包时 |
| **tools**（可选） | `debs/*.deb`（git / ssh / curl / pip / adb + unzip / zip / xz / jq / file 及依赖闭包）+ `packages.json` + `install.sh` | `base/tools/`（ro 挂容器 `/opt/dsh/tools`；**起容器时装进 rootfs**） | 换工具集，或按当时的源重烘依赖 |

`active` 只指向 **DSH 层名**（= `baked`）；Node 版本与 tarball 的 sha256 记录在 `base/node/.layer` 里，由 bootstrap 判定是否复用（两者都与 inbox 的 tarball 相同才复用）。

## 2. 产物：每层两件套（两层共 4 个文件；装了 ssh 层再多 2 个）

```
node-<ver>.tar.gz      + node.json
dsh-<baked>.tar.gz     + dsh.json
ssh-<ver>.tar.gz       + ssh.json        # 可选（ADR-033）
bridge-<ver>.tar.gz    + bridge.json     # 可选（ADR-034）
tools-<ver>.tar.gz     + tools.json      # 可选（ADR-035）
```

| 文件 | 内容 | 谁读 |
|---|---|---|
| 归档内 `node.meta.json` / `dsh.meta.json` / `ssh.meta.json` / `tools.meta.json` | 自描述元数据（**无 sha256**） | 解包后与旁挂清单对账 |
| 归档外 `node.json` / `dsh.json` / `ssh.json` / `tools.json` | meta + `sha256` + `size` | `service.sh bootstrap` 先校验再解包 |

为什么分开：**sha256 不能写进被它哈希的归档里**（自指）。

## 3. 清单字段（schema 1）

**node.json**

| 字段 | 例 | 说明 |
|---|---|---|
| `schema` | `1` | 不认识就拒绝 |
| `layer` | `node` | 层种类 |
| `version` | `24.21.0` | 精确版本（不写范围） |
| `pnpm` | `11.28.5` | 同上 |
| `sha256` / `size` | … | 仅旁挂清单有 |

**dsh.json**

| 字段 | 例 | 说明 |
|---|---|---|
| `schema` | `1` | |
| `layer` | `dsh` | |
| `baked` | `0.2.0-rc.2` | 必须与 `manifest.baked` 一致（两者都取自烘焙台账最后一条） |
| `distro` | `{ubuntu,noble,24.04,glibc}` | 层是按哪个发行版烘焙的 |
| `sha256` / `size` | … | 仅旁挂清单有 |

**ssh.json / bridge.json / tools.json**（可选层；字段相同）

| 字段 | 例 | 说明 |
|---|---|---|
| `schema` | `1` | 不认识就拒绝 |
| `layer` | `ssh` | |
| `version` | `1.0.0` | 这一层自己的版本（与层里各上游包的版本无关） |
| `distro` | `{ubuntu,noble,24.04,glibc}` | 二进制取自哪个发行版 |
| `components` | `{"dropbear-bin":"2022.83-4", …}` | 可选：层里各上游包的版本（烘焙报告里也有） |
| `sha256` / `size` | … | 仅旁挂清单有 |

> `manifest.layers` 的**两行**正好对应 node / dsh 两个 tarball 的 sha256：
> `"base/node"` → `node-<ver>.tar.gz`，`"base/dsh-<baked>"` → `dsh-<baked>.tar.gz`。
> 装了 ssh 层就多一行 `"base/ssh"` → `ssh-<ver>.tar.gz`；没有这一行时 bootstrap 记一句「跳过 ssh 层的清单比对」并继续（可选层不因为清单缺行而失败）。`base/bridge` / `base/tools` 同理。

## 4. 确定性构建

条目排序 · `uid/gid=0` · `uname/gname` 空 · `mtime` 固定（`SOURCE_DATE_EPOCH`，默认 `1704067200`）· gzip `mtime=0`。
同样输入 → 同一个 sha256。

```bash
python3 tools/build-payload.py --kind node --version 24.21.0 --pnpm 11.28.5 --stage /path/to/node-stage
python3 tools/build-payload.py --kind dsh  --baked 0.2.1-rc.4 --stage /path/to/dsh-stage
python3 tools/build-payload.py --verify build/dsh-0.2.1-rc.4.tar.gz --manifest build/dsh.json
python3 tools/build-payload.py --selftest        # 五层各自：确定性 + 校验 + 篡改检测

# tools 层（ADR-035）：先在 Ubuntu 24.04 arm64 环境里以 root 取包（容器里或烘焙机上，只下载），再打包
sh tools/fetch-tools-debs.sh /path/to/tools-fetch
python3 tools/build-tools.py --debs /path/to/tools-fetch/debs --expected /path/to/tools-fetch/expected.txt --version 1.0.0
python3 tools/build-tools.py --verify build/tools-1.0.0.tar.gz --manifest build/tools.json
python3 tools/build-tools.py --selftest         # 假 .deb：确定性 + 逐包对账 + 篡改检测 + 该拒绝的输入
python3 tools/fetch-tools-debs.sh --selftest    # 只验 URI 行解析与文件名对账（不要 apt、不要 root）
```

2026-12-21 在设备容器里按上面两条命令取的包：64 个（57 个新装 + 7 个升级基础包），`.deb` 共 32.4 MB；
打出的 `tools-1.0.0.tar.gz` 32,353,716 字节，sha256 `e6242f91eb733c3c7d75cbb44442058eaab72e56f03f37ab3f9f697b04599e40`。

**上一版基线（台账 `seq=2`）的实际产物（node 层 2026-10-19 烘；dsh 层 2026-10-28 烘）**：

| 层 | 归档 | 压缩后 | 解压后 | 内容 |
|---|---|---|---|---|
| node | `node-24.21.0.tar.gz` | 60.4 MiB | 227 MiB | Node 官方 tarball + pnpm 11.28.5 |
| dsh | `dsh-0.2.1-rc.4.tar.gz` | 153.7 MiB | 752 MiB | 68,143 条目（干净 `npm i -g` 树 + `bin/dsh` wrapper） |

**当前基线（台账 `seq=5`，2026-12-27 由 `tools/bake.sh` 烘）**：

| 层 | 归档 | 压缩后 | 解压后 | 内容 |
|---|---|---|---|---|
| node | `node-26.15.0.tar.gz` | 65.5 MiB | 243 MiB | 与 `seq=4` 逐字节相同（sha256 `a82dfb83…`） |
| dsh | `dsh-0.3.0-rc.5.tar.gz` | 215.3 MiB | 698.1 MiB | 48,573 条目（665 包的干净 `npm i -g` 树 + `bin/dsh` wrapper） |
| ssh | `ssh-1.0.0.tar.gz` | 635 KiB | — | 与 `seq=4` 逐字节相同（sha256 `3fce2ae0…`） |
| bridge | `bridge-1.0.1.tar.gz` | 251 KiB | — | 与 `seq=4` 逐字节相同（sha256 `2d953e20…`） |

dsh 层做了两次独立 `npm i -g`，48,568 项树清单逐字节相同（aggregate `f76728d7…`），tar 由该树确定性构建；
烘焙机宿主路径冒烟：`dsh --version` = 0.3.0-rc.5、node-pty 起 PTY、sdk 握手 1527 ms（`tools/verify-sdk-protocol.sh`）。

**上一版基线（台账 `seq=4`，2026-12-20 由 `tools/bake.sh` 烘）**：

| 层 | 归档 | 压缩后 | 解压后 | 内容 |
|---|---|---|---|---|
| node | `node-26.15.0.tar.gz` | 65.5 MiB | 243 MiB | 与 `seq=3` 逐字节相同（sha256 `a82dfb83…`） |
| dsh | `dsh-0.3.0-rc.4.tar.gz` | 215.3 MiB | 697.9 MiB | 48,550 条目（665 包的干净 `npm i -g` 树 + `bin/dsh` wrapper） |
| ssh | `ssh-1.0.0.tar.gz` | 635 KiB | — | 与 `seq=3` 逐字节相同（sha256 `3fce2ae0…`） |
| bridge | `bridge-1.0.1.tar.gz` | 251 KiB | — | 与 `seq=3` 逐字节相同（sha256 `2d953e20…`） |

dsh 层做了两次独立 `npm i -g`，48,545 项树清单逐字节相同（aggregate `36298481…`），tar 由该树确定性构建；
烘焙机宿主路径冒烟：`dsh --version` = 0.3.0-rc.4、node-pty 起 PTY、sdk 握手 1404 ms（`tools/verify-sdk-protocol.sh`）。

**上一版基线（台账 `seq=3`，2026-12-16 由 `tools/bake.sh` 烘）**：

| 层 | 归档 | 压缩后 | 解压后 | 内容 |
|---|---|---|---|---|
| node | `node-26.15.0.tar.gz` | 65.5 MiB | 243 MiB | Node 26.15.0 官方 tarball（npm 11.21.3）+ pnpm 11.28.5 + `lib/libatomic.so.1` |
| dsh | `dsh-0.3.0-rc.2.tar.gz` | 215.6 MiB | 738 MiB | 48,487 条目（665 包的干净 `npm i -g` 树 + `bin/dsh` wrapper） |

dsh 层做了两次独立 `npm i -g`，48,482 项树清单逐字节相同（aggregate `16f98ab4…`），tar 由该树确定性构建；

> **同日重烘，dsh 层的哈希变了**（2026-12-16 09:03Z → 15:15Z）：`ws` 8.23.2 → 8.23.3，10:50Z 上游发布的补丁版。
> 树里只有这一个包的 4 个文件不同，48,482 项不变，压缩后 226,067,366 → 226,067,519 字节。烘焙只钉死 dsh 自己的
> 版本与 integrity，传递依赖每次从 registry 现解析，所以同一 `baked` 隔几小时重烘，dsh 层会跟着漂；
> `manifest.layers` 记的始终是最近一次烘焙的产物。

node 层多带一份 `lib/libatomic.so.1`：Node 26 的官方 arm64 二进制依赖它，而 chroot-distro 的精简 rootfs 里没有
（真机 2026-12-16：起容器报「dsh --version = 空」，`log/dsh.log` 里是
`node: libatomic.so.1: cannot open shared object file`）。它取自烘焙机（Ubuntu 24.04，与容器发行版同款）的
`libatomic1` 包，原样放进层里；壳起容器时用 `LD_LIBRARY_PATH=/opt/dsh/node/lib` 指过去。node 二进制本身只要求到
`GLIBCXX_3.4.21` / `GLIBC_2.28`，noble 自带的 libstdc++6 与 glibc 都够，所以只补这一个库。
许可证：GPL-3.0-or-later + GCC Runtime Library Exception 3.1，见 [NOTICE](../NOTICE)。
node 层的 tarball sha256 与 pnpm 的 integrity 都在烘焙脚本里钉死。两层的 sha256 已填回 `manifest.layers`。

> 上一版（`seq=2`）的记录：node 层独立重建两次字节相同；dsh 层同样做了两次独立 `npm i -g`（2026-10-28：rc.4，68,198 项树清单逐字节相同）。

> **2026-10-29 重烘**（同一 `baked`、同一输入、默认 epoch）：两层压缩后尺寸与上表一致（60.43 / 153.7 MiB），
> **sha256 与旧值不同**——差异来自压缩器（zlib 版本）。运行时层哈希校验尚未接线（[module](./module.md)），
> 故不影响启动；真值已按新产物更新，并按 versioning §11 抬到模块 **1.0.4.2**。

两层的 sha256 以 `build/{node,dsh}.json` 与 [manifest.example.json](../baseline/manifest.example.json) 的 `layers` 为准（同一组值，不在这里重复）。

层内必需项：node 层要有 `bin/node`；dsh 层要有 `dsh/package.json`；ssh 层要有 `bin/dropbear`、`bin/dropbearkey`、
`bin/sftp-server`、`lib/libtomcrypt.so.1`、`lib/libtommath.so.1`（壳的 `ssh_ok` 也查这五项）；bridge 层要有 `dsh-bridge`、
`lib/index.mjs`、`lib/dsh-client.mjs`、`lib/ws.mjs`、`node_modules/{@deepseek-ai/dsh-client-store,zustand,immer}/package.json`
（壳的 `bridge_ok` 也查这七项）。缺了构建器直接拒绝。tools 层要有 `packages.json`、`install.sh`、`debs/`
（壳的 `tools_ok` 也查这三项）；`tools/build-tools.py` 还要求十一个包都在、架构是 arm64（或 all）、
每个 .deb 的 sha256 与 `expected.txt`（apt 索引）对得上。

## 5. 校验链（五道）

```
① 旁挂清单 sha256            下载/投递后立刻算（每个层各自校验）
② 归档内 meta 与清单对账      layer / version|baked / pnpm 必须一致
③ Node 层版本与哈希比对      已装层的版本、sha256 都与 inbox 的 tarball 相同 -> 复用，不重装（两层的收益）；同版本不同哈希 -> 重装
④ 解包后层名与 active 指针    切换是 staging + 原子 rename
⑤ 容器内实际 dsh --version 与 baked 对账   ← 防"层与 manifest 说的不是一回事"
```

⑤ 是最容易跳过、也最重要的一道：它验证的不是"文件对不对"，而是"**跑起来的那个东西是不是它**"。

**实现状态（2026-12-16）**：五道全部接线。① 缺旁挂清单直接 exit 30（此前没有清单就完全不校验）；② 归档里没有
`<kind>.meta.json` 或与清单不一致 exit 30；③ 2026-12-17 起连 sha256 一起比（只看版本号时，同版本重烘的 node 层永远换不上）；④ 早已有；⑤ 在 `start` 挂载完成后、起 dsh 之前跑一次容器内
`dsh --version`，与层的 `.layer` 版本不符就 exit 60。`manifest.layers` 的比对也接上了
（`guards.verify_layer_hashes`；值是 `REPLACE_ME` 的开发包跳过并明说）。
可选层（ssh / bridge / tools）走同一条链：inbox 里有 `<层名>-*.tar.gz` 才校验、才比对 `base/<层名>`、才按「版本 + sha256 都相同」复用；
没有就跳过，**已装的层保留**（inbox 里删掉 tarball 不等于卸载）。
inbox 里**只有**可选层（node / dsh 的 tarball 装完就删了）时：已就绪的设备只装可选层，node / dsh 一律不动、bootstrap.json 保持原样
（先校验、后停实例、再装；校验不过时正在跑的容器不受影响）；没就绪的设备仍报 `payload-missing` —— 可选层不能顶替 node / dsh。
可选层换层成功后，旧层（`promote_layer` 挪到 `<层>.old` 的那份）当场清掉：完整自举在收尾由 `prune_layers` 清，
「只有可选层」那条链没有收尾，不清就会一直留在 `base/` 里（真机 2026-12-18：bridge 1.0.0 → 1.0.1 后留下 `bridge.old`）。

## 6. 与现有文件的对应关系

| 位置 | 谁写 | 谁读 |
|---|---|---|
| `baseline/bake-ledger.json` 的最后一条 `baked` | 人（只追加） | 构建器（dsh 层 `baked` 的默认值）、生成器（`manifest.baked` / `baked_seq` / `version` 第 4 位） |
| `build/{node,dsh}-*.tar.gz` + `{node,dsh}.json` | `tools/build-payload.py` | 发布 / 投递 |
| `/data/local/dsh/inbox/` | `dsh-ctl install` 或用户投递 | `service.sh bootstrap` |
| `/data/local/dsh/base/node/` · `base/dsh-<baked>/` | `service.sh bootstrap` | runtime adapter（bind 进容器） |
| `/data/local/dsh/active` | `service.sh bootstrap` | `service.sh start` / `status` |
| `/data/local/dsh/workspace/` | `service.sh start`（`rt_prepare_dirs` 建，0700） | 容器 `/home/workspace`（bind rw）；DSH 的默认工作区落在里面（ADR-031） |
| `/data/local/dsh/base/ssh/` | `service.sh bootstrap`（可选层） | 容器 `/opt/dsh/ssh`（bind ro）；sshd 的二进制与库 |
| `/data/local/dsh/ssh/` | `service.sh start`（`rt_prepare_dirs` 建，0700）· `dsh-ctl ssh authorize` 写 `authorized_keys` | 容器 `/root/.ssh`（bind rw）；`hostkeys/` 由 dropbearkey 生成 |
| `/data/local/dsh/base/bridge/` | `service.sh bootstrap`（可选层） | 容器 `/opt/dsh/bridge`（bind ro）；`/usr/local/bin/dsh-bridge` 符号链接进层里 |
| 容器里的 `/run/dsh-chroot/dsh.json` | `service.sh start`（DSH 就绪后写，0600） | 桥接读它连本机的 DSH web；停容器时撤 |
| `/data/local/dsh/base/tools/` | `service.sh bootstrap`（可选层） | 容器 `/opt/dsh/tools`（bind ro）；起容器时 `install.sh` 从这里读 .deb 装进 rootfs |
| 容器里的 `/etc/dsh-chroot/tools.stamp` | `service.sh start`（装进 rootfs 成功后写） | 壳下次起容器时比对（版本 + sha256），决定要不要重装 |
| `/data/local/dsh/run/tools.failed` · `log/tools.log` | `service.sh start`（装失败时） | `status` / `diag` 报原因；装成功或没装层时删掉 `tools.failed` |

## 7. 空间与失败语义

- 峰值 ≈ **压缩包 + 解压副本**（每层各自算，两层同时存在时 ≈ 2×）；空间不足要**提前**失败。
- 退出码沿用 ADR-013：`30` = 层缺失 / 校验失败 / 空间不足 / 解包失败；`40` = 切换失败；`50` = 版本闸门拒绝启动（ADR-026）。
- 失败时 **`active` 指针保持不动**；Node 层已成功切换而 DSH 层失败时，Node 层保留（下次复用）。

## 8. 基线钉死与仍不包含的东西（2026-10-19）

**已钉死**（取 ADR-011 的上游 pin，不是"容器里顺手装的那个"）：

| 组件 | 值 | 来源 / 校验 |
|---|---|---|
| Node | **26.15.0**（linux-arm64） | 官方 tarball，sha256 `9e5b85bc…fd30af`；0.3.0-rc.2 / 0.3.0-rc.4 / 0.3.0-rc.5 的 `engines` 都要求 `^24.22.3 \|\| >=26.13.1` |
| npm | **11.21.3** | 随 Node 26.15.0 |
| pnpm | **11.28.5** | 不变（npm registry，sha512 `SEVj0wtM…Nng==`） |
| libatomic.so.1 | 随 Ubuntu 24.04 的 `libatomic1`（gcc-14） | 烘焙机 apt 包原样拷进 node 层 `lib/`；Node 26 需要它而精简 rootfs 没有；GPL-3.0-or-later + GCC Runtime Library Exception 3.1（[NOTICE](../NOTICE)） |
| dropbear / dropbearkey | **2022.83-4**（Ubuntu 24.04 arm64 的 `dropbear-bin`） | `pool/universe/d/dropbear/dropbear-bin_2022.83-4_arm64.deb`，sha256 `db7bed0c…9f9f26`；ssh 层 `bin/`（[NOTICE](../NOTICE)） |
| sftp-server | **1:9.6p1-3ubuntu13.20**（`openssh-sftp-server`） | `pool/main/o/openssh/openssh-sftp-server_9.6p1-3ubuntu13.20_arm64.deb`，sha256 `22040890…1d2da`；ssh 层 `bin/` |
| libtomcrypt.so.1 / libtommath.so.1 | **1.18.2+dfsg-7build1** / **1.2.1-2build1** | `pool/universe/libt/libtomcrypt/…`、`pool/main/libt/libtommath/…`，sha256 `2990082a…d94b5` / `614cbc90…65e2757`；ssh 层 `lib/` |

ssh 层四个包的完整 URL + sha256 钉在 `tools/bake.sh` 的 `SSH_DEBS` 表里（下载后 `sha256sum -c` 不过就停）。

bridge 层的三个 npm 包（[NOTICE](../NOTICE)；都是 MIT）：

| 包 | 版本 | sha512（npm registry 的 `dist.integrity`） |
|---|---|---|
| `@deepseek-ai/dsh-client-store` | 0.3.0-rc.2 | `MIS3HAvXRXwQJHGNJFkr/SAHYrltdo6mW97AJkpCFZqlspuV/hKXPcLriCYSfuTNwZNzQaAfCPj8oSUM7NrojA==` |
| `zustand` | 4.5.7 | `CHOUy7mu3lbD6o6LJLfllpjkzhHXSBlX8B9+qPddUsIfeF5S/UZ5q0kmCsnRqT1UHFQZchNFDDzMbQsuesHWlw==` |
| `immer` | 10.2.0 | `d/+XTN3zfODyjr89gM3mPq1WNX2B8pYsu7eORitdwyA2sBubnTl3laYlBk4sXY5FUa5qTZGBDPJICVbvqzjlbw==` |

`dsh-client-store` 是单文件 ESM，运行时 `import` 了 `zustand/vanilla`、`zustand/middleware`、`immer`（它的 devDependencies，「独立消费方自行提供」）；
peer 是 `@deepseek-ai/cordis ~4.2.0`，DSH 层里有。实测只带 zustand 与 immer 就能跑，不需要 `use-sync-external-store`。

开发容器里是 Node 24.19.0 / pnpm 10.34.5（DSHA 自带）—— 那是**验证环境**，不是烘焙值。
`node-pty` 的 `linux-arm64` 预编译在 Node 24.21.0 上已实测可 `pty.spawn`；**Node 26.15.0 上已于 2026-12-16 在烘焙机（arm64 Ubuntu 24.04，宿主路径）实测通过**，真机容器内待复验（docs/baseline.md §6）。

**仍不包含**：

1. **rootfs**：容器根文件系统由 `chroot-distro` 负责，payload 不含 Ubuntu rootfs —— 首次仍需 `chroot-distro download ubuntu`。
   要"刷完即用"得另做一次决定（把 `ubuntu-base` 的 URL + sha256 钉进 bootstrap），不在本版范围内。
