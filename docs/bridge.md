# 桥接（dsh-bridge）

> 容器里的一个 Node 进程：把 DSH 的 web 客户端包装配起来，对应用暴露**我们自己的**按行 JSON-RPC 接口。
> 应用经 SSH 调它：`ssh root@127.0.0.1 dsh-bridge`（[ADR-034](./decisions.md)）。DSH 的内部 API 只出现在桥接里。

---

## 1. 形态

| 项 | 值 |
|---|---|
| 入口 | 容器里 `/usr/local/bin/dsh-bridge` → `/opt/dsh/bridge/dsh-bridge`（壳起的符号链接；层 ro 挂载） |
| 进程 | 一次 SSH 连接一个进程，不是常驻服务；stdin/stdout 是协议通道，stderr 是日志 |
| 依赖 | DSH 层的 Node 26 与 `@deepseek-ai/*` 客户端包；bridge 层自带的 `@deepseek-ai/dsh-client-store` + `zustand` + `immer` |
| 连接信息 | 壳在 DSH 就绪后写的 `/run/dsh-chroot/dsh.json`（0600）：`{"port":…,"token":"…"}`；可用 `--dsn <文件>` 或 `DSH_BRIDGE_DSN` 换路径 |

## 2. 协议

按行 JSON-RPC 2.0（一行一个 JSON）：

```
→ {"id":1,"method":"session/list","params":{}}          应用发给桥接的请求
← {"id":1,"result":{"phase":"ready","items":[…]}}        成功
← {"id":1,"error":{"code":-32001,"message":"…","data":{"code":"…"}}}   失败
← {"method":"session/event","params":{…}}                桥接主动发给应用的通知（没有 id）
```

错误码：`-32700` 不是 JSON · `-32601` 未知方法 · `-32602` 参数不对 · `-32001` DSH 业务上拒绝了（`data.code` 是 DSH 的错误码）· `-32000` 桥接自己的错。

### 请求

| 方法 | 参数 | 结果 |
|---|---|---|
| `initialize` | — | `{serverInfo:{name,version}, capabilities:{streaming,cancel,attachments}}`；第一次调用时连 DSH |
| `session/list` | — | `{phase, items:[{id,title,displayTitle,cwd,parentId,running,blank,updatedAt}]}` |
| `session/create` | `{cwd?, agentPreset?}` | `{sessionId}` |
| `session/open` | `{sessionId}` | `{sessionId, snapshot, window:{entries,hasMore,revision,change}}` —— 打开会话（retain + 等历史就绪） |
| `session/prompt` | `{sessionId, text, mode?}` | `{accepted:true, requestId}`；`mode` 是 `queue`（默认）或 `steer` |
| `session/cancel` | `{sessionId}` | `{accepted:true}` —— 取消正在跑的这一轮 |
| `session/rename` | `{sessionId, title}` | `{title, seq}` |
| `session/older` | `{sessionId}` | `{sessionId, window}` —— 再往前取一页历史 |
| `session/close` | `{sessionId}` | `{closed:true}` —— 释放引用 |
| `shutdown` | — | `{bye:true}`，然后退出 |

### 通知

| 方法 | 参数 | 何时 |
|---|---|---|
| `session/event` | `{sessionId, revision, hasMore, change}` | 会话事件窗口变了。`change` 是增量：`replace` / `prepend` / `append`（带 `entries`）或 `settle-assistant`（一次流式尝试落定） |
| `session/status` | `{sessionId, snapshot}` | 会话状态变了（`running`、`openState`、`promptError`、`pendingSubmissions` …）。内容变了才发，快照没变不重复发 |
| `session/list` | `{phase, items}` | 会话列表变了。同上：内容变了才发 |
| `connection/status` | `{state, detail?}` | `lost` / `ready` / `retrying`：与 DSH 的连接断了、回来了、还在重试 |
| `session/error` | `{sessionId, message}` | 重连后某个已打开的会话打不开了 |

事件条目两种：`{type:"event", event}` 是持久事件（`turn/start`、`user/message`、`assistant/message`、`turn/end` …，带 `seq`）；
`{type:"transient", event}` 是流式增量（`assistant/live-chunk`，带 `attemptId` / `chunk`），落定后由 `settle-assistant` 换成持久事件。

## 3. 例子

```
$ ssh root@127.0.0.1 dsh-bridge
{"id":1,"method":"initialize"}
{"id":1,"result":{"serverInfo":{"name":"dsh-bridge","version":"1.0.1"},…}}
{"id":2,"method":"session/create","params":{}}
{"id":2,"result":{"sessionId":"session-…"}}
{"id":3,"method":"session/prompt","params":{"sessionId":"session-…","text":"你好"}}
{"id":3,"result":{"accepted":true,"requestId":"…"}}
{"method":"session/event","params":{"sessionId":"session-…","change":{"kind":"append","entries":[…]}}}
…
```

## 4. 边界与已知限制

- 附件上传、工作区管理（建 / 删 / 改名工作区）第一版不做；文件直接走 SFTP。
- 断线重连：mux WebSocket 断了之后 API peer 就没了，桥接重新 `/connect`、重建 Context、重新打开应用开过的会话（发 `session/event` 带 `reopened:true`）。
- 桥接以 root 跑（SSH 就是 root）；它能做的事等于容器里的 root。
- DSH 的客户端包升级后，装配顺序与三处垫片（WebSocket 客户端、浏览器包装载器、cookie 罐）可能要跟着改 —— 换基线时重跑真机冒烟。
- 2026-12-17 真机：到 `turn/end` 都验过；模型那一步因设备没配 DeepSeek API Key 报 `MISSING_CREDENTIAL`，助手回复的文本没验到。
