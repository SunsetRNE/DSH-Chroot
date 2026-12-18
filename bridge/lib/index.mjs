#!/usr/bin/env node
// dsh-bridge —— 容器里的 Node 桥接：应用经 SSH 的 stdin/stdout 跟它说话（按行 JSON-RPC 2.0）。
//
//   请求（应用 → 桥接）：{"id":1,"method":"initialize","params":{}}
//   响应（桥接 → 应用）：{"id":1,"result":{…}} / {"id":1,"error":{"code":…,"message":…}}
//   通知（桥接 → 应用）：{"method":"session/event","params":{…}}（没有 id）
//
// 一次 SSH 连接一个桥接进程；DSH 的 web 必须在跑（壳把 {port, token} 写在容器里的
// /run/dsh-chroot/dsh.json，0600）。日志一律走 stderr，stdout 只有协议帧。
import { createDshClient, readDsn } from './dsh-client.mjs'

const VERSION = '1.0.1'
const DEFAULT_DSN = '/run/dsh-chroot/dsh.json'

const log = (...a) => {
  process.stderr.write('[dsh-bridge] ' + a.map((x) => (typeof x === 'string' ? x : String(x?.stack ?? x))).join(' ') + '\n')
}
const stringify = (value) => JSON.stringify(value, (_k, v) => (typeof v === 'bigint' ? v.toString() : v))
const send = (msg) => { process.stdout.write(stringify(msg) + '\n') }
const notify = (method, params) => send({ method, params })
const reply = (id, result) => send({ id, result })
const fail = (id, code, message, data) => send({ id, error: data === undefined ? { code, message } : { code, message, data } })

class RpcError extends Error {
  constructor(code, message, data) {
    super(message)
    this.code = code
    this.data = data
  }
}
const invalid = (message) => new RpcError(-32602, message)
/** DSH 业务上拒绝了这次调用（RemoteResult 的 error 分支）。 */
const remoteError = (error) => new RpcError(
  -32001,
  String(error?.message ?? 'DSH 拒绝了这次调用'),
  error?.code !== undefined ? { code: error.code } : undefined,
)

const dsnArg = process.argv.indexOf('--dsn')
const dsnFile = dsnArg > 0 && process.argv[dsnArg + 1] ? process.argv[dsnArg + 1] : (process.env.DSH_BRIDGE_DSN ?? DEFAULT_DSN)

// ---------------------------------------------------------------- 连接与重连
let client = null
let connecting = null
let listUnsub = null
/** 上一次发给应用的 session/list（序列化后）。DSH 的列表 store 在内容没变时也会通知订阅者，原样转发等于刷屏。 */
let lastListText = ''
let lost = false
let retry = 0
let closing = false
/** sessionId → { reference, session, eventSource, unsubs } */
const opened = new Map()
/** 应用打开过的会话：重连后要重新 retain。 */
const wanted = new Set()

function listPayload(sessions) {
  const s = sessions.list.getSnapshot()
  return {
    phase: s.phase,
    items: s.ids.map((id) => {
      const row = s.byId[id] ?? { id }
      return {
        id,
        title: row.title ?? null,
        displayTitle: row.displayTitle ?? id,
        cwd: row.cwd ?? null,
        parentId: row.parentId ?? null,
        running: !!row.running,
        blank: !!row.blank,
        updatedAt: row.updatedAt ?? 0,
      }
    }),
  }
}

async function connectNow() {
  const { base, token } = readDsn(dsnFile)
  const c = await createDshClient({ base, token, onLost: handleLost })
  lastListText = ''
  listUnsub = c.sessions.list.subscribe(() => {
    const payload = listPayload(c.sessions)
    const text = stringify(payload)
    if (text === lastListText) return
    lastListText = text
    notify('session/list', payload)
  })
  client = c
  lost = false
  retry = 0
  return c
}

function ensureClient() {
  if (client) return Promise.resolve(client)
  if (!connecting) connecting = connectNow().finally(() => { connecting = null })
  return connecting
}

function dropOpened() {
  for (const entry of opened.values()) {
    for (const off of entry.unsubs) { try { off() } catch { /* 已经断了 */ } }
    try { entry.reference.release() } catch { /* 已经断了 */ }
  }
  opened.clear()
}

function handleLost() {
  if (lost || closing) return
  lost = true
  client = null
  if (listUnsub) { try { listUnsub() } catch { /* 已经断了 */ } }
  listUnsub = null
  dropOpened()
  notify('connection/status', { state: 'lost' })
  scheduleReconnect()
}

function scheduleReconnect() {
  if (closing) return
  const delay = Math.min(30000, 1000 * 2 ** retry)
  retry += 1
  setTimeout(async () => {
    if (closing || client) return
    try {
      await ensureClient()
      notify('connection/status', { state: 'ready' })
      for (const id of wanted) {
        try {
          const entry = await openSession(id)
          notify('session/event', { sessionId: id, reopened: true, revision: entry.eventSource.getSnapshot().revision, hasMore: entry.eventSource.getSnapshot().hasMore, change: entry.eventSource.getSnapshot().change })
        } catch (error) {
          notify('session/error', { sessionId: id, message: String(error?.message ?? error) })
        }
      }
    } catch (error) {
      notify('connection/status', { state: 'retrying', detail: String(error?.message ?? error) })
      scheduleReconnect()
    }
  }, delay)
}

async function openSession(sessionId) {
  const c = await ensureClient()
  const existing = opened.get(sessionId)
  if (existing) return existing
  const reference = c.sessions.retain(sessionId, { source: 'bridge' })
  try {
    await reference.ready
  } catch (error) {
    reference.release()
    throw error
  }
  const { session, eventSource } = reference.binding
  const snapshot = session.getSnapshot()
  if (snapshot.openState === 'error') {
    reference.release()
    throw remoteError(snapshot.openError ?? { message: '会话打不开' })
  }
  const entry = { reference, session, eventSource, unsubs: [], lastStatusText: '' }
  entry.unsubs.push(eventSource.subscribe(() => {
    const w = eventSource.getSnapshot()
    notify('session/event', { sessionId, revision: w.revision, hasMore: w.hasMore, change: w.change })
  }))
  entry.unsubs.push(session.subscribe(() => {
    const snapshot = session.getSnapshot()
    const text = stringify({ sessionId, snapshot })
    if (text === entry.lastStatusText) return
    entry.lastStatusText = text
    notify('session/status', { sessionId, snapshot })
  }))
  opened.set(sessionId, entry)
  wanted.add(sessionId)
  return entry
}

function needId(p) {
  if (typeof p.sessionId !== 'string' || p.sessionId === '') throw invalid('sessionId 不能为空')
  return p.sessionId
}

async function shutdown(code) {
  if (closing) return
  closing = true
  if (listUnsub) { try { listUnsub() } catch { /* 忽略 */ } }
  dropOpened()
  if (client) { try { await client.dispose() } catch { /* 忽略 */ } }
  process.exit(code)
}

// ---------------------------------------------------------------- 方法表
const methods = {
  async initialize() {
    await ensureClient()
    return {
      serverInfo: { name: 'dsh-bridge', version: VERSION },
      capabilities: { streaming: true, cancel: true, attachments: false },
    }
  },

  async 'session/list'() {
    return listPayload((await ensureClient()).sessions)
  },

  async 'session/create'(p) {
    const opts = {}
    if (typeof p.cwd === 'string' && p.cwd !== '') opts.cwd = p.cwd
    if (typeof p.agentPreset === 'string' && p.agentPreset !== '') opts.agentPreset = p.agentPreset
    try {
      return { sessionId: await (await ensureClient()).sessions.create(opts) }
    } catch (error) {
      throw remoteError(error?.rpcError ?? error)
    }
  },

  async 'session/open'(p) {
    const id = needId(p)
    const entry = await openSession(id)
    return { sessionId: id, snapshot: entry.session.getSnapshot(), window: entry.eventSource.getSnapshot() }
  },

  async 'session/prompt'(p) {
    const id = needId(p)
    const text = typeof p.text === 'string' ? p.text : ''
    if (text === '') throw invalid('text 不能为空')
    const mode = p.mode === 'steer' ? 'steer' : 'queue'
    const entry = await openSession(id)
    const handle = entry.session.beginSubmission({ mode, text, attachments: [] })
    let res
    try {
      res = await entry.session.prompt([{ type: 'text', text }], mode, undefined, handle.requestId)
    } catch (error) {
      handle.abandon()
      throw error
    }
    if (!res.ok) throw remoteError(res.error)
    return { accepted: true, requestId: handle.requestId }
  },

  async 'session/cancel'(p) {
    const entry = await openSession(needId(p))
    const res = await entry.session.cancel()
    if (!res.ok) throw remoteError(res.error)
    return { accepted: true }
  },

  async 'session/rename'(p) {
    const title = typeof p.title === 'string' ? p.title : ''
    if (title === '') throw invalid('title 不能为空')
    const entry = await openSession(needId(p))
    const res = await entry.session.rename(title)
    if (!res.ok) throw remoteError(res.error)
    return res.value
  },

  async 'session/older'(p) {
    const id = needId(p)
    const entry = await openSession(id)
    await entry.session.loadOlder()
    return { sessionId: id, window: entry.eventSource.getSnapshot() }
  },

  async 'session/close'(p) {
    const id = needId(p)
    const entry = opened.get(id)
    if (entry) {
      for (const off of entry.unsubs) { try { off() } catch { /* 忽略 */ } }
      try { entry.reference.release() } catch { /* 忽略 */ }
      opened.delete(id)
    }
    wanted.delete(id)
    return { closed: true }
  },

  async shutdown() {
    setImmediate(() => { void shutdown(0) })
    return { bye: true }
  },
}

// ---------------------------------------------------------------- 协议循环
// stdin 关了（SSH 断开 / 管道结束）不等于手里的活干完了：等在途请求都回了再退。
let inFlight = 0
let stdinEnded = false
function maybeExit() {
  if (stdinEnded && inFlight === 0) void shutdown(0)
}

async function handleLine(line) {
  let msg
  try {
    msg = JSON.parse(line)
  } catch {
    fail(null, -32700, '不是 JSON')
    return
  }
  if (msg === null || typeof msg !== 'object' || typeof msg.method !== 'string') return
  const { id, method } = msg
  const params = msg.params !== null && typeof msg.params === 'object' ? msg.params : {}
  if (id === undefined || id === null) {
    if (method === 'shutdown') void shutdown(0)
    return
  }
  const fn = methods[method]
  if (!fn) {
    fail(id, -32601, `未知方法 ${method}`)
    return
  }
  inFlight += 1
  try {
    reply(id, await fn(params))
  } catch (error) {
    if (error instanceof RpcError) fail(id, error.code, error.message, error.data)
    else {
      log('方法出错', method, error)
      fail(id, -32000, String(error?.message ?? error))
    }
  } finally {
    inFlight -= 1
    maybeExit()
  }
}

let buffer = ''
process.stdin.setEncoding('utf8')
process.stdin.on('data', (chunk) => {
  buffer += chunk
  let i
  while ((i = buffer.indexOf('\n')) >= 0) {
    const line = buffer.slice(0, i).trim()
    buffer = buffer.slice(i + 1)
    if (line !== '') void handleLine(line)
  }
})
process.stdin.on('end', () => {
  stdinEnded = true
  maybeExit()
})
process.on('uncaughtException', (error) => { log('未捕获异常', error) })
process.on('unhandledRejection', (reason) => { log('未处理的拒绝', reason) })
