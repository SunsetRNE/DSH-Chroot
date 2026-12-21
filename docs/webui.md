# 模块 WebUI：功能盘点与界面设计

> Root 管理器（KernelSU 系）里的模块 WebUI：`webroot/index.html`，经 `ksu.exec` 以 root 调壳。
> 角色是**只做后台管理**；DSH 网页交给浏览器。DSH 自己的「连接到此 Host」拦截页是视觉参考，浏览器导航栏是导航参考。
> 2026-12-19 用户对设计里的待决问题给了决定：SSH 授权进第一版；装层 / 自举暂时不做；壳要出 `--json`；「打开 DSH」带 token 的问题还没定（§7.1）。
> 同日已按这些决定实现：壳的 `status --json` / `diag --json` / `open`、生产版页面 `webroot/index.html`（已进模块包）。
> 2026-12-20：用户报「管理器里很卡、首次进入长时间白屏」——证实 `ksu.exec` 同步阻塞、真机上每次 `status --json` 要约 5 秒；页面改成先画一帧再调它、翻页走缓存（§6），壳的 JSON 输出改成记录流（真机约 5.1 秒 → 2.1 秒，§5.4）；§7.1 里没有出处的兑换流程已撤回。
> 仓库里看界面：`design/webui/index.html`（跳到生产版并带 `?mock`，示例数据在 `design/webui/mock.js`）。
> **没验**：设备上 Root 管理器的 WebView（§6）。

---

## 1. 边界与约束

| 约束 | 内容 | 出处 |
|---|---|---|
| 角色 | 状态 / 起停 / 日志 / 层信息 / SSH 授权 + 一个「打开 DSH」按钮。聊天、终端、文件、DSH 登录与配对都不在这里 | 用户 2026-12-18 定 |
| 入口 | 壳的唯一公开入口是 `dsh-ctl`（[ADR-019](./decisions.md)）。WebUI 是它的图形前端，不直接改状态文件 | ADR-013 / ADR-019 |
| 白名单 | 页面只发固定模板的命令（§5.1）。可变的只有数字（`--tail N`、临时文件名），在页面上校验过才拼进命令 | 上一轮真机验证的结论（仓库根 `HANDOVER.md` §8.4） |
| 令牌 | 页面不读、不显示 token。「打开 DSH」只调 `dsh-ctl open`，交给浏览器什么由壳决定（§7.1） | 本设计 |
| 运行环境 | 管理器的 WebView：`ksu.exec(cmd, '{}', cb)` 回调式、root。页面的源是 `https://mui.kernelsu.org`，对 `127.0.0.1` 永远跨站，而 DSH 对 cross-site 一律 403 → **嵌不了 DSH 页面**（已实测） | 同上 |
| 权限 | WebUI 的每个操作都是 root。管理器的访问控制就是它的访问控制，页面里不再做登录 | 本设计 |
| 风格 | DSH Host 拦截页的视觉语言（卡片 / 按钮 / 配色 / 字号）+ 浏览器导航栏（地址栏胶囊、房子、标签页计数、菜单） | 用户 2026-12-19 |

## 2. 功能盘点

### 2.1 P0 —— 第一版

| # | 功能 | 页面 | 做什么 | 数据来源 |
|---|---|---|---|---|
| 1 | 运行状态 | 总览 / 状态 | 运行中 / 已停止、pid、端口、已运行多久；层、版本闸门、Node、SSH、桥接、工作区、自举；有异常时出通知条 | `dsh-ctl status --json` |
| 2 | 打开 DSH | 总览 | 主按钮：调 `dsh-ctl open`（壳决定交给浏览器什么，见 §7.1）。没在运行时禁用并说明 | `dsh-ctl open` |
| 3 | 起停控制 | 总览 | 启动 / 停止 / 重启。停止与重启先确认；执行中按钮禁用；结果按退出码给一句话 | `dsh-ctl start` / `stop` / `restart` |
| 4 | 诊断 | 诊断 | 按需运行：证据（✓ / ✗ / –）→ 命中（症状 / 处置 / 自证 / 期望）→ 签名结论。退出码 0 / 1 / 2 | `dsh-ctl diag --json` |
| 5 | 日志 | 日志 | 三路：服务日志、审计（`ctl.log`：谁在什么时候调了哪个动词）、DSH 输出。行数 40 / 200 / 1000，页内过滤，复制 | `dsh-ctl logs --tail N`；`tail -n N log/ctl.log`；`tail -n N log/dsh.log` |
| 6 | 层信息 | 层信息 / 层详情 | node / dsh / ssh / bridge / tools 的版本、sha256、与 `manifest.layers` 的比对；`active` 指针；inbox 里待装的件 | `status --json` 的 `layers` / `active` / `inbox` |
| 7 | SSH 授权 | SSH | sshd 状态与监听地址；已授权公钥（类型 + 注释 + base64 末 12 位）；粘贴公钥授权 | `status --json` 的 `ssh`；`dsh-ctl ssh authorize` |
| 8 | 关于 | 关于 | 模块 id / 版本 / versionCode、baked / floor / node_floor、容器 rootfs、访问模式 | `cat manifest.json` |

SSH 授权的落地：页面校验每行都是干净公钥（与 `do_ssh` 同一个正则，32 B ~ 16 KiB）→ base64 → `printf '%s' '<base64>' | base64 -d > run/tmp/webui-key.<随机>.pub` → `dsh-ctl ssh authorize <该文件>` → `rm -f`。公钥原文不拼进 shell。撤销没有动词，不做。

### 2.2 P1 —— 候选

| # | 功能 | 页面 | 做什么 | 数据来源 | 备注 |
|---|---|---|---|---|---|
| 9 | 自举进度 | 状态 | 别的终端或开机触发的自举进行到哪了（`state` / `stage` / `progress` / `error`） | `cat run/bootstrap.json` | 只读 |
| 10 | 外观 | 关于 / 菜单 | 跟随系统 / 浅色 / 深色 | 本地 | 管理器的 WebView 不一定把深色传给 `prefers-color-scheme`，给一个手动开关 |
| 11 | 复制诊断摘要 | 菜单 | 跑一次诊断并把 JSON 复制到剪贴板，报问题用 | `dsh-ctl diag --json` | 不含 token |
| 12 | 配置查看 | 关于 | `manifest.runtime`（`dsh_cmd` / `web_profile` / `port` / `ssh_port` / `host`）只读 | `manifest.json` | 改配置仍然只能手改文件 |

### 2.3 P2 —— 以后再议

| # | 功能 | 做什么 | 数据来源 | 风险 / 代价 |
|---|---|---|---|---|
| 13 | 装层 / 自举 | 从 Download 选 tarball → `install` → `bootstrap --offline`，显示进度 | `dsh-ctl install <file>`；`dsh-ctl bootstrap --offline`；`run/bootstrap.json` | **用户 2026-12-19：暂时不做，看迭代。** dsh 层 226 MB，解包要几分钟；失败会停容器；WebUI 没有文件选择器 |
| 14 | 磁盘占用 | 各层与工作区占多少 | `du -sh` | 4.8 万个文件要跑一两秒 |
| 15 | 更新检查 | 读 `update.json` 比版本 | `fetch` GitHub raw | 唯一需要联网的功能 |
| 16 | 主机密钥指纹 | ed25519 / rsa 指纹，给 SSH 客户端首次核对 | `ssh/hostkeys/` | 要先看 ssh 层里有没有能出指纹的工具 |

### 2.4 不做

| 不做 | 为什么 |
|---|---|
| 聊天 / 终端 / 文件 | Compose 应用的活，见 [app-mapping.md](./app-mapping.md) |
| DSH 登录、配对、换模型 | 在浏览器里 |
| 显示或复制 token | §1 的约束 |
| 改配置、删数据、清模块域 | 没有对应动词（`repair` / `rebuild` / `upgrade` / `purge` 尚未实现） |
| 撤销 SSH 公钥 | `dsh-ctl ssh` 只有 `authorize` |
| 嵌入 DSH 页面 | 跨站 403，已实测 |

## 3. 界面结构

### 3.1 导航栏（浏览器风格）

顶栏从左到右五要素，布局与图标照参考截图：

| 元素 | 浏览器里 | 模块 WebUI 里 |
|---|---|---|
| 放大镜 + 标题（胶囊） | 地址栏，显示页面标题 | 显示当前页面名。点按后胶囊变成输入框：搜页面 / 状态项 / 操作，回车或点一条即跳转 |
| 刷新（胶囊右端） | 重新加载 | 重新读当前页面的数据 |
| 房子 | 回主页 | 回总览（页面栈只留总览） |
| 标签页计数 | 已开标签数 | **页面栈深度**：总览是 1，每下钻一层 +1。点按弹出页面列表：点一行跳到那一页（其上的都关掉），最上面一行可关（= 返回） |
| 菜单 | 浏览器菜单 | 全部页面 + 操作（刷新、复制诊断摘要、外观） |

### 3.2 页面

```
总览 ─┬─ 状态 ─────────── 原始 JSON 折叠
      ├─ 诊断
      ├─ 日志   [ 服务 | 审计 | DSH 输出 ]
      ├─ 层信息 ── 层详情
      ├─ SSH
      └─ 关于
```

总览是「一眼 + 一键」：

1. 头部：标题 + 一行状态（运行中 · 已运行多久）。
2. 通知条（只在有异常时出现）：版本层可写、壳没登记的挂载、版本闸门拒绝、`run/dsh.json` 是旧记录。
3. 卡片「打开 DSH」：主按钮 + 一句说明。
4. 卡片「控制」：启动 / 停止 / 重启。
5. 卡片「概览」：行式入口 —— 运行 / 版本 / 诊断 / 日志 / 层 / SSH / 工作区 / 关于。每行主值一行（运行中、通过、4 层就绪），次要信息小字一行（pid 与端口、版本号、哪几层就绪）；点行进对应页面。

### 3.3 交互约定

- 会改状态的操作（停止 / 重启 / 授权）先弹确认框，写清后果。
- 执行中：按钮禁用、文案变「执行中…」。结果用通知条报一句话（沿用 DSH 页 `.notice` 的样式，错误用它的 `data-state="error"`）：成功只报结果，失败附上壳自己打的最后两行日志。
- 退出码 → 文案：0 成功 · 10 已是当前状态 · 20 停止失败 · 30 payload 缺失 / 校验失败 · 40 换层失败 · 50 版本闸门拒绝 · 60 运行时未就绪。`diag`：0 没发现已知问题 · 1 命中 · 2 判读不了。
- 不自动轮询：进入页面、点刷新、操作完成时各读一次。
- 页面栈、当前页写进 `location.hash`，刷新页面不丢位置，系统返回键逐层退。

## 4. 视觉规范（取自 DSH Host 拦截页）

DSH 拦截页的样式表是单文件内联的，页面结构是「居中一栏（`max-width: 360px`）+ 若干白卡片」。它的记号：

| 记号 | 浅色 | 深色 | 用在哪 |
|---|---|---|---|
| 背景 | `#fafafa` | `#171717` | 页面 |
| 文字 | `#222` | `#eee` | 正文 |
| 次要文字 | 文字色 72% | 同 | 说明、键名 |
| 占位 / 弱 | `#adb2b8` | `#81858c` | 占位、禁用、箭头 |
| 卡片 | `#fff` | `#232324` | 卡片底 |
| 描边 | 文字色 16%，0.5px | 同 | 卡片、输入框、分隔线 |
| 输入框底 | `#fafafa` | `#1b1b1c` | 输入框、日志块 |
| 主按钮 | 底 `#222` 字 `#fff` | 底 `#eee` 字 `#222` | 主操作 |
| 主按钮悬停 | `#3c3c3d` | `#d4d4d4` | |
| 次按钮 / 通知底 | `#f5f5f5` | `#2a2a2b` | |
| 焦点 | `#4176e6` | `#7aaaff` | 输入框边框 |
| 错误 | `#ec1313` | `#f25a5a` | 文字、边框 |
| 错误通知 | 字 `#a10c0c` 边 `#f5b5b5` 底 `#fff3f3` | `#ffb3b3` / `#8c3030` / `#381e1e` | |

尺寸：栏宽 360px，页面左右 16px；h1 20px / 1.3 / 500；正文 14px / 1.5；卡片内边距 24px、圆角 12px、卡片间距 24px；按钮与输入框最小高 44px、圆角 8px；触屏上输入框 16px。

字体：系统字体栈，与 DSH 页相同；等宽只用于日志、哈希、原始 JSON。

导航栏（浏览器风格，量自参考截图）：栏高 60px、与页面同色；胶囊底 `#eaeaea`、高 42px、全圆角；图标是 1.8px 描边的线性图标；图标间距 8px，菜单与标签页计数之间更松（28px）。参考截图的视口约 395dp 宽，所以 360dp 的一栏与它等宽。

DSH 页没有的颜色（本设计加的）：状态点与诊断标记的绿、琥珀。只用在状态点、✓✗ 和危险确认上，其余保持黑白灰。

深浅色：`prefers-color-scheme` + 手动覆盖。不用 `light-dark()`——旧一点的 WebView 不认，而自定义属性里的无效值不会退回上一条声明。

## 5. 数据层

### 5.1 命令白名单

```sh
# 只读
/data/local/dsh/dsh-ctl status --json
/data/local/dsh/dsh-ctl diag --json
/data/local/dsh/dsh-ctl logs --tail <N>          # N ∈ {40, 200, 1000}
/data/local/dsh/dsh-ctl help
cat /data/local/dsh/manifest.json
cat /data/local/dsh/run/bootstrap.json            # P1
tail -n <N> /data/local/dsh/log/ctl.log
tail -n <N> /data/local/dsh/log/dsh.log
# 改状态（页面上先确认）
/data/local/dsh/dsh-ctl start | stop | restart
/data/local/dsh/dsh-ctl open                      # §7.1：暂行方案甲，不带凭据
printf '%s' '<base64>' | base64 -d > /data/local/dsh/run/tmp/webui-key.<随机>.pub
/data/local/dsh/dsh-ctl ssh authorize /data/local/dsh/run/tmp/webui-key.<随机>.pub
rm -f /data/local/dsh/run/tmp/webui-key.<随机>.pub
```

### 5.2 `status --json`

一个对象一行。字段：

| 字段 | 类型 | 含义 |
|---|---|---|
| `schema` | `1` | 约定版本 |
| `module` | `{id, name, version, versionCode}` \| `null` | 来自 `manifest.json`；没有清单时为 `null` |
| `root` | string | 模块域 |
| `node` | `{state}` | `ok` / `missing` |
| `layer` | `{name, state}` | `name` 是 `active` 里的版本号（没有则 `null`）；`state`：`ok` / `missing` / `invalid` / `none` |
| `manifest` | string \| `null` | 清单路径 |
| `version` | `{kind, verdict, reason, installed, floor, baked, safeMode, node, nodeState, note}` | 版本闸门。`verdict`：`ok` / `deny`；`note` 是闸门顺带说的话。`kind`：读不到清单 / 闸门库时是 `manifest-missing` / `library-missing`（这时 `verdict` 为空，页面显示「判不了」），正常为空串 |
| `dsh` | `{running, pid}` | 没在跑时 `pid` 为 `null` |
| `runtime` | `{configured, actual, stale}` | `actual` 来自 `run/dsh.json`；`stale`：文件在、进程没了 |
| `workspace` | `{exists, host, container}` | |
| `ssh` | `{state, pid, port, keys}` | `state`：`running` / `stopped` / `missing`；`keys`：`[{type, comment, id}]`，`id` 是 base64 的末 12 位 |
| `bridge` | `{installed}` | |
| `tools` | `{installed, version, applied}` | tools 层（ADR-035）。`applied`：rootfs 里的戳与层一致（.deb 已装进 rootfs）；层在、还没装进去时为 `false`，原因看 `run/tools.failed` 与 `log/tools.log` |
| `layersRw` | bool | 只读挂载失败（`run/layers-rw`） |
| `foreignMounts` | string[] | rootfs 下壳没登记的挂载点，相对 rootfs（如 `/data`）；空数组 = 没有 |
| `port` | number \| null | DSH 网页端口 |
| `dshJsonStale` | bool | `run/dsh.json` 是旧记录 |
| `startedAt` | string \| null | `run/dsh.json` 的 `started_at` |
| `bootstrap` | string | `run/bootstrap.json` 的 `state` |
| `mode` | string | 访问模式 |
| `active` | string \| `null` | `active` 指针 |
| `layers` | `[{kind, dir, state, version, sha256, pinned, match}]` | `kind`：`node` / `dsh` / `ssh` / `bridge` / `tools`；`pinned` 是 `manifest.layers` 里钉的哈希；`match`：`true` / `false` / `null`（未登记）。层缺失时 `version` / `sha256` / `pinned` 都是 `null` |
| `inbox` | `[{name, size, mtime}]` | inbox 里的文件 |

**缺值一律 `null`**，不拿空串冒充「没有」；页面用 `?? '—'` 显示。

**不含 token**：`run/dsh.json` 只取 `port` 和 `started_at`。

### 5.3 `diag --json`

| 字段 | 类型 | 含义 |
|---|---|---|
| `schema` | `1` | 约定版本 |
| `subject` | `{root, rootfs, runtime}` | 被测对象；`runtime` 与 `status` 的同名字段同形（`{configured, actual, stale}`） |
| `evidence` | `[{key, mark, text}]` | `mark`：`ok` / `bad` / `na`。键依次是 `payload` / `dev/null` / `devpts` / `layers` / `mounts` / `version` / `port` / `tools`（`tools` 是可选层：没装是 `na`，层在但上次装进 rootfs 失败是 `bad` → `E-L1C-PKG-001`） |
| `hits` | `[{code, layer, status, title, fix, probe, expect}]` | 命中的错误码（`lib/errors.sh` 的字段） |
| `signatures` | `[{id, verdict, next}]` | 命中的组合签名 |
| `clean` | bool | 没命中任何已知问题 |
| `note` | string | 命中时是「只列命中的签名…」那句提示；没命中时是「没发现已知故障（表里任何一条都没命中）。」 |

退出码不变：0 没发现 / 1 命中 / 2 判读不了。退出码 2 时 stdout 是 `{"schema":1,"error":"…"}`。

### 5.4 壳实现时守的（已实现）

- 字符串值必须按 JSON 转义（`\`、`"`、控制字符）。自由文本里有引号和尖括号（探针命令、公钥注释、inbox 文件名），不能手拼。
  实现（2026-12-20 起）：`service.sh` 先在 shell 里把整份输出拼成一串「记录」（`S<TAB>文本` = 要转义的字符串，`R<TAB>原文` = 数字 / 布尔 / null / 标点），
  最后交给**一次 awk** 转成 JSON（`jr` / `js` / `jt` / `jn` / `jb` / `jsn` / `jcat` / `json_out`）。原来逐个字段 `$(j_str …)`，每个字符串都要起进程；设备上每个外部命令约 15 ms（2026-12-20 量过）。
  **不要用八进制范围写 `tr -d`**（`\000-\010` 这种）：真机的 toybox `tr` 不认，会把连字符 `-` 一起删掉（`0.3.0-rc.2` → `0.3.0rc.2`，2026-12-19 沙箱里用 `/system/bin` 的工具集跑出来的）；现在转义与去控制字符都在 awk 里做，不再用 `tr`。
  `json_field` / `json_num` / `json_bool` 改成单次 sed（印出第一个匹配就 `q`，不再接 `head -n1`）。
- **实测（2026-12-20）**：改前 = 设备上已装的 1.4.0.3 壳（逐字段 `$(j_str …)`），改后 = 记录流。
  沙箱里用 `/system/bin` 工具集、`strace -f -e trace=execve` 数起进程次数；设备上是 root 下各跑 10 次的均值（`/proc/uptime` 计时；设备上每个外部命令约 15 ms）。

  | 现场 | 命令 | 改前 | 改后 |
  |---|---|---|---|
  | 沙箱：2 把公钥、2 个 inbox 文件 | `status --json` | 258 次 | 57 次 |
  | 同上 | `diag --json` | 81 次 | 31 次 |
  | 同上 | `status`（文本） | 59 次 | 48 次 |
  | 沙箱：2 把公钥、8 个 inbox 文件（与设备一致） | `status --json` | 330 次 | 63 次 |
  | **设备**（真机 root，1 把公钥、8 个 inbox 文件） | `dsh-ctl status --json` | 4718～5120 ms | 1750～2138 ms |
  | 设备 | `diag --json` | 1697 ms | 902 ms |
  | 设备 | `dsh-ctl status`（文本） | 1535 ms | 1509 ms |

  三种输出的字节数改前改后一样（字段逐个对过；设备上 root 跑新旧两版，`status` 22 个顶层字段、`diag` 7 个顶层字段逐一相同）。
  旧实现每个条目（每把公钥、每个 inbox 文件）都要多起几个进程，条目越多越慢；设备上 `status --json` 从约 5.1 秒降到约 2.1 秒。
  剩下的 2.1 秒里，约 1.5 秒是文本版 `status` 也在用的采集函数与 `dsh-ctl` 自己的开销（读 `active`、查进程、读 `dsh.json`、版本闸门、cgroup 搬家），63 次起进程约 0.95 秒。
  要再快得动采集函数本身（文本版也会跟着变快），收益约 0.5 秒、风险不小，暂不做。
- 契约测试要覆盖：带引号、反斜杠、尖括号、非 ASCII、空格、连字符的文件名与注释。`tools/test-json.py`：
  stdout 严格是一行 JSON、标记行走 stderr、不含 token、字段逐个对、与文本版逐项交叉核对、`open` 的 URL 不带凭据；
  依次跑 dash、mksh，检测到 `/system/bin` 是 toybox 时再用**真机工具集**跑一遍，并比三份输出逐字段一致。
- 不带 `--json` 的文本输出保持原样，脚本和用户都还在用（14 个现场逐字对照过，`tools/test-diag.sh` / `test-service.sh` / `test-dsh-ctl.sh` 全绿）。
- `status --json` 经 `dsh-ctl` 时，cgroup 搬家报告改走 stderr，stdout 保持纯 JSON；`diag --json` 照旧只读、不搬、不记审计。
- 日志仍是文本：解析时跳过 `dsh-ctl` 的 `cgroup …` 前导行和 `DSH_SERVICE_…` 标记行；显示前把 `token=…`、`"token":"…"`、`Authorization: Bearer …` 打码。

## 6. 页面与仓库预览

**生产版 `webroot/index.html`**：单文件、无外链、不联网，已进模块包（`tools/build-module.py` 的 `ENTRIES`）。

- 在 Root 管理器里：走 `ksu.exec`，只发 §5.1 白名单里的命令（页面里用正则逐条放行，公钥临时文件只认页面自己刚登记的那一个）。
- 直接用浏览器打开：没有 `ksu.exec` → 只显示「这里没有 Root 管理器」的提示，**不读任何东西、不回退示例数据**。
- 页面不碰 token：`open` 只调 `dsh-ctl open`；日志显示前打码。
- **卡顿与白屏（2026-12-20）**：`ksu.exec` 是**同步**的 —— 调用期间 JS 线程停住，页面不能画、不能点。已证实：设备上的管理器 `me.yuki.fina` 2.0.6，反编译它的桥接类（混淆名 `zq7`），
  `exec(cmd, options, callbackName)` 在方法里就把命令跑完、拼好 `javascript: (function() { try { cb(errno, stdout, stderr); } catch(e) { console.error(e); } })();`，用 `View.post` 投给 WebView 之后才返回；
  JS 调 `addJavascriptInterface` 注入的方法本来就要等它返回。所以页面按同步处理，三条规矩：
  ① 每次调它之前先让出一帧（`paint()`：rAF + 60 ms 兜底），启动时先出骨架再读状态，不让首屏白到命令跑完；
  ② 翻页走缓存：同一份数据 5 秒内不重读（`FRESH_MS`），日志按「标签 + 行数」分别缓存；读的过程中翻到别的页，等这条回来再补读那一页；
  ③ 点「刷新」、做完动作（启停、授权）、离开超过 10 秒回到前台（`RESUME_MS`）才强制重读。诊断只在点「运行诊断」时跑。
  「关于」页的「自检」卡片显示页面自己量的数字：首帧时间、最近一条命令的往返 / 调用内 / 最大帧间隔、累计次数、最长一条（命令 + 往返 + 调用内），以及「同步 / 异步」的判定（**看最长那一条**，不看最近一条）—— 真机上每次卡多少毫秒看这几行，反馈卡的时候一起发来。
- 仓库预览：`design/webui/index.html` 跳到 `webroot/index.html?mock`，加载 `design/webui/mock.js` 的示例数据（菜单里可切场景：运行中 / 已停止 / 进程没了 / 诊断命中 / 启动失败；`?scene=hit&theme=dark` 指定起始场景与外观）。界面只有一份，改 UI 改 `webroot/index.html`。
- 页面自己的测试：`tools/test-webui.py` —— 静态检查（单文件、无外链、无 `fetch` / `WebSocket` / 绝对地址、注释成对）+ 把页面里的纯函数区原样抽出来在 Node 里跑（白名单放行 / 拒绝共几十条、打码、文本清洗、时间与数字）。

**已验（2026-12-19）**：无头浏览器里把 `ksu.exec` 桥到本机，在临时目录搭一个假的 `DSH_ROOT` 跑仓库里真的 `dsh-ctl`（真 `--json`，无垫片；`am` 用桩）：30 项全过 ——
总览 / 状态 / 诊断（干净、命中）/ 层 / 层详情 / SSH（授权成功、带 options 的被挡、临时文件已删）/ 日志（token 打码）/ 关于 / 停止 / 启动 / 打开；
带引号、反斜杠、尖括号、中文、连字符的公钥注释与 inbox 文件名按文本显示；全程页面与命令里没有 token；没有 JS 报错。
「不在管理器里」与仓库预览两种打开方式也各验过。

**已验（2026-12-20）**：无头浏览器里换一个**同步占住 JS 线程 300 ms 的假 `ksu.exec`**（数据取自沙箱里真壳的输出），把上面三条规矩跑了一遍，19 项全过 ——
第一帧就有骨架、第一次 exec 在骨架画出来之后才调；5 秒内来回翻 8 页一条命令都不多发、每翻一页立刻有内容；日志切标签读一次、切回来不重读；诊断进页面不跑、点按钮才跑；
刷新与停容器之后立刻重读；刚读完就切回前台不重读、离开超过 10 秒再切回来才重读；离开超过 5 秒再翻页会重读；读的过程中翻回首页会补读、页面停在首页；没有 JS 报错。
（这验的是页面逻辑；同步阻塞本身已在管理器 APK 里证实。）

**真机自检（2026-12-20 02:19 / 02:23，用户在管理器里打开「关于」页截图）**：首帧 38 ms；16 次调用里最长一条在 `ksu.exec(…)` 这一句里停了 **1617 ms**（`status --json`）；
小命令（`cat manifest.json`）往返 37～51 ms、调用内 36～49 ms —— 调用里停满了整个往返，同步成立。
第一版判定按「最近一条」给，最近一条常是这种几十毫秒的小命令，被误判成「异步」；已改成按最长一条判（真机再刷一次包才生效，不影响卡顿修复本身）。

**真机 WebView（2026-12-20，用户在设备上打开过）**：真 `ksu.exec` 回调正常、真 `/data/local/dsh` 读得到、总览与关于页显示正常；「打开 DSH」能拉起页面 —— 在这台设备上由 FinaSU 的 WebUI 活动接管，DSH 页面开在管理器的 WebView 里，不是单独的浏览器。
**还没逐页对过**：诊断 / 日志 / 层 / SSH 授权在真 WebView 里的显示；WebView 的深浅色（截图里是浅色）。

## 7. 待定与已定

### 7.1 「打开 DSH」怎么把登录交给浏览器（暂行方案甲，待拍板）

**问题。** DSH 的启动令牌（`run/dsh.json` 的 `token`，43 字符）是可复用的长期凭据。DSH 自己的文档这么写它：`loginUrl()` ——「owner-only login URL, reusable until the Host process restarts; **never persist or log it**」（`vendor/dsh/package/docs/subsystems/web-server.md`）。把它拼进 `am start -d` 恰好违反这一条：

1. 写进日志：`am` 的 stdout 回显整条 intent，ActivityManager 也在 logcat 记一行 `START u0 {… dat=http://127.0.0.1:PORT/?token=…}`。
2. 会被截走：隐式 intent（只给 action 和 data）由系统挑应用；没设默认浏览器时弹选择器，任何声明了 http 的应用都能接。
3. 留在浏览器历史里。

**「被扫到」的是两件事，要分开看。** WebUI 自己不开端口；扫描器能扫到的是 DSH 的回环端口，它现在就在，与 WebUI 无关，匿名访问只拿到 401 的「连接到此 Host」页。WebUI 会新增的是「长期令牌出现在 URL 和日志里」，这一条可以避免。

**方案。**

| | 做法 | 暴露面 | 代价 |
|---|---|---|---|
| 甲 | 打开时不带任何凭据：`http://127.0.0.1:PORT/` | 零 | 浏览器有 30 天 cookie 就直接进；没有就停在 DSH 登录页，要另一台已登录设备配对，或粘贴链接。首次麻烦 |
| 乙 | 一次性登录邀请：壳经桥接调 DSH 的 `remoteConnection.create()` 拿一次性凭据，再把「带这张邀请的登录地址」交给浏览器 | 长期令牌不出 root。交给浏览器的是一次性、有固定过期时间的凭据，用掉即失效 | 兑换地址的格式、桥接能不能调到 `create()`、只听回环的部署下邀请是否可用，三项都没有真机验证（见下）；桥接层没装时退到甲 |
| 丙 | 维持现状：长期令牌进 URL | 上面三条都有 | 不推荐：违反 DSH 自己的 never log |

**DSH 侧的依据（2026-12-20 逐条核对过 `vendor/dsh/package/docs`）。**

已证实：

- `ctx.remoteConnection` 是 `@Remote` 服务，标题是「Owner-authorized browser login through QR codes, private links, or pairing requests」（`subsystems/web-server.md`）。
- `create()`：「Authorize a new browser by generating a one-use login invitation; replaces any older invitation. @returns the invitation credential and its fixed expiry.」
  `status(id)` 只读邀请状态、不泄露凭据；`cancel(id)` 撤销没用过的邀请（撤销不会收回已经发出去的浏览器会话）。
- `ticketLifetimeMs` 是邀请有效期（`config-catalog.md` 的 `@deepseek-ai/dsh-client-remote-connection`），文档里**没给默认值**；兑换后的浏览器凭据默认 30 天（`cookieMaxAgeDays`）。
- 另有配对申请（`pairingRequests` + 批准 / 拒绝）：新浏览器自己申请，已登录的浏览器批准。

**撤回**：上一版这里写的「Host 页脚本处理 `?login=qr#<token>`：把凭据 POST 到 `/?login=qr`，204 后 `location.replace("./")`」——
`login=qr` 在仓库和 DSH 文档里都查不到出处（`grep -rn "login=qr"` 只命中本文自己），实现代码不在 vendor 包里。**带邀请的登录地址长什么样，目前不知道。**

没证实：① 桥接能不能调到 `create()` —— 桥接装配的是 web 客户端包（`cordis` + `dsh-api-gateway/client` + `dsh-client-store`），`remoteConnection` 属于 `client/remote-connection` 包，DSH 层里有没有这个包、桥接的 Context 能不能拿到这个服务，没验；
② `status(null)` 返回的「deployment availability」在只听回环的部署上是否可用，没验；③ 邀请有效期默认值，没出处。

风险（即便能用）：邀请也是 bearer 凭据，先兑换的人拿到 owner 会话（默认 30 天 cookie）；隐式 intent 仍可能被别的应用接走；`create()` 会顶掉上一张没用过的邀请；logcat 的 `START … dat=<地址>` 会记下带凭据的地址（壳不打印，logcat 那行免不了）。

**结论**：机制是 DSH 自己的正经流程，方向靠谱；但对我们这个用法三项没验，**第一版维持方案甲**。
方案甲加上 DSH 自带的配对申请，登录闭环本来就不需要 WebUI 传凭据：浏览器里没有登录时停在 DSH 自己的「连接到此 Host」页，在那里申请配对、到已登录的浏览器里批准。
要验方案乙按这个顺序：在设备上看 DSH 网页（已登录）里有没有「二维码 / 私密链接」入口、它给出的地址长什么样 → 看 DSH 层 `node_modules/@deepseek-ai/` 里有没有 `dsh-client-remote-connection` → 桥接里试调 `status(null)`。
页面这边与选哪个无关：页面只调 `dsh-ctl open`，不读 token；壳按选定的方案实现 `open`。

**当前实现：暂行方案甲。** 壳的 `open` 动词只把 `http://127.0.0.1:PORT/` 交给浏览器（`am start --user 0 -a android.intent.action.VIEW -d <地址>`），不带任何凭据；
没在运行 / 进程没了 / 没有端口记录时拒绝（退出码 60 / 60 / 30），不拉浏览器。页面上如实写了「不带登录信息：浏览器里已有登录就直接进，否则停在 DSH 自己的『连接到此 Host』页」。
方案乙等上面三项真机验证有结果、用户拍板再做。

### 7.2 标签页计数的语义（还没答）

现在是「页面栈深度」：总览是 1，每下钻一层 +1。

### 7.3 已定（2026-12-19）

- SSH 授权进第一版（§2.1 第 7 项）。
- 装层 / 自举暂时不做，看迭代（§2.3 第 13 项）。
- 壳出 `--json`（§5.2 / §5.3）。
- 「打开 DSH」先按方案甲实现（不带凭据），方案乙待真机验证后再定（§7.1）。
- （2026-12-20）核查后方案乙仍缺三项真机验证，维持方案甲；标签页计数语义用户没答，仍是「页面栈深度」（§7.2）。

## 8. 落地清单

已做（2026-12-19 / 2026-12-20，未提交）：

- 壳：`status --json`、`diag --json`、`open`（方案甲）；`dsh-ctl` 白名单与 `--json` 时的 cgroup 行改 stderr；文本输出逐字未变。
- 契约测试：`tools/test-json.py`（dash / mksh / 真机工具集），已接进门禁。
- 页面：`webroot/index.html`（生产版）+ `tools/test-webui.py`（已接进门禁）；`design/webui/mock.js` 与跳转页只服务仓库预览。
- 打包：`tools/build-module.py` 的 `ENTRIES` 加了 `webroot/index.html`，自检加了三条断言（webroot 下只有它、权限 644）。
- 文档：`manifest.json` 的 `module.name`（`tools/gen-version.py` 生成）、[module.md](module.md) 的条目表、本文。
- （2026-12-20）壳的 JSON 输出改记录流 + 单次 sed（§5.4，含实测数字）；页面先画后调 + 缓存 + 自检（§6），`tools/test-webui.py` 加了 7 条静态断言；§7.1 撤回无出处的兑换流程。

待做：

- **真机验**：管理器里打开 WebUI，逐页对照 `dsh-ctl` 的输出；起停各一次；SSH 授权一次；「打开 DSH」一次；确认页面上没有 token（§6「没验」）。
- **真机验卡顿**：已验（2026-12-20）：首帧就出骨架、约 2 秒出内容；自检数字见 §6「真机自检」。
- 方案乙（若拍板，且 §7.1 的三项先验过）：桥接层加「创建一次性登录邀请」的方法，壳的 `open` 改用它，桥接层没装时退到甲；抬桥接层版本。
- 版本：按 [versioning.md](./versioning.md) 抬（模块新增功能：功能位 +1）。
