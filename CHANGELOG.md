# 变更记录

版本号与 `module.prop` 的 `version` 一致（[规范](docs/versioning.md)）。`update.json` 的 `changelog` 指向本文件。

## v1.6.0.5（未发布）

- **基线抬到 DSH 0.3.0-rc.5（台账 `seq=5`）** —— DSH 0.3.0-rc.4 → 0.3.0-rc.5（npm `next` 通道，2026-12-23 发布），floor 跟 baked。`engines` 与 rc.4 相同（`node ^24.22.3 || >=26.13.1`），所以 Node 仍 26.15.0、`NODE_FLOOR` 仍 26.13.1。上游变化：rc.5 优化 pwsh 工具的参数兼容性（执行时可省略 `description`），并优化前台命令超时转入后台时的状态显示。根包与 rc.4 只差 `package.json`（`@deepseek-ai/dsh-*` 全部跟到 rc.5）；安装树里 664 个依赖的包名集合不变，传递依赖有升级（`pi-ai` / `pi-schema` / `pi-telemetry` 1.10.0 → 1.12.0、`lru-cache` 11.6.3 → 11.6.8、`minisearch` 7.2.0 → 7.3.0 等）；上游 `packageManager` 仍是 `pnpm@11.28.5`。见 [docs/baseline.md §6](docs/baseline.md)。
- **payload 四层重烘（`tools/bake.sh`，arm64 烘焙机，2026-12-27）** —— 两次独立安装的树哈希相同（48,568 项，aggregate `f76728d7…`）。`dsh-0.3.0-rc.5.tar.gz` 225,798,336 字节 · sha256 `6086b262…`；node（`a82dfb83…`）/ ssh 1.0.0（`3fce2ae0…`）/ bridge 1.0.1（`2d953e20…`）三层与上一版逐字节相同，设备上已装的不用换。烘焙机宿主路径冒烟：`dsh --version` = 0.3.0-rc.5、node-pty 起 PTY、sdk 握手 1527 ms。安装树基准（`npm-shrinkwrap.json` / `tree.sha256` / `SOURCE.json`）与 `manifest.layers` 已回写真值。见 [docs/payload.md §4](docs/payload.md)。
- **桥接层的 `dsh-client-store` 钉在 0.3.0-rc.2 不动** —— 与 0.3.0-rc.5 的包逐文件相同（只差 `package.json` 的版本号与 cordis 的 peer 范围 `~4.2.0 → ~4.2.1`），所以桥接层不重打；桥接 import 的 DSH 内部模块在 rc.5 的树里都还在（静态核对），真机端到端待复验。
- **门禁** —— 整套 26 步全绿：版本闸门 98 条向量 × 4 个实现、`test-versioning` 36/36、`vendor-check`、`build-module --selftest` 69/69、dash + mksh 双端的 `test-service` 245 条 / `test-diag` 31 条 / `test-dsh-ctl` 11 条 / `verify-gate-device` 98/98 / `test-sdk-protocol` 22 条、`test-json` 605 条、`test-webui` 56 条、payload 构建器自测（五层）、tools 层安装脚本单测（dash + mksh 各 15 条）、tools 层构建器自测、取包脚本自测、桥接单元测试 32 条。
- **真机复验待做** —— 刷入 1.6.0.5 后，设备上现有的 rc.4 层会被版本闸门拒绝（`below-floor`），要投递新的 dsh 层（`dsh-0.3.0-rc.5.tar.gz` + `dsh.json`）再 `dsh-ctl bootstrap --offline`；node / ssh / bridge 三层与上一版逐字节相同，不用换。

## v1.6.0.4（未发布）

- **基础工具层 `tools`（可选的第五层 payload）** —— 用户 2026-12-21 定：容器里缺 `git` / `curl` / `ssh` / `pip` / `adb` 这些干活的工具（`git` 缺失还会让 DSH 的插件管理器装不了 GitHub 插件），模块内置一层 Ubuntu 24.04 arm64 的 .deb 装进 rootfs。层里是 `debs/*.deb`（十一个工具 + 依赖闭包，共 64 个包，32.4 MB）、`packages.json`（每个包的版本 / 架构 / sha256 / 大小）与 `install.sh`；inbox 里放 `tools-<ver>.tar.gz` + `tools.json` 再 `dsh-ctl bootstrap` 才会装，没放就什么都不变。见 [ADR-035](docs/decisions.md)。
- **装进 rootfs 的时机是起容器时** —— 自举只把层装进 `base/tools`（ro 挂到容器 `/opt/dsh/tools`）；挂载完成之后、起 DSH 之前跑一次 `install.sh`：`dpkg --configure -a` → 过滤（rootfs 里已装且版本不低于层里的不带，绝不降级）→ `apt-get install`。幂等靠 rootfs 里的戳 `/etc/dsh-chroot/tools.stamp`（版本 + tarball sha256）。装失败不算 DSH 起不来：记 `run/tools.failed` 与 `log/tools.log`，`status` 的 `tools` 行与 `diag`（`E-L1C-PKG-001`）如实报；rootfs 不是 Ubuntu 24.04（noble）就拒绝。
- **apt 的四条护栏，索引指空是真机逼出来的** —— 索引指到空目录 / `--no-install-recommends` / `--no-remove` / `--force-confdef` + `--force-confold`。为什么索引要指空：apt 挑下载源时签名过的仓库索引优先，命令行给的本地 .deb（`local-deb`）排在后面；同一个版本两边都有时它会去仓库取 —— 带 `--no-download` 直接报「Unable to fetch some archives」，不带则悄悄联网装了仓库里的同名文件。索引指空后每个包只剩 `local-deb` 一个来源：装的一定是层里钉死的文件，也没有任何能联网的索引（装之前还会查这个目录确实是空的）。
- **取包与打包** —— `tools/fetch-tools-debs.sh`（Ubuntu 24.04 arm64、root、只下载；`--selftest` 验 URI 行解析与文件名对账）→ `tools/build-tools.py`（逐包与 apt 索引的 SHA256 对账、确定性打包、篡改检测、十种该拒绝的输入）。真机上跑的时候抓到三处脚本自己的错：epoch 包（`libmagic-mgc 1:5.45`）的 archives 文件名与索引 `Filename` 对不上；archives 里已有同名文件时 `--print-uris` 一行都不打（重跑必现）；URI 解析的前缀裁剪写成了 `%%`（该是 `%`），`expected.txt` 里的 URI 全空。三处都修了并进了自测。
- **真机真装（2026-12-21）** —— 在设备容器里直接跑层里的 `install.sh`：64 个包 16 秒装完（57 个新装 + 7 个升级 `perl-base` / `liblzma5` / `libexpat1` / `python3.12` / `python3.12-minimal` / `libpython3.12-stdlib` / `libpython3.12-minimal`，0 删除），`dpkg --audit` 干净；`git 2.43.0` / `curl 8.5.0` / `OpenSSH 9.6p1` / `pip 24.0` / `adb 1.0.41` / `unzip 6.00` / `zip 3.0` / `xz 5.4.5` / `jq 1.7` / `file 5.45` 都在，`curl` 取 HTTPS 200、`python3 -m venv` 加 pip 正常；再跑一遍 `install.sh` 是「没有要装的包」，容器里的 DSH 进程没受影响。第一次真装**没装上**：`--no-download` 只认 apt 缓存目录里已有的 .deb，层里的 .deb 在缓存目录外，apt 报「Internal Error, Pathname to install is not absolute」。去掉它之后才装成；模拟（`-s`）不跑取包那一步，所以先前的干跑没发现。`tools-1.0.0.tar.gz` 32,353,716 字节，sha256 `e6242f91eb733c3c7d75cbb44442058eaab72e56f03f37ab3f9f697b04599e40`。**模块没刷（走模块自己的自举与起容器流程还没验）、没推送。**
- **门禁** —— 新增 3 步（tools 层安装脚本单测 dash + mksh 各 15 条、构建器自测 20 项、取包脚本自测）；`test-service` 两端各 245 条、`test-diag` 两端各 31 条、`test-json` 605 条、`test-webui` 56 条、`test-dsh-ctl` 11 条、版本闸门 98 条向量 × 4 个实现、`test-versioning` 36/36、`build-module --selftest` 69/69、payload 构建器自测（五层）、桥接单元测试 32 条 —— 全部通过。

## v1.5.1.4（未发布）

- **只读层的判定改问内核** —— 真机 2026-12-21：一次探针在容器里做了 `unshare -m` + `mount --bind / /`（挂载传播不变），rootfs 自绑漏回宿主命名空间并叠乘（1→3→7→15 条），壳的 10 个挂点于是各叠了 17 行。旧 `rt_is_ro` 取 `/proc/mounts` 同一挂点的最后一行，而叠层时内核会把新挂载插到旧层下面、再把旧层挪上去，最后一行不是生效层 —— 生效层其实已经是 ro，日志却报「只读挂载失败」、写 `run/layers-rw`、`diag` 报 `E-L1C-MNT-001`。现在直接问内核这个目录能不能写（`test -w`：只读挂载上 `access(W_OK)` 一律 EROFS，root 也一样），不再按行序猜。
- **只读重挂不再碰超级块** —— `rt_make_ro` 原来每次启动都先试 toybox 的 `-o remount,ro,bind` 与 `-o remount,ro`；这两条落到内核是**超级块级** remount（私有 tmpfs 上实测：整块 tmpfs 变只读、挂载行不变）。层挂在 `/data` 上，这两次调用在这台设备上没成功过，但哪次成功了整台设备的 `/data` 就只读。现在只调 busybox 的按挂载 `remount,ro,bind`，挂完照旧验；没有 busybox 就如实失败并记账。
- **测试** —— `test-service` 新增 11p 节 13 条（判定不看挂载表、只调 busybox、没有 busybox 时一次 mount 都不调、函数体里不许有直接调 `mount` 的 remount），dash 与 mksh 两端 229/229；`test-diag` 的 3d 节从「按最后一行判」改成「只问内核」（两端各 25/25）；`test-json` 的夹具用不可写目录模拟只读层（596/0）。整套门禁 23 步全绿。
- **真机** —— 设备上那 15 条自绑与 170 行挂载已清掉（`/sdcard/cccodroid/dsh-verify/mnt-restore.sh`），容器重新起后 10 条挂载、4 个层 ro、`diag clean`。修好的壳在真机上复验过（`/sdcard/cccodroid/dsh-verify/mnt-verify-fix.sh`）：私有 tmpfs 上以 root + `/system/bin/sh` 实测「单层 rw → rw、按挂载重挂成 ro → ro、ro 在下 rw 在上 → rw」；换上修好的壳起真容器，10 条挂载、4 个层 ro、无 `layers-rw` 记账、日志里没有「只读挂载失败」、`diag clean`；验完换回设备原来的 1.4.2.4 壳（sha256 与换前一致）。

## v1.5.0.4（未发布）

- **两个变体：默认审批 / 默认不审批** —— 用户 2026-12-21 定：同一个模块 id 出两个互斥的 zip，只差默认审批方式与更新渠道。`DSH-Chroot-<version>.zip`（approval）把 `runtime.permission_mode=workspace-write` 传给容器里的 dsh，行为与以前相同（DSH 的出厂默认：沙箱 workspace-write + 审批 ask）；`DSH-Chroot-<version>-fullaccess.zip` 传 `danger-full-access`（全权限 + 不审批）。DSH 用 `DSH_PERMISSION_MODE` 这一个变量同时决定沙箱模式与审批策略（`dsh-base/cordis.patch.yml`），所以壳只需按 manifest 传一个环境变量：`rt_runtime_opts` 读 `runtime.permission_mode`（只放行 DSH 认得的三个值），`rt_perm_env` 在正式启动那一处 `env -i` 里给出；值不合法就不传（空串会被 DSH 当成模式名用）。变体表 `tools/variants.py` 是唯一真源，`gen-version.py` 与 `build-module.py` 共用；两个渠道 `update.json` / `update-fullaccess.json` 都与真源强校验（`version` / `versionCode` 相等、`zipUrl` 文件名带对后缀）；`module.prop` 的 `updateJson` 各指各的渠道。模块 `id` / `name` / `version` / `versionCode` 两个变体完全相同。见 [docs/versioning.md §13](docs/versioning.md)。
- **安装钩子拒绝换版** —— 已装模块的 `updateJson` 与本包不同就 abort：同 `versionCode` 不算降级，但装上去会悄悄换掉默认审批方式。换版先在管理器里卸载再装，数据留在 `/data/local/dsh`（ADR-017）；已装模块没有 `updateJson`（很旧的版本）时无从判断，放行。原有的「拒绝降级」不变。
- **为什么不是 bwrap** —— 用户原本选「装 bwrap」修沙箱。真机探针（Ubuntu noble 的 bubblewrap 0.9.0，sha256 对过 archive 索引）：DSH 原样的探测报 `bwrap: Creating new namespace failed: Invalid argument`；设备内核没开 `CONFIG_PID_NS` / `CONFIG_USER_NS` / `CONFIG_SECURITY_LANDLOCK`（`unshare(CLONE_NEWPID)` = EINVAL）。本机没有可用的 DSH 沙箱后端，所以「不审批」只能是全权限。探针脚本在 `/sdcard/cccodroid/dsh-verify/bwrap-probe{,2,3}.sh`。
- **门禁** —— 整套 23 步全绿：版本闸门 98 条向量 × 4 个实现、`test-versioning` 36/36、`vendor-check`、`build-module --selftest` 69/69、dash + mksh 双端的 `test-service` 216 条 / `test-diag` / `test-dsh-ctl` / `verify-gate-device` 98/98 / `test-sdk-protocol`、`test-json`、`test-webui`、payload 构建器自测、桥接单元测试。变异测试：去掉换版检查 → 4 条红；正式启动不带 `$(rt_perm_env)` → 1 条红；两个变体的 `permission_mode` 写成一样 → 2 条红。
- **真机（2026-12-21，root，`/sdcard/cccodroid/dsh-verify/variant-verify.sh`）** —— 用两个包里的 `customize.sh` 真装：已装 approval（真模块 1.4.2.4）时装 fullaccess → 拒绝换版，`service.sh` / `manifest.json` 一个字节没动；装 approval → 起容器，dsh 进程的环境里有 `DSH_PERMISSION_MODE=workspace-write`；换 fullaccess → `DSH_PERMISSION_MODE=danger-full-access`，再装 approval 被拒；两个变体下 web 都是不带 token 401、带 token 303。验证完已还原成原来的壳与 manifest 并起回容器（dsh 进程没有 `DSH_PERMISSION_MODE`，与验证前一致）。会话级效果（新建会话的 `permission/preset` 事件）没有在真机上造会话去验，按源码是确定的。**遗留**：验证的停 / 起循环之后，shell 的 `diag` 命中 `E-L1C-MNT-001`（`/opt/dsh/current` 生效的那层是 rw，`run/layers-rw` 记账）；`/proc/mounts` 里 `/opt/dsh/node` 有 16 行、`/opt/dsh/current` 有 3 行（同一挂载点叠了多层）。验证前是否已经如此没能取证；重启会恢复成只读。壳的 `rt_mounts_down` 每个挂载点只 `umount -l` 一层这件事另记。

## v1.4.2.4（未发布）

- **完整自举时 ssh 层的版本号被写成 bridge 层的** —— 真机 2026-12-20：inbox 里同时有 ssh 与 bridge 两层 tarball 时，完整自举是「先验两层、再装两层」，而 `opt_layer_install` 读的是全局 `_opt_ver`，验完两层它停在 bridge 的版本，ssh 层的 `.layer` 于是记成 1.0.1（内容哈希仍是 1.0.0 的 `3fce2ae0…`，功能正常），并且白白重装一遍。现在版本由调用方按层传入（`$_ssh_ver` / `$_bridge_ver`），没传就拒绝装。另外，可选层「与已装一致」现在还要比版本号：只比哈希的话，已经错标的层永远一致，再自举也改不回来（设备上那一层就是这样）。`c0a78d8`（桥接层）引入，契约测试原先只单测了一层。`tools/test-service.sh` 新增 6.4：完整自举 + 两层可选层都在 inbox，ssh 记 1.0.0、bridge 记 1.0.1；换 ssh 只重装 ssh、bridge 复用；把 ssh 的版本号写错后再自举会重装回 1.0.0（201 → 206 条；修之前这三条红）。真机：修好的壳对真的 `/data/local/dsh` 自举，ssh 层 1.0.1 → 1.0.0，再自举 already-ready；带 ssh + bridge 两层的 `verify-runtime.sh` 54/54。

## v1.4.1.4（未发布）

- **基线抬到 DSH 0.3.0-rc.4（台账 `seq=4`）** —— DSH 0.3.0-rc.2 → 0.3.0-rc.4（npm `next` 通道，2026-12-17 发布），floor 跟 baked。`engines` 与 rc.2 相同（`node ^24.22.3 || >=26.13.1`），所以 Node 仍 26.15.0、`NODE_FLOOR` 仍 26.13.1。上游变化：rc.3 默认启用自动电脑操作（CUA）插件，并修掉聊天模式启用插件时多带非预期工具的问题；rc.4 让 Bash 工具可以省略 `description`。依赖名集合与 rc.2 相同，cordis `~4.2.0 → ~4.2.1`、schemastery `~3.20.0 → ~3.20.1`。见 [docs/baseline.md §6](docs/baseline.md)。
- **payload 四层重烘（`tools/bake.sh`，arm64 烘焙机，2026-12-20）** —— 两次独立安装的树哈希相同（48,545 项，aggregate `36298481…`）。`dsh-0.3.0-rc.4.tar.gz` 225,768,927 字节 · sha256 `106da072…`；node（`a82dfb83…`）/ ssh 1.0.0（`3fce2ae0…`）/ bridge 1.0.1（`2d953e20…`）三层与上一版逐字节相同，设备上已装的不用换。烘焙机宿主路径冒烟：`dsh --version` = 0.3.0-rc.4、node-pty 起 PTY、sdk 握手 1404 ms。安装树基准（`npm-shrinkwrap.json` / `tree.sha256` / `SOURCE.json`）与 `manifest.layers` 已回写真值。见 [docs/payload.md §4](docs/payload.md)。
- **桥接层的 `dsh-client-store` 钉在 0.3.0-rc.2 不动** —— 与 0.3.0-rc.4 的包逐字节相同（只差版本号与 cordis 的 peer 范围 `~4.2.0 → ~4.2.1`），所以桥接层不重打；桥接 import 的 DSH 内部模块在 rc.4 的树里都还在（静态核对），真机端到端待复验。
- **门禁** —— 整套 23 步全绿：版本闸门 98 条向量 × 4 个实现、`test-versioning` 26/26、`vendor-check`、`build-module --selftest` 26/26、dash + mksh 双端的 `test-service` 201 条 / `test-diag` / `test-dsh-ctl` / `verify-gate-device` 98/98 / `test-sdk-protocol`、`test-json`、`test-webui`、payload 构建器自测、桥接单元测试。
- **真机已复验（2026-12-20）** —— 刷入 1.4.1.4 后开机钩子按新 manifest 拒绝旧的 rc.2 层（`below-floor`），投递新的 dsh 层并自举后起来。带 ssh + bridge 两层的 `verify-runtime.sh` 54/54（用的是下一条那个修好的壳）；容器内 node / `dsh --version` / PTY 两路 / sdk 握手 / DNS / TLS 全过，web 带 token 200、不带 401，桥接 `initialize` + `session/list` 在 rc.4 上通。

## v1.4.1.3（未发布）

- **WebUI 卡顿与首屏白屏** —— 用户报「管理器里很卡，首次进入还有很长的大白屏」（其他模块的 WebUI 没这样）。已证实：`ksu.exec` 同步占住 JS 线程（调用期间不能画、不能点；设备上的管理器 `me.yuki.fina` 2.0.6，桥接方法在返回前就把命令跑完），而页面启动时在首帧之前就调它、每翻一页又调一次 `status --json`（真机上每次约 5 秒）。现在页面每次调它之前先让出一帧（启动先出骨架）；翻页走缓存，同一份数据 5 秒内不重读、日志按「标签 + 行数」缓存；点刷新、做完动作（启停 / 授权）、离开超过 10 秒回到前台才强制重读；诊断只在点「运行诊断」时跑。「关于」页新增「自检」卡片，显示首帧时间、最近一条命令的往返 / 调用内 / 最大帧间隔、最长一条与「同步 / 异步」判定 —— 真机上每次卡多少毫秒看这几个数字（2026-12-20 真机：首帧 38 ms，最长一条在调用里停了 1617 ms）。判定按最长一条给；第一版按最近一条给，把几十毫秒的小命令误判成异步，已改。无头浏览器里用同步阻塞 300 ms 的假 `ksu.exec` 验过页面逻辑（19 项全过）。见 [docs/webui.md §6](docs/webui.md)。
- **壳的 JSON 输出改成记录流** —— `status --json` / `diag --json` 先在 shell 里攒记录、最后交给一次 awk 转义成 JSON，`json_field` / `json_num` / `json_bool` 改单次 sed。起进程次数：沙箱里 `status --json` 258 → 57（2 个 inbox 文件）/ 330 → 63（8 个，与设备一致），`diag --json` 81 → 31，文本 `status` 59 → 48；**真机上 `dsh-ctl status --json` 约 5.1 秒 → 约 2.1 秒**，`diag --json` 1697 ms → 902 ms（root 下各 10 次）。新旧输出逐字段相同（设备上也对过），文本输出 14 个现场逐字未变，`tools/test-json.py` 三套工具 596 条全过。剩下的约 1.5 秒是文本版 `status` 也在用的采集函数与 `dsh-ctl` 的开销，暂不动。见 [docs/webui.md §5.4](docs/webui.md)。
- **文档更正** —— `docs/webui.md` §7.1 里「一次性登录邀请」的兑换流程（`?login=qr#<凭据>`）在仓库和 DSH 文档里都查不到出处，已撤回；只保留核实过的 API 与三项待真机验证。「打开 DSH」维持不带凭据的方案甲。

## v1.4.0.3（未发布）

- **模块 WebUI（Root 管理器端）：状态 / 起停 / 诊断 / 日志 / 层信息 / SSH 授权** —— `webroot/index.html` 单文件、无外链、不联网，经 `ksu.exec` 以 root 调壳，页面只发白名单里的命令（公钥临时文件只认页面自己刚登记的那一个），token 不上页面；DSH 网页交给浏览器。壳新增 `status --json`、`diag --json`（字段见 [docs/webui.md §5](docs/webui.md)）与 `open` 动词（暂行不带凭据，见 §7.1），`status --json` 经 `dsh-ctl` 时 cgroup 报告改走 stderr；不带 `--json` 的文本输出逐字未变（14 个现场对照过）。`manifest.json` 的 `module` 多一个 `name`。新契约测试 `tools/test-json.py`（dash / mksh / 真机 toybox 工具集，三份输出逐字段一致；顺带抓到 toybox `tr` 不认八进制范围、会删掉 JSON 字符串里的连字符）与 `tools/test-webui.py`（页面静态检查 + 白名单 / 打码纯函数）。仓库预览：`design/webui/index.html`。**设备上管理器的 WebView 未验。**

## v1.3.4.3（未发布）

- **可选层换层后不再留下旧层** —— 「inbox 里只有可选层」那条自举链没有 `prune_layers` 收尾，换层后旧层一直躺在 `base/<层>.old`（真机 2026-12-18：bridge 1.0.0 → 1.0.1 后留下 `bridge.old`，1.6 MB）。现在 `opt_layer_install` 在换层成功后当场清掉旧层（先确认它不是挂载点）；完整自举那条链本来就在收尾清。契约测试 6.2 / 6.3 各加一条断言。

## v1.3.3.3（未发布）

- **web 端目录选择器里能直接看到工作区** —— DSH 的「选择工作区目录」从宿主账户的家目录列起，容器里是 `/root`：只有隐藏项（`.dsh`、`.ssh`），隐藏项默认不显示，列表看起来是空的，工作区 `/home/workspace` 又不在它下面（真机 2026-12-18）。后端本身正常（`directoryPicker/list` 对 `/home/workspace` 返回 OK）。现在起容器时在容器家目录建一条 `/root/workspace → /home/workspace` 符号链接，停容器时撤掉（只删自己建的那条；同名的真目录、指向别处的链接都不动）。契约测试新增 11o，`verify-runtime.sh` 多两条断言（26 → 28）。

## v1.3.2.3（未发布）

- **桥接：快照没变就不重复发通知** —— DSH 的会话列表 store 在内容没变时也会通知订阅者，桥接原样转发：真机端到端一条 prompt 收了 31 条 `session/list`，只有 6 种不同的内容（去掉 `updatedAt`）。现在 `session/list` 与 `session/status` 都按序列化后的内容去重，变了才发；`session/event` 带 revision，不动。桥接层版本 1.0.0 → 1.0.1（`serverInfo.version` 同步）。新单元测试 `tools/test-bridge.mjs` 覆盖这条（修之前红）。

## v1.3.1.3（未发布）

- **`service.sh` 里两行注释丢了 `#`，每次自举都多一句「找不到命令」** —— 审计修复（`132783b` / `67b6e1e`）留下的两行注释续行没有 `#` 前缀：`相同 = 真的就绪…` 与 `带真值就必须对得上；` 被 shell 当成命令执行（真机 mksh 报 `service.sh[1889]: 相同: inaccessible or not found`）。开机钩子每次自举、每次手动 `dsh-ctl bootstrap` 都会打出这行噪声；功能不受影响（`set -u` 不因找不到命令中止），但壳的输出从此不干净。补回注释，契约测试新增两条断言（187 → 189）：自举（已就绪 / 重新自举）的输出里不许出现 `not found` / `inaccessible` —— 修之前这两条在 dash 与 mksh 上都红。

## v1.3.0.3（未发布）

- **桥接：容器里的 Node 进程，经 SSH 的 stdio 把 DSH 的 web 客户端包对外** —— 新的可选层 `bridge`（桥接代码 + 真 `@deepseek-ai/dsh-client-store` / `zustand` / `immer`，版本 + sha512 钉在 `tools/bake.sh`；DSH 层不动）。应用 `ssh root@127.0.0.1 dsh-bridge` 后按行 JSON-RPC：会话列表 / 新建 / 打开 / 发消息 / 取消 / 改名 / 更早历史 / 关闭，通知有事件流、状态、列表、连接状态。桥接不是常驻进程；壳在 DSH 就绪后把 `{port, token}` 写进容器 `/run/dsh-chroot/dsh.json`（0600），停容器时撤掉。载体按源码定为 web 客户端包（sdk 协议没有会话列表与取消）。可选层机制从「只有 ssh」扩成「ssh + bridge」。契约测试新增 6.3 与 11m 的 bridge 部分，`tools/verify-runtime.sh` 多一个可选的第 5 个参数。真机验到 `turn/end`；模型那一步因设备没配 DeepSeek API Key 报 `MISSING_CREDENTIAL`，助手回复的文本没验到。`tools/bake.sh` 的 bridge 段没在烘焙机跑过。见 [ADR-034](docs/decisions.md)、[docs/bridge.md](docs/bridge.md)、[guide §10](docs/guide.md)。

## v1.2.0.3（未发布）

- **ssh 层（可选）：root + 仅密钥、只听 127.0.0.1 的 dropbear** —— 第三层 payload `ssh`（dropbear / dropbearkey / OpenSSH 的 sftp-server / 两个 libtom*，上游包按 URL + sha256 钉在 `tools/bake.sh`）。inbox 里没有 `ssh-*.tar.gz` 时 bootstrap 照常成功、sshd 不起；装了才在 `start` 时先起 sshd（密码认证与端口转发都关，端口取 manifest `runtime.ssh_port`，默认 22），起不来只记日志、不算 DSH 起不来。主机密钥首次启动在容器里生成（ed25519 + rsa 3072），状态放在模块域 `/data/local/dsh/ssh`（0700）。授权只有 `dsh-ctl ssh authorize <公钥文件>` 一条路：文件里有一行不干净就整份拒绝，按「类型 + base64」去重。inbox 里只有 ssh 层（node / dsh 的 tarball 已删）时，已就绪的设备只装 ssh 层、本体不动。契约测试新增 6.2 / 11l / 11m，`tools/verify-runtime.sh` 多一个可选的第 4 个参数（ssh 层目录）。见 [ADR-033](docs/decisions.md)、[payload §1/§3/§8](docs/payload.md)、[guide §9](docs/guide.md)。

## v1.1.2.3（未发布）

- **容器里的 dsh 用 umask 022 起** —— 壳跑在 umask 0 下（开机钩子、root shell），容器里的 dsh 继承它：真机实测 DSH 在工作区里建的目录全是 777。宿主侧 `workspace` 是 0700 root:root，外人进不来，但文件模式太乱；现在启动命令行里容器内的 sh 先 `umask 022` 再 `cd`、再 `exec` dsh（目录 755、文件 644）。契约测试新增 11k（149 → 152），`verify-runtime.sh` 第 6 节核对进程 umask。见 [ADR-031](docs/decisions.md) 决定 B 的补记。

## v1.1.1.3（未发布）

- **会话日志上传默认关闭（隐私）** —— `dsh-base` 给每个 profile 都挂了 `session-log-deepseek`（默认 `enabled: true`），会把会话日志事件随发往官方 DeepSeek 模型 API 的请求上传。现在壳起容器时多写一个 `--patch` overlay，把它钉成 `enabled: false`；写不进去就不起。要放开：建 `/data/local/dsh/state/session-log-deepseek` 再重启容器，之后由 DSH 自己的 Web 开关管。契约测试新增 11j（144 → 149），`verify-runtime.sh` 第 6 节一并用 `--dump-config` 复核。见 [ADR-032](docs/decisions.md) 与 [guide §8](docs/guide.md)。

## v1.1.0.3（未发布）

- **工作区独立挂载，DSH 以它为运行目录启动** —— 宿主多出第三个目录 `/data/local/dsh/workspace`（0700），bind rw 到容器 `/home/workspace`；dsh 的 cwd 从容器的 `/` 改成 `/home/workspace`。默认工作区保持 DSH 原生形态（`<Documents>/deepseek-harness/default-workspace`），由壳写的 `--patch` overlay 把 `<Documents>` 指到 `/home/workspace/Documents` —— 精简 rootfs 里没有 `xdg-user-dir`，不配的话首次使用直接失败。工作环境与本体（`base/`，只读）、DSH 数据（`data/.dsh`）各管各的，崩了删掉重建即可。契约测试新增 11i；`tools/verify-runtime.sh` 加第 6 节（权限、bind、cwd、overlay、`--dump-config` 复核）。见 [ADR-031](docs/decisions.md)。

## v1.0.31.3（未发布）

- **rootfs 里的挂载点目录不再是 777** —— `/opt/dsh`、`/opt/dsh/node`、`/opt/dsh/current`、`/root/.dsh` 由壳在 umask 0 下 `mkdir -p` 建成 777。现在起容器前钉住：`/opt/dsh` 三个 755，`/root/.dsh` 700（与宿主侧一致）。契约测试 11h 一并覆盖。

## v1.0.30.3（未发布）

- **`DSH_ROOT/data` 不再是 777** —— 壳在 umask 0 下 `mkdir -p data/.dsh`，只把 `.dsh` 钉成 700，中间目录 `data` 落成 777：能进 `/data/local` 的任何应用都能把 `.dsh` 整个改名换掉（改名只看父目录的写权限），壳随后把它 bind 进容器给 root 跑。现在起容器前 `data/` 与 `.dsh` 一起钉成 700，已有的 777 也会被收紧。契约测试 11h（133 → 135）。

## v1.0.29.3（未发布）

- **Node 层复用要看内容哈希，不只看版本号** —— 自举里「已装 node 层的版本与 `node.json` 相同就复用」只看版本号，还把 `.layer` 的 sha256 改写成新 tarball 的哈希。1.0.27.3 给 node 层加了 `libatomic.so.1`（版本号没动），已装旧 node 层的设备刷 1.0.28.3 后自举「复用」：新层没换上，`.layer` 却已写着新哈希，之后永远 `already ready`，容器因缺 libatomic 起不来（真机 2026-12-17，这台设备是手动删掉 `base/node` 再 `bootstrap --offline` 才恢复的）。现在 `.layer` 的 sha256 与 inbox tarball 的 sha256 相同才复用，不同就重装；复用不再改写 `.layer`。契约测试 6.1：同版本、不同哈希 → 重装（128 → 133）。

## v1.0.28.3（未发布）

- **容器解析器不再只写 8.8.8.8 / 8.8.4.4** —— 1.0.26.3 补的那份解析器把 nameserver 写死成 chroot-distro 的那两个地址。真机 2026-12-17（5G 蜂窝 + Clash，没有 Wi-Fi）实测：容器里直连 8.8.8.8 / 8.8.4.4 / 1.1.1.1 / 9.9.9.9 全部超时，223.5.5.5 / 119.29.29.29 / 114.114.114.114 / 1.2.4.8 正常，127.0.0.1（netd 的本地解析）不通 —— 解析器文件补上了，容器里的 DSH 还是一个域名都解析不了（`lookup EAI_AGAIN`、`https fetch failed`）。现在写四个、国内的在前：`223.5.5.5` / `119.29.29.29` / `8.8.8.8` / `1.1.1.1`，glibc 按顺序试。契约测试 11f 改为按整份内容逐字对（顺序也算）。已有可用配置仍然一律不动。

## v1.0.27.3（未发布）

- **node 层自带 `libatomic.so.1`，容器里不再缺库** —— Node 26 的官方 arm64 二进制依赖 `libatomic.so.1`，chroot-distro 的精简 rootfs 里没有。真机 2026-12-16 实测：自举通过、`status` 报 `ok (baked)`，可一启动就失败 —— 「容器内 dsh --version = 空」，`log/dsh.log` 里是 `node: error while loading shared libraries: libatomic.so.1`。当时只能在 rootfs 里 `apt-get install libatomic1` 临时绕过，而 rootfs 不归模块管、每换一次 rootfs 就再坏一次。现在 node 层的 `lib/` 带一份 `libatomic.so.1`（烘焙机 Ubuntu 24.04 的 `libatomic1` 14.2.0-4ubuntu2~24.04.2，原样，sha256 `624af9ad…`），壳进容器的两处（版本校验、正式启动）都带 `LD_LIBRARY_PATH=/opt/dsh/node/lib`。真机 rootfs 里预演过：把 rootfs 的 libatomic 藏起来、只给这一个路径，`node v26.15.0` 照常起。许可证 GPL-3.0-or-later + GCC Runtime Library Exception 3.1，已写进 `NOTICE`。
  node 层因此重烘：`node-26.15.0.tar.gz` 68,687,808 字节，sha256 `a82dfb83…`（原 `ab5b8588…`，65.5 → 65.5 MiB）。契约测试 11g：两处 `env -i` 都带 `LD_LIBRARY_PATH`（127 → 128）。
  重烘时 dsh 层的哈希也变了：`ws` 8.23.2 → 8.23.3（10:50Z 上游发布的补丁版，夹在两次烘焙之间）。树里只有这一个包的 4 个文件不同，48,482 项不变；`manifest.layers` 与 `vendor/dsh` 的安装树基准已按新产物回写（`dsh-0.3.0-rc.2.tar.gz` sha256 `69acec06…`，原 `2c32318d…`）。烘焙只钉死 dsh 自己的版本与 integrity，传递依赖每次现解析 —— 同一 `baked` 隔几小时重烘，dsh 层会跟着漂。

## v1.0.26.3（未发布）

- **起容器时给容器一份解析器** —— rootfs 的 `/etc/resolv.conf` 常常是悬空符号链接（chroot-distro 的 rootfs 指向 `/run/systemd/resolve/stub-resolv.conf`，那个文件只在 chroot-distro 自己的挂载流程里存在），壳起容器时没人给解析器。真机 2026-12-16 实测：容器里 `lookup` 报 EAI_AGAIN、https `fetch failed`，DSH 访问不了任何模型 API。现在起容器时若 `/etc/resolv.conf` 不可用（悬空链接 / 不存在 / 空文件），就按 rootfs 里的实际目标补一份 nameserver（8.8.8.8 / 8.8.4.4，与 chroot-distro 写进 rootfs 的一致），停容器时撤掉自己建的；已有可用配置一律不动；链接目标带 `..` 的拒绝，不往 rootfs 外面写。契约测试 11f（7 条，120 → 127）。

## v1.0.25.3（未发布）

- **基线不许别人写：层目录 / `.layer` / `active` 显式权限** —— 自举在 umask 0 下跑（开机钩子、root shell），staging 目录与直接重定向出来的文件落成 777 / 666。真机 2026-12-16 实测：`base/node` 与 `base/dsh-0.3.0-rc.2` 是 777，`active` 与两份 `.layer` 是 666 —— 任何应用都能换掉层里的 `bin/node`、`bin/dsh`，而模块会以 root 运行它。现在 `promote_layer` 后钉 755，两份 `.layer` 与 `active` 钉 644，壳自己建的 `state` / `base` / `inbox` 钉 755、`run` / `log` 钉 700（与 customize.sh 一致）。契约测试 11e：umask 0 下自举，10 个路径逐个对权限（119 → 120 条）。

## v1.0.24.3（未发布）

- **启动成功时 `$(dsh-ctl start)` 永远等不到 EOF（审计 #14 的漏网）** —— 后台 fifo reader 活得和 dsh 一样久，而调用点上的 `</dev/null >/dev/null 2>&1` 只改 0–2 号 fd：mksh 为了事后还原，会把调用者原来的 stdout/stderr 另存在高位 fd，reader 就一直攥着 `$( )` 管道的写端。真机 2026-12-16 实测：`verify-runtime.sh` 的 `start` 捕获卡死，reader 的 fd 12/13 指向调用者的管道。现在 `rt_reader` 开头用 `exec` 切到 `/dev/null`，调用点不再带重定向。契约测试 11b 新增两条（长命写端 + 调用点不带重定向），壳契约 117 → 119 条。

## v1.0.23.3（未发布）

- **payload 两层重烘（台账 `seq=3`）+ 安装树基准重做** —— 抬基线后 `manifest.layers` 一直是 `REPLACE_ME`，发布模式的生成器拒绝出包。新增 `tools/bake.sh` 与 `.github/workflows/bake.yml`（arm64 托管机、手动触发、产物只传 artifact）：node 层取 Node 26.15.0 官方 `linux-arm64` tarball（sha256 `9e5b85bc…fd30af`）+ pnpm 11.28.5（integrity 钉死）；dsh 层做两次独立 `npm install -g`，48,482 项树清单逐字节相同才当基线。产物：`node-26.15.0.tar.gz` 65.5 MiB（sha256 `ab5b8588…`）· `dsh-0.3.0-rc.2.tar.gz` 215.6 MiB（sha256 `2c32318d…`，665 包）· `vendor/dsh` 的 shrinkwrap / `tree.sha256` / `SOURCE.json` 整组换成 0.3.0-rc.2 的树。烘焙机宿主路径冒烟：`dsh --version` = 0.3.0-rc.2 · node-pty 起 PTY · sdk 握手 1382 ms。**真机容器内复验待做**。

## v1.0.22.3（未发布）

- **`run/bootstrap.json` 显式 600** —— 开机钩子跑在 umask 0 下，真机实测 `bootstrap.json` 落成 666（任何能进 `run/` 的进程都能改它报的状态）。`boot_write` 改为 umask 077 写入再 `chmod 600`，和 `run/dsh.json`（含 token，显式 600）一个规矩；上一版留下的 666 旧文件再写一次即收紧。契约测试 6.6（3 条）

## v1.0.21.3（未发布）

- **换层成功后清理旧层，磁盘不再只增（审计 #21）** —— `promote_layer` 每次换层留一份 `<层>.old`，`base/` 下还会多一棵不再被引用的 `dsh-<旧版本>`，失败的自举还会留下 `.staging-*`；三者从不清理，几轮升级就能把手机存储吃满。现在换层成功后清掉这三类，保留 active、manifest 的 baked 与换层前那一层（ADR-009 的回退目标仍然可用）。契约测试 11c。
- 工具与文档（不进模块包，版本号不动）：**数字与样例漂移、CI 的 `--check` 空转（审计 #13）** —— 新增 `gen-version.py --check-examples`：它一上来就抓到 `baseline/manifest.example.json` 的 `baked` / `baked_seq` / `floor` 还停在 0.2.1-rc.4 / 2（抬基线时漏同步），已更正；`test-versioning.py` 加 5 条断言（20 → 25）。`gate.yml` 用上这一步，并去掉夹在「打包」与「自测」之间的 `build-module.py --check`（它比的是上一步刚写下的 zip）。文档里漂掉的数字按实测改齐：壳契约 49 → 114 条、diag 判读 14 → 25 条、打包自测 24/20 → 23 条、`RT_READY_TIMEOUT` 60 s → 45 s、错误 11 条 → 12 条、`verify-runtime.sh` 18 → 17 条、向量 95/76 → 98、决策 26 → 30 条。

## v1.0.20.3（未发布）

- **探针只在宿主路径下成立——写进表头与文档（审计 #20）** —— `lib/errors.sh` 第一行的探针 `grep ' /data ' /proc/mounts` 只在宿主上成立：容器里的 `/proc/mounts` 与 `/data` 和宿主不是一回事。ADR-030 决定 A 写「六字段」却列了八个。现在 `docs/errors.md` 的「怎么用」加第 5 条、`lib/errors.sh` 头注加 ③，ADR-030 改成「八字段」。

## v1.0.19.3（未发布）

- **`install` 只看文件名；先拷后轮换，拷失败 inbox 不动（审计 #18）** —— `do_install` 拿整条路径去匹配 `node-*.tar.gz` / `dsh-*.tar.gz`：`/sdcard/node-stuff/dsh-0.3.0-rc.2.tar.gz` 会被认成 node 层并顺手删掉 inbox 里的 node tarball，任意 `*.json` 都收；而且先 `rm` 旧 tarball 再 `cp`，`cp` 一失败（空间不够）inbox 就空了。现在只匹配文件名（`node-*.tar.gz` / `dsh-*.tar.gz` / `node.json` / `dsh.json`），先 `cp` 到 `.incoming-<名>.<pid>`、成功后才删旧件并 `mv` 落位（同名直接原子替换），失败时 inbox 原封不动并提示看空间（代价：峰值空间 = 旧 + 新）。契约测试 2.1。

## v1.0.18.3（未发布）

- **manifest 的死配置：`node_floor` 与 `runtime` 三个标量接上，其余明说未接线（审计 #17）** —— `runtime` / `access` / `files` / `guards` / `node_floor` / `pnpm_floor` 原来没人读，模板还写着「容器内的用户不能改（改了也会被启动校验发现并回落基线）」，而壳从不校验 manifest 有没有被改过。现在起容器前核对 Node 层版本，低于 `node_floor`（或读不出、或 `node_floor` 本身不合法）就 exit 50，status 报 `deny (node-below-floor)`；`runtime.dsh_cmd` / `web_profile` / `port` 真读（不合法退回 `dsh` / `web` / `0`），启动命令行与容器内 `dsh --version` 跟着走。模板加 `_unwired` 清单（`extra_args` / `trusted_hosts` / `host` / `access.*` / `files.*` / `guards` 其余三项），删掉 `pnpm_floor`，改掉那句不实的防篡改说明。契约测试 10.7 / 11a。

## v1.0.17.3（未发布）

- **版本号进路径、进 JSON 之前先校验（审计 #16）** —— `_ver` / `_node_ver` 原来不做 semver 校验就拼进 `base/dsh-<ver>`，而 `promote_layer` 在那里 `mv` / `rm -rf`：`dsh.json` 里写 `baked = "0.2.0-rc.2/../../.."`、旧层又在的话，会把 `base/dsh-0.2.0-rc.2` 整个 `mv` 到 DSH_ROOT 外面去；active 指针同理，原样拼进 bind 挂载的路径。现在 `ver_ok` 先校验（库在就 `semver_check`，不在也挡掉路径分隔符与空白），bootstrap 里 `dsh.json` 的 `baked`、`node.json` 的 `version` 不合法就 exit 30（不再从文件名猜、不再填 `unknown`），`active_layer` 校验指针内容，status 报 `invalid（不是版本号）`。写 JSON 的各入口现在只会拿到校验过的版本号、限定字符集的 token 与数字端口。契约测试 2.3 / 2.4。

## v1.0.16.3（未发布）

- **diag 的 `/dev` 与 devpts 两项证据只在容器跑着时判（审计 #15）** —— `/dev` 是 `rt_mounts_up` 每次启动用 tmpfs + mknod 重建的，停机时磁盘上看到的是 tarball 自带的普通文件。diag 不区分运行态，把停机 + android-bind 关掉的手机报成 E-L1C-DEV-001，还凑出 SIG-NOT-ROOTFS。现在 `pid_alive` 才判这两项，停机时显示「- 容器没起」，不算命中；rootfs 不存在仍然报，层只读那项是宿主侧事实照旧。契约测试：3 / 3b 先起假实例再判，新增 3e「停机 + `/dev/null` 是普通文件 → 全绿」。

## v1.0.15.3（未发布）

- **启动失败不再泄漏后台 reader（审计 #14）** —— `rt_real_start` 起的后台 reader 在两条失败路径上会永远卡住：没有写端时卡在 `open(fifo)`；主壳等超时后没人读 `.boot.res`，它卡在写结果 fifo 上。`rm -f` 两个 fifo 都不解阻塞，于是每次启动超时都留下一个孤儿 `sh`。现在记下 reader 的 pid，`rt_fail` 先收掉它再清 fifo。契约测试 11b：两种阻塞都被收掉，正常路径写端关闭后 reader 自己退出。

## v1.0.14.3（未发布）

- **alpha「安全模式」不再只是日志：非 rc 预发布默认拒绝启动（审计 #12）** —— ADR-023 要求 alpha / 非 rc 预发布强制禁用全部第三方插件，而安全模式没有实现，壳原来只打一行日志就照常启动。现在 `safe_mode=1` 时 exit 50，日志写明原因与放行方式；显式放行（`DSH_ALLOW_ALPHA=1` 或 `state/allow-alpha`）才起，且日志与 `status` 都明说没有进安全模式。库这一层同时补了一个洞：通道判据原来只在 `installed > baked` 时才看，`floor < installed < baked` 的 alpha（如 `0.2.1-alpha.5` 配 baked `0.2.1-rc.2`）拿到 `safe_mode=0`；三份实现统一改成任何非 rc 预发布都 `safe_mode=1`（向量 19 → 22）。

## v1.0.13.3（未发布）

- **diag 的「只读」现在是真的（审计 #11）** —— 原来在什么都没装的机器上跑一次 `diag`，`service.sh` 开头的 `mkdir -p` 会把 `state/ base/ inbox/ run/ log/` 全建出来，`dsh-ctl` 还会建 `run/ log/` 并往 `log/ctl.log` 写一条审计，`diag` 缺表时再往 `service.log` 追加一行。现在只读动词（`status` / `diag` / `logs` / `help`）与未知动词一个目录都不建；`dsh-ctl diag` 不建目录、不写审计、不搬 cgroup；`diag` 报错只打印不落盘。顺带修了设备 mksh 上的一个坑：mksh 的 heredoc 要在 `TMPDIR` 里建临时文件，建不出来整段静默变空（`diag` 命中区空着、结论照常打印）—— `lib/errors.sh` 改由生成器输出成不依赖临时文件的形式，只读动词也只在 `run/tmp` 现成时才导出 `TMPDIR`。契约测试：只读一条改成「首跑前后比内容指纹」+「DSH_ROOT 不存在时跑完不许建出目录」，另加「TMPDIR 不可用时命中区照样打得出来」。

## v1.0.12.3（未发布）

- **「五道校验链」补齐：此前只实存 2.5 道（审计 #8）** —— ① 旁挂清单改为**强制**（缺 `node.json` / `dsh.json` 直接 exit 30，不再「没有清单就完全不校验」），并核对 `schema` / `layer`；② 新增归档内 `<kind>.meta.json` 与旁挂清单对账（`layer` / `version|baked` / `pnpm`）；`manifest.layers` 的比对也接上了（`guards.verify_layer_hashes`，`REPLACE_ME` 的开发包跳过并明说）；⑤ `start` 起 dsh 之前先在容器里跑一次 `dsh --version`，与层的版本不符就 exit 60。
- 工具（不进模块包，版本号不动）：sdk 探针的「shutdown 干净退出」现在真的验（审计 #9）—— 原来收到 `shutdown` 的应答就判 OK、30 ms 后 SIGKILL 子进程，打印的 `exit=` 其实是 `null`；现在等进程自己退出且退出码 0 才算通过，成功路径不杀子进程。CI 契约新增「shutdown 后不退出」「非零退出」两种故障态：22 条（dash）/ 25 条（装了 mksh）。

## v1.0.11.3（未发布）

- **二次自举不再是 no-op：幂等靠对账（审计 #7）** —— `bootstrap` 原来只看 `run/bootstrap.json` 的 state，一旦 ready 就永远回 10：`install` 新层后再 `bootstrap` 什么都不做，而 `install` 已经把 inbox 里的旧 tarball 删了（测试里靠手动删 `bootstrap.json` 绕过）。现在两层都在时先算哈希，与已装层 `.layer` 里记的 sha256 对账：相同才回 10，不同就重新自举。inbox 已清空 / 不完整时保留已装层回 10；开机 `boot` 也走一遍对账。

## v1.0.10.3（未发布）

- **`rt_is_ro` 改读 `/proc/mounts` 的最后一行（审计 #6）** —— `remount,ro,bind` 常在旧的 rw bind 之上再叠一层 ro，旧行在前、新行在后；原来取第一行，读到的是已经不再生效的 rw。`verify-runtime.sh` 同步。**待真机复核**：跑 `grep ' /opt/dsh/current ' /proc/mounts` 看是不是两行 —— 若是，ADR-029 里「toybox 只读 bind 静默失败」的结论需要重新验证。

## v1.0.9.3（未发布）

- **壳开始核查「容器里实际挂了什么」（审计 #5）** —— ADR-029 写的「最小挂载集 6 条」只是**壳自己挂的**条数：chroot-distro 的 `android-bind` 默认 enable，会把 `/data`、`/system`、`/sdcard` 等整个 Android 根 bind 进 rootfs 且用完不卸载，壳从不检查也不关，ADR-019 决定 D 与 ADR-009 的约束因此在真机上落空。现在 `start` 会记一条日志，`status` 多一行 `mounts`，`diag` 新增证据与错误码 `E-L1C-MNT-002`（壳自己的 6 条不算）。**只报不卸** —— 暴露面仍按 threat-model §6.2「存在」记账。

## v1.0.8.3（未发布）

- **`diag` / `status` 不再把死掉的容器报成正常（审计 #4）** —— 端口那项证据原来只看 `run/dsh.json` 里能不能读出数字，不看进程在不在：容器崩了、被杀了，diag 照样 `port: ✓`、rc=0，`status` 也照报旧端口。现在进程没了就命中 `E-L2D-PORT-001` 并明说「是上次运行留下的旧记录」；`status` 的 runtime / port 两行同样区分「在跑」与「旧记录」。

## v1.0.7.3（未发布）

- **进程自己没了之后，`stop` 照样清干净（审计 #3）** —— 旧实现在 `pid_alive` 为假时直接回 10：容器挂载一直挂到下次 `start`，`run/dsh.json`（含 token）也留在盘上；`uninstall.sh` 走同一条路，卸载后挂载残留。现在先读出运行态、清 `dsh.json` 与 pid 文件，再按实际运行时卸载；PID 被别的进程复用时只清文件、不卸载。

## v1.0.6.3（未发布）

- **PID 文件验身份：不再误判「已在跑」，也不再杀错进程（审计 #2）** —— `run/dsh.pid` 旁多落一份进程启动时刻（`dsh.pid.stamp`），`start` / `stop` / 失败回收都先核对它再动作。此前只做 `kill -0`：PID 被别的进程复用后，`start` 回 10「already running」（DSH 永不启动），`stop` 以 root 杀掉一个无关的进程组。旧版本起的实例没有 stamp，退回按 cmdline 认。

## v1.0.5.3（未发布）

- **开机路径默认走 real 运行时（审计 #1）** —— `DSH_RUNTIME` 默认值由 `fake` 改成 `real`。此前开机钩子不传这个变量，开机后起的是测试缝里的 `sleep 600`，`status` 却报 running、`diag` 回 rc=0，README 写的「随开机自启」并不成立。现在不传 = 真容器；`fake` 只在测试里显式给，拼错的值直接报错不猜。

## v1.0.4.3（未发布）

- **基线抬升：DSH `0.2.1-rc.4` → `0.3.0-rc.2`，Node `24.21.0` → `26.15.0`，floor 跟 baked（2026-12-16）** —— 台账 `seq=3`，`version` 第 4 位随之 +1，`versionCode` 6 → 7
  - 候选来自 npm `next` 通道（`latest` = `next` = `0.3.0-rc.2`，2026-12-14 发布；ADR-022 只追 RC）
  - tarball 取自 registry.npmjs.org：sha1 与 `dist.shasum`、sha512 与 `dist.integrity` 逐一对上；
    sha256 `ea7632ce…bcf439`（5,854,603 B / 837 条目）；vendor 的 tarball 与解包包体已替换，`NOTICE` 同步
  - **`0.3.0-rc.2` 的 `package.json` 带 `engines`：`node ^24.22.3 || >=26.13.1`**，旧 node 层 24.21.0 不满足
    → 这次 **node 层必须与 dsh 层一起重烘**（上次只换 dsh 层）；`NODE_FLOOR` 24.0.0 → 26.13.1
  - Node 取官方 `node-v26.15.0-linux-arm64.tar.xz`（sha256 `9e5b85bc…fd30af`，包内 npm 11.21.3）；pnpm 仍 11.28.5
  - 依赖树（只解析 lockfile，没装包、没跑安装脚本）：685 → 738 个包；带安装脚本的包仍是
    `dsh-subprocess-local` / `koffi` / `node-pty` / `protobufjs` 四个，`--allow-scripts` 清单不变
  - 载体契约在源码层核对过：`dsh-web-app@0.3.0-rc.2` 仍有 `--port` / `--host` / `--no-open` / `--trusted-host`，
    `dsh-sdk-app` 仍带 `sdk-runtime` 标识（**不等于真机复验**）
  - **待办（需要烘焙容器 / 真机）**：① 用 Node 26.15.0 重烘 node 层与 dsh 层，把两层 sha256 填回 `manifest.layers`
    （现在是 `REPLACE_ME`，发布模式的 `gen-version.py` 会 exit 2 —— 这是有意的 fail-closed）
    ② 重做安装树基准（`npm shrinkwrap` + `tree.sha256` + 第二次独立安装对账），替换 vendor 里仍是 rc.4 的那份
    ③ 真机复验：PTY 双通道 · sdk 握手 · `dsh web` 启动行 · `dsh-ctl diag`

## v1.0.4.2（未发布）

- **payload 重烘 + 真值同步（2026-10-29）** —— 原来的两层 tarball 已不在盘上，`manifest.layers` 却钉着旧字节
  - 按官方输入重建：Node 24.21.0 官方 arm64 + pnpm 11.28.5 → **63,360,827 B（60.43 MiB）**（记录 60.4 MiB，一致）
  - `npm i -g @deepseek-ai/dsh@0.2.1-rc.4`（616 包，带 `--allow-scripts`）→ **161,212,083 B（153.7 MiB）/ 68,143 条目**
  - **哈希必然与旧值不同**：同一输入、同一默认 epoch 下压缩后尺寸分毫不差，差异来自压缩器（zlib 版本）。
    运行时层哈希校验（`guards.verify_layer_hashes`）尚未接线，故不影响启动
  - 按 [versioning §11](docs/versioning.md)：同一 `baked` 重打层**不记账**，抬第 3 位 → **1.0.4.2 / versionCode 6**
  - 真机实测：`bootstrap --offline` → `start` → `http=200` / 37,971 B / `<title>DeepSeek Harness</title>`，
    无 token → 401，`log/dsh.log` 里 0 处 token
- **`status` 不许让配置冒充现实**：`runtime` 行同时报配置值与 `run/dsh.json` 里的实际值
  （`fake（run/dsh.json: real）`），没在跑就写「未在运行」
- **`diag` 把「不存在」和「类型不对」分开**：`dev/null` 缺失时明说「rootfs 的 /dev 是空的」，
  存在时给出文件类型与字节数
- **启动不再占着调用者的输出管道**：`rt_reader` 这个后台进程原先继承 stdout，
  于是 `dsh-ctl start | tail` / `$(dsh-ctl start)` 永远等不到 EOF —— 看着像「命令卡死」，
  实际 `start` 早已返回（2026-10-29 实测踩到）。现在它 `</dev/null >/dev/null 2>&1`
- **README 改成真话**：状态由「还没有 Release、模块包不可用」改为真机实测数据表；
  安装写成四步（含 payload 投递这一步），补 `dsh-ctl` 动词表与开发门禁清单
- **契约 47 → 49 / 13 → 14**：新增「没有运行态时说未在运行」「配置与实际不一致时两个都报」「缺文件时明说不存在」

- **`dsh-ctl diag` 上线：报错表从「人能看懂」变成「设备能判读」（2026-10-28，ADR-030 实现补充）** ——
  6 项只读证据 → 命中码 → 组合签名结论；零命中时明说「还没登记」，**不许硬凑**
  - `spec/errors.json` 多产一个 `lib/errors.sh`（shell 表）：设备上只有 mksh，没有 python / jq，JSON 吃不下
  - `dsh-ctl` 为 `diag` **跳过 cgroup 搬家**——只读契约优先于「入口该统一行为」
  - 新增 `tools/test-diag.sh`（**13 条**断言，dash + mksh 双端）并接进门禁；CI 从 18 步变 20 步
  - **修打包漏装**：`lib/errors.sh` 原先没进 `ENTRIES` / 没被 `customize.sh` 复制 → 真机上 `diag` 只会 `rc=2`；
    包 13 → **14 条目**，并加自测断言「装完 `diag` 能判读」守住这件事

- **P2 闭环：`runtime_start` 的 real 分支（2026-10-28，ADR-029）** —— `start` 不再是 30，而是真的把 DSH 跑起来
  - 真机实测：`dsh web --port 0` 在 chroot 里起来后，stdout **首行**就是 `dsh web: http://127.0.0.1:<port>/?token=…`；
    端口与 token 从这一行取，写进 `run/dsh.json`（**0600**），日志里只有端口
  - **token 全程不落盘**：启动行走「数据 fifo → 结果 fifo」搬运，`run/dsh.json` 是唯一落地处（ADR-022）
  - **退出码新增 60**「运行时未就绪」：与 30（payload 缺失/校验失败）分开，`status` 能直接看出是缺件还是起不来
  - **挂载表（最小集）**：`base/node` → `/opt/dsh/node`（ro）· `base/dsh-<ver>` → `/opt/dsh/current`（ro）· `data/.dsh` → `/root/.dsh`（rw）
    · `proc` · `tmpfs /dev` + `devpts /dev/pts`
  - **容器 `/dev` 必须自己建**：真机实测这个 rootfs 的 `/dev/null` 是 **23 字节的普通文件**、`/dev/ptmx` 不存在
    → 不建 devtmpfs 就是「哈希对、功能死」（PTY 直接不可用，`verify-pty.sh` 双通道都红）
  - ⚠️ **toybox 的只读 bind 是静默失败**：`mount -o bind,ro` 与 `-o remount,ro,bind` 都返回 0 但仍 `rw`；
    只有 **busybox** 的 `remount,ro,bind` 真的生效（写入 `EROFS`）。所以挂完必须**验 `/proc/mounts` 的 flags**，
    验不过就写 `run/layers-rw` 并在 `status` 里显式报「完整性保护缺失」——不假装
  - 停止：按**进程组**杀（`setsid` 起的会话首进程 = pgid），再 `KILL` 兜底；停完整层卸载 + 删 `dsh.json`
- **新增 `tools/verify-runtime.sh`（真机探针，18 条断言）**：起容器 → 查 `dsh.json` → 验两层 `ro` → 带 token 访问（200）
  → 不带 token 被拒（401）→ 验日志无 token → stop 后进程/挂载/`dsh.json` 全清。退出码 **0/1/2**
- **契约测试 43 → 47 条**（`tools/test-service.sh` §11）：rootfs 不存在 → 60、目录不像 rootfs → 60、失败不留 `dsh.json`、`status` 报 runtime
- **报错体系骨架（ADR-030）**：`spec/errors.json` 单一真源 → `docs/errors.md` 由脚本生成，`--check` 接进门禁（**文档不手改**）
  - **11 条错误码**（`E-L<层><类>-<大类>-<序号>`，层 = `L0K` 内核 / `L1C` 容器 / `L2D` 本体 / `L3S` 壳 / `L4U` 前端）
    + **4 个组合签名**；9 条 `verified`（有真机或 CI 证据）、2 条 `reported`（未实测，明确标注，不冒充已验证）
  - **每条必须绑一条能证明它的探针**（`probe` + `expect`）：说不出"跑什么命令能证明它"的，不许进表
  - 组合签名回答"到底是哪一种报错"：`when` 1 条 = 该条即可定论，≥2 条 = 同源组合
    （例：`E-L2D-PORT-001 + E-L1C-DEV-001` → 「容器根文件系统不完整，不是 dsh 的问题」）
  - 生成器会拦：code 格式 / 全局唯一 / **层前缀与 `layer` 一致** / 签名与退出码引用的 code 必须存在；`--check` 逐字节比对文档
  - 退出码 ↔ 错误 的映射也放真源（`exit_codes`），生成器**不硬编码任何领域知识**（否则就是第二份真源）
- 文档：`guide.md` 第 6 步收口、`module.md` 开机路径、`docs/errors.md`（新增）、ADR-029、ADR-030、本文件
- **修：CI 首跑就曝出的探针缺陷（2026-10-28）** —— 这正是「报错大全」要治的那类误判
  - `verify-sdk-protocol.sh` 把默认 cwd 写死 `/root`；CI 以 **uid 1001** 跑，`spawn(..., {cwd:'/root'})`
    的 chdir 直接失败，报出来却是 `EACCES` 且路径指向假 dsh —— **看着像"文件没有执行位"，实际是 cwd 不可进入**
  - 现改为：显式指定 > `/root` 可进入则用它 > 否则回落到 `$TMPDIR`，并**把 fallback 打印在环境行**
  - 测试同步：`P()` 显式传 `DSH_SDK_CWD="$T"`；§4 的 cwd 断言不再依赖"以谁的身份跑"；
    新增 §6「默认 cwd 与身份无关」两条断言（本机 19/19，dash 与 sh 各跑一遍）

## v1.0.2.2（未发布）

- **基线抬升：DSH 0.2.0-rc.2 → 0.2.1-rc.4（台账 `seq=2`，2026-10-28）** —— ADR-022 只追 RC，取 npm `next` 通道
  - `dsh-0.2.1-rc.4.tar.gz` **154.0 MiB**（161,532,738 B）/ 68,202 条目 / sha256 `7c31ca6a…155fc6`；解包 752 MiB，`dsh/node_modules` 194 个顶层包
  - **Node 对齐到 24.21.0**（`node` 层不重烘、sha256 与清单不变，只换 dsh 层）+ `pnpm 11.28.5` + `npm 11.19.0`
  - ⚠️ **npm 11 默认拦装脚本**：不显式 `--allow-scripts=@deepseek-ai/dsh-subprocess-local,koffi,node-pty,@google/genai,protobufjs`，
    装出来的树**没有 `node-pty` / `koffi` 的二进制**——而树哈希照样自洽。本次先踩后修（第一版树 PTY 是死的），已写进 `vendor/dsh/SOURCE.json` 的 `install` 字段
  - `floor` 同步抬到 `0.2.1-rc.4`（模块未发布过，没有旧用户层被停用；一行改回即可降回 `0.2.0-rc.2`）
  - `version` `1.0.2.1` → **`1.0.2.2`**（第 4 位 = 台账 seq 2）· `versionCode` 3 → **4**
- **vendor 基准线整份重做（ADR-027）**
  - `vendor/dsh/`：rc.4 tarball（25,132 B）+ 解包包体（20 文件）+ `npm-shrinkwrap.json`（237,268 B）+ `tree.sha256`（**68,198 项**，9.1 MiB，aggregate `d9f35ab2…`）
  - **两次独立 `npm i -g` 后树清单逐字节相同**（这次是量出来的，不是声称的）；`tools/vendor-check.py --stage` 对已构建的层树同样通过
  - 旧 rc.2 的 tarball 与 `package/` 已替换（git 历史保留）
- **设备侧复验（Node 24.21.0 对齐后）**：`node-pty` 双通道 PTY OK（`/dev/pts/0`）· P1 握手 **1252 ms**（`initialize`→`serverInfo`→`shutdown`）· 全门禁 18 步绿（含 `vendor-check --stage`）
- 文档：`baseline.md`（基线行 / 复现命令含 `--allow-scripts` / 分叉说明改为已拍板）、`payload.md` §4 产物表、`README` version 行、`guide.md` 进度表

## v1.0.2.1（未发布）

- **P1 载体定案：`dsh --profile sdk` 的 stdio JSON-RPC（2026-10-28，ADR-028）**
  - 真机 chroot 实测：`initialize` → `serverInfo`（`deepseek-harness-sdk-runtime 0.0.1`）**全往返 1221 ms**，`shutdown` 后进程干净退出；
    不需要端口、不需要 token、不落 HTTP 凭据
  - 新增 `tools/verify-sdk-protocol.sh`：设备侧探针，退出码 **0=通过 / 1=握手失败 / 2=环境缺失**，参数一律走 `DSH_*` 环境变量（换基线不改脚本）
  - 新增 `tools/test-sdk-protocol.sh`：CI 契约 **20 条**——用假 dsh 演六种故障态（缺 `serverInfo` / `-32603` / 启动即崩 / 挂住不回 / stdout 污染 / 环境缺失），
    dash 与 mksh 各跑一遍；**不联网、不装 616 个包、不需要 root**
  - `.github/workflows/gate.yml` 新增两步；`docs/decisions.md` 增 ADR-028；`docs/guide.md` 进度表 + 下一步重排（real 分支降为 P2）；`docs/baseline.md` 复现清单加“sdk 握手”一项
  - `web` 载体（`--port 0` + 启动行 token URL）保留为 **P2**，与 P1 共用 `ProcessHost`，就绪判据不同；`start` 仍如实报 **30**
  - 已是历史：基线在 **1.0.2.2** 里抬到了 `0.2.1-rc.4`（见上一条），本节的 1221 ms 是抬升前在 Node 24.22.1 上的首测
- **vendor 基准线（2026-10-19）**：外部依赖拉进仓库，不再“构建时上游刚好是什么”
  - `vendor/chroot-distro/`：2.1.0+main.20251218 脚本（90 KB，**原样**）+ GPLv3 全文 + `SOURCE.json`
  - `vendor/dsh/`：`@deepseek-ai/dsh@0.2.0-rc.2` tarball + 解包包体 + `npm-shrinkwrap.json`（538 包精确版本 + integrity）+ `tree.sha256`（29,280 项逐文件清单；**两次独立安装树哈希相同**）
  - `NOTICE` + `vendor/README.md`：仓库 MIT；chroot-distro GPLv3；DSH MIT；分发边界写清
  - `tools/vendor-check.py`：校验 vendor 文件哈希 + 已组装 DSH 树；CI 新增一步
- **模块内置 chroot-distro**：`bin/chroot-distro`（90 KB）+ `licenses/chroot-distro/{LICENSE,SOURCE.json}` 进 zip；`customize.sh` 落到 `$DSH_ROOT/bin` 与 `$DSH_ROOT/licenses/`。运行时尚待 `runtime_start` 接线
- **DSH 层改用干净安装树重建**：两次独立 `npm i -g`（npm 11.19.0 / Node 24.21.0）树哈希相同；新 `dsh-0.2.0-rc.2.tar.gz` 117.0 MiB / 25,974 文件 / sha256 `4c420513…2b62`；node 层不变
- 旧 1.0.1.1 的 dsh 层（116.9 MiB / 13,382 文件，含 DSHA 带进来的 extraneous 包）作废；**必须用 1.0.2.1 的 payload**
- 版本 `1.0.1.1` → `1.0.2.1`（补丁位 1 → 2）· `versionCode` 2 → 3
- 说明：`npm-shrinkwrap.json` 是从已验证安装树生成的**记录**，不是 drop-in `npm ci`（原树是 global 安装，dev/optional 未齐）；重建以 `tree.sha256` 为准

## v1.0.1.1（未发布）

- **payload 首次烘焙（2026-10-19）**：Node **24.21.0**（npm 11.19.0）+ pnpm **11.28.5** / DSH **0.2.0-rc.2**
  - `node-24.21.0.tar.gz` 60.4 MiB（解压 227 MiB）· sha256 `168d5988…d0d606`
  - `dsh-0.2.0-rc.2.tar.gz` 116.9 MiB（解压 439 MiB / 13,382 文件）· sha256 `72d821ca…5ba503`
  - 两层各自**独立重建一次**，sha256 逐字节相同 —— 确定性是量出来的，不是声称的
  - 解包后实测：`bin/dsh --version` = `0.2.0-rc.2`；`node-pty` 在新 Node 上 `pty.spawn` 返回 `PTY_OK`
- `baseline/manifest.example.json`：`layers` 的 `REPLACE_ME` → 真实 sha256；`pnpm_floor` 10.0.0 → 11.0.0
- 版本 `1.0.0.1` → `1.0.1.1`（同一 baked 重打层 → 补丁位 +1）· `versionCode` 1 → 2（第 2 次对外变更）
- `gen-version.py` 从 `--draft` 转为**发布模式**（CI 同步）：任何 `REPLACE_ME` 再出现都 exit 2
- 文档：payload §3/§4/§8 钉死 Node/pnpm 与实测体积；baseline §1/§5/§6、guide 进度表、versioning/module/README 的 `--draft` 说明同步
- **仍未做**：`runtime_start` 的 real 分支（bind 两层 + 起 `dsh web` + 解析端口）→ payload 就位后 `start` 仍报 30

## v1.0.0.1（未发布）

- 模块身份定稿：`id=Zodiac-Quill-Saga` · `name=DSH Chroot` · 仓库 `DSH-Chroot`
- 版本真源与生成器落地：`tools/version.env` → `build/module.prop` / `build/manifest.json` / `build/apk-version.properties`
- 生成器改为 fail-closed：占位全文扫描、`floor ≤ baked`、`recommended > baked`、模板注释不进产物、`--draft` 逃生口
- 新增 `tools/semver.py`：semver 2.0.0 比较的参考实现
- **版本闸门落地**：`spec/gate-vectors.json`（76 条向量：41 compare + 35 check，含 15 版本升序链）
  + 三份实现（`tools/semver.py` / `lib/semver-gate.sh` POSIX / `lib/semver-gate.mjs` Node）
  + `tools/check-gate.py` 三实现对照。三个变异测试（写反 sh 的数字段规则、写反 node 的 final 规则、放行前导零）均被抓到
- `tools/verify-gate-device.sh`：单文件、自包含的真机自检（由 `tools/build-device-selftest.py` 生成，
  内联实现正文 + 76 条向量，可容忍 CRLF）
- **真机闭环（2026-10-17，mksh R59 / PJD110 / Android 16 → `RESULT ok 76/76`）**：
  首轮曝出方言坑 —— mksh 里 `${s%%|*}` 返回空串（dash/bash 正常），向量行全部解析失败；
  改成 `IFS='|'; set -- $x` 后三端 76/76。坑记为 [pitfalls A20](docs/pitfalls.md)，
  `tools/check-gate.py` 自动纳入 mksh，CI 也装 mksh 跑一遍
- **命门在真 chroot 上闭环（2026-10-18）**：chroot-distro 2.1.0 + ubuntu noble 24.04（arm64）里 `pty.spawn` 拿到 `/dev/pts/0`，
  `/dev/ptmx` 为独立字符设备（5,2 · 666）→ `node-pty` 的直接前提成立。记于 [research §9.1.1](docs/research.md)
- **壳的第一块（service.sh）**：唯一执行者骨架 —— 动词 `boot/start/stop/restart/status/bootstrap/install/logs`，
  退出码 `0/10/20/30/40`；六条契约各自可测：非交互（stdin 钉 `/dev/null`）· 环境钉死 · 幂等 ·
  先停后换（切层前停实例）· 默认离线（`--offline`）· 机器可读标记 `DSH_SERVICE_*`。
  `tools/test-service.sh` 25 条断言在 dash 与 mksh 双端全绿；bootstrap 状态机按 ADR-024 实现（staging + 原子切指针）
- **壳的第二块（dsh-ctl）**：唯一公开入口 —— 环境归一化 · 动词白名单（未知/未实现都明确报 2）·
  cgroup 搬家（best-effort，四类 v1 控制器 + v2，**搬不动如实报**）· 审计日志 `log/ctl.log` · 原样 `exec` service.sh。
  `tools/test-dsh-ctl.sh` 11 条断言全绿；在真机上跑可顺带验证 cgroup 搬家（ADR-019 的验收点）
- **payload 规范与打包器**：[docs/payload.md](docs/payload.md) 定两件套（`payload-<baked>.tar.gz` + `payload.json`）、
  归档布局（`rootfs/` 可选 · `node/` · `dsh/` · `bin/`）、schema-1 字段、四道校验链；
  `tools/build-payload.py` 做**确定性**构建（排序 / uid=0 / 固定 mtime / gzip mtime=0）+ `--verify` + `--selftest`（确定性 + 篡改检测）
- **裁决落地：payload 两层 + curl 修正（2026-10-18 审计）**
  - `service.sh` 改为两层：`base/node/`（换 DSH 时**复用**）+ `base/dsh-<baked>/`（切换）；`active` 只指向 DSH 层；
    inbox 只保留下一份同类产物；契约测试 32 条（含"换版本时 Node 层复用"与退出码 0/10/20/30/40）
  - `tools/build-payload.py` 改为 `--kind node|dsh` 分两层构建（各自确定性 + 校验 + 自测）
  - **ADR-013 / ADR-024 修正**：设备有 `curl 8.21.0`（HTTP2/HTTP3、OpenSSL），`/system/bin/wget` 反而不存在 → 下载器首选 curl
  - ADR-019 补实测限定：KSU 的 `su -c` 起手就在 `/apps`，搬家只对 App 内启动有意义
  - threat-model §6.2 修正：chroot-distro 的 `android-bind` 默认 enable，`/sdcard` 暴露面会自己回来（不是"默认没有"）
  - research §9.1 devpts 措辞修正（宿主 vs 容器是两回事）；设备模块数 9 → 10
- 设计文档：ADR-001 ~ ADR-025 全部拍板；威胁模型含「不设防声明」
- **ADR-024（payload 交付形态与首启自举）**：模块 zip 永不装 payload（只装 < 1 MB 的引导器）；
  首启由壳触发/执行/监督：离线 inbox 优先 → 否则 busybox wget 下载 → 校验 → staging 解压 → 原子切指针；
  修订 ADR-013 的"离线"条款；三条硬约束（无 curl / 解压前查空间 / 纯 POSIX sh）
- **版本号分层（ADR-025，2026-10-18）**：第 4 位改成**烘焙台账序号**，对着 `baked` 而不是 `floor`
  - 新增 [baseline/bake-ledger.json](baseline/bake-ledger.json)（只追加：`seq` ↔ `baked`，第 4 位与 `manifest.baked` 的唯一来源）
    与 [baseline/dsh.env](baseline/dsh.env)（`floor` / `recommended` / `node_floor`）
  - `tools/version.env` 删除 `V_DSH` / `DSH_BAKED`；残留会被生成器 exit 2 拒绝（迁移不许静默忽略）
  - 生成器从台账派生第 4 位与 `baked`，新增校验：`seq` 连续、semver 合法；回滚 / 重复只告警
  - 新增 [tools/test-versioning.py](tools/test-versioning.py)（20 条断言，含"故意写坏必须拒绝"）并接进 CI
  - 明文规则：`version` **永不参与比较**；模块更新只认整数 `versionCode`
  - 文档同步：versioning §2/§5/§10-§12、ADR-010 修订注记、baseline §4/§7、payload §3/§6、pitfalls A21
- **版本闸门接线（ADR-026，2026-10-18）**：`service.sh start` 之前先跑 `decide`，闸门从"库"变成"门"
  - `spec/gate-vectors.json` 新增第三类 **19 条 decide 向量**；py / sh / node 各加 `decide`，5 个运行体 **95/95 一致**
  - `decide` 是纯函数：只回 `verdict reason safe_mode`；回落 / 退出码 / 日志留在壳
  - `service.sh`：低于 `floor` 先**原子回落 baked**；回不来才 **exit 50**（与 30 区分）；alpha 只标记安全模式
  - `status` 新增 `manifest` / `version` 两行（只读，不改退出码）
  - 壳契约测试 32 → **43 条**（dash / mksh 双端）：回落、50、invalid-installed、alpha、缺 manifest、无测试缝变量
  - **顺带修掉一个真机必炸的旧 bug**：入口脚本把 `${DSH_PATH_OVERRIDE:-}` 写成了字面量 `@@{DSH_PATH_OVERRIDE:-}`，
    在设备上（没有该测试变量）`set -u` 直接报 `parameter not set`；测试因为总是导出它而全绿。记入 [pitfalls A22](docs/pitfalls.md)
  - 变异证据：把 alpha 的 `safe_mode` 改成 0 → `FAIL 94/95`；真机自检脚本扩到 95 条（**真机 95/95 待重跑**）
- **模块打包（引导器包，2026-10-18）**：`tools/build-module.py` + [docs/module.md](docs/module.md)
  - 包内 10 条目：`module.prop` / `manifest.json` / 开机钩子 / `customize.sh` / `uninstall.sh` / `META-INF` / `bin/{service.sh,dsh-ctl}` / `lib/semver-gate.sh`
  - **16,801 字节**（解压 40,678），远低于 ADR-024 的 1 MB 上限；payload 仍不进 zip
  - 确定性 zip（排序 / 固定 mtime / 固定权限）→ 同输入同 sha256
  - `--selftest` 20 条断言：布局 / 权限 / 无 `@@{...}` 残留 / **包根无 `install.sh`** / **安装模拟**（customize.sh → DSH_ROOT）/ 安装后 status / **拒绝降级** / 两次构建字节相同
  - 安装期逻辑全在 `customize.sh`：拒绝降级（ADR-018）+ 落壳 + 只建空目录（ADR-017 红线）+ 补开机钩子可执行位
  - **首装失败已定位**：包根放过一个 `install.sh` → ReSukiSU/KernelSU 判成 legacy 模块，只解压 4 个路径，
    staging 目录因此全是空的。已删掉该文件并加两道校验，记入 [pitfalls A23](docs/pitfalls.md)
  - 卸载钩子第一版**只停服务 + 打印残留、不删数据**（ADR-017 决定 C 第 4 条：时机未确认前不删）

> 尚无 Release。开发包可用 `python3 tools/gen-version.py && python3 tools/build-module.py` 生成（发布模式；`build/` 不进仓库）。

