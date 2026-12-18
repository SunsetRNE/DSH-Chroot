// 桥接单测用的假 dsh-client —— tools/test-bridge.mjs 把它拷到 index.mjs 旁边，顶替真的 ./dsh-client.mjs。
// 只实现 bridge/lib/index.mjs 用到的那一面：sessions.list / retain / create、SessionFace、eventSource、dispose。
//
// 行为开关（环境变量）：
//   FAKE_PRELOAD=id:标题,id2:标题2   预置会话（标题留空则 title=null）
//   FAKE_PRELOAD_BIGINT=1            updatedAt 用 BigInt（测 JSON 序列化）
//   FAKE_CONNECT_FAIL=2,3            第 N 次 createDshClient 抛错（测重连退避）
//   FAKE_CONNECT_DELAY_MS            连接耗时
//   FAKE_CREATE=rpc|plain            session/create 抛错（带 / 不带 rpcError）
//   FAKE_RETAIN=slow                 retain 的 ready 延迟（FAKE_RETAIN_DELAY_MS）
//   FAKE_REOPEN_FAIL=1               丢过连接之后 retain 一律失败（重连后打不开）
//   FAKE_OPEN_STATE=error            会话快照 openState=error
//   FAKE_PROMPT=reject|throw|slow    prompt 的三种坏法（FAKE_PROMPT_DELAY_MS）
//   FAKE_CANCEL=reject / FAKE_RENAME=reject
// 控制通道（FAKE_CONTROL_ADDR=127.0.0.1:<端口>，测试进程当服务端）：一行一个命令 —— lost / list / status <id>
// 副作用往 stderr 打 `[fake] …`，测试据此断言 abandon / release / dispose / retain。
import net from 'node:net'
import { readFileSync } from 'node:fs'

const env = process.env
const log = (...a) => process.stderr.write('[fake] ' + a.join(' ') + '\n')
const delay = (ms) => new Promise((r) => setTimeout(r, ms))

export function readDsn(file) {
  const dsn = JSON.parse(readFileSync(file, 'utf8'))
  log('readDsn', file, String(dsn.port), String(dsn.token))
  return { base: `http://127.0.0.1:${dsn.port}/`, token: dsn.token }
}

let createCount = 0
let lostSeen = false
let current = null
const failOn = (env.FAKE_CONNECT_FAIL ?? '').split(',').filter(Boolean)

export async function createDshClient({ base, token, onLost }) {
  createCount += 1
  log('create', String(createCount), base, token)
  if (failOn.includes(String(createCount))) {
    log('create-fail', String(createCount))
    throw new Error('假连接失败 #' + createCount)
  }
  await delay(Number(env.FAKE_CONNECT_DELAY_MS ?? 0))
  current = makeClient({ onLost })
  return current
}

function makeClient({ onLost }) {
  let seq = 0
  let nextId = 0
  const listState = { phase: 'ready', ids: [], byId: {} }
  const listSubs = new Set()
  const store = new Map()

  const emitList = (times = 1) => {
    for (let i = 0; i < times; i += 1) for (const fn of [...listSubs]) fn(listState)
  }
  const addRow = (id, patch = {}) => {
    const row = {
      id,
      title: null,
      displayTitle: id,
      cwd: null,
      parentId: null,
      running: false,
      blank: true,
      updatedAt: env.FAKE_PRELOAD_BIGINT === '1' ? 1700000000000n : 1700000000000,
      ...patch,
    }
    listState.ids.push(id)
    listState.byId[id] = row
    return row
  }

  function makeSession(id, row) {
    const state = {
      openState: 'open',
      running: false,
      promptError: null,
      lastAgentError: null,
      pendingSubmissions: [],
      blank: true,
      awaitingFirstTurn: true,
    }
    if (env.FAKE_OPEN_STATE === 'error') {
      state.openState = 'error'
      state.openError = { code: 'OPEN_FAILED', message: '会话打不开' }
    }
    const win = { entries: [], hasMore: false, revision: 0, change: null }
    const statusSubs = new Set()
    const eventSubs = new Set()
    const emitStatus = () => { for (const fn of [...statusSubs]) fn(state) }
    const push = (entry) => {
      win.entries.push(entry)
      win.revision += 1
      win.change = { kind: 'append', entries: [entry] }
      for (const fn of [...eventSubs]) fn(win)
    }
    const session = {
      getSnapshot: () => state,
      subscribe(fn) { statusSubs.add(fn); return () => statusSubs.delete(fn) },
      beginSubmission({ mode, text, attachments }) {
        log('beginSubmission', id, mode, JSON.stringify(text), JSON.stringify(attachments))
        const requestId = 'req-' + (++seq)
        state.pendingSubmissions = [...state.pendingSubmissions, requestId]
        emitStatus()
        return {
          requestId,
          abandon() {
            log('abandon', id, requestId)
            state.pendingSubmissions = state.pendingSubmissions.filter((r) => r !== requestId)
            emitStatus()
          },
        }
      },
      async prompt(parts, mode, signal, requestId) {
        log('prompt', id, mode, JSON.stringify(parts), String(requestId))
        if (env.FAKE_PROMPT === 'throw') throw new Error('prompt exploded')
        if (env.FAKE_PROMPT === 'reject') return { ok: false, error: { code: 'TURN_BUSY', message: '上一轮还在跑' } }
        if (env.FAKE_PROMPT === 'slow') await delay(Number(env.FAKE_PROMPT_DELAY_MS ?? 300))
        state.pendingSubmissions = state.pendingSubmissions.filter((r) => r !== requestId)
        state.running = true
        state.blank = false
        state.awaitingFirstTurn = false
        row.running = true
        row.blank = false
        if (row.title === null) {
          row.title = String(parts?.[0]?.text ?? '').slice(0, 12)
          row.displayTitle = row.title
        }
        emitStatus()
        emitList(2) // 真 store 在内容没变时也会通知：故意多发一次
        push({ type: 'event', event: { type: 'turn/start', seq: ++seq } })
        push({ type: 'event', event: { type: 'user/message', seq: ++seq, data: { text: parts?.[0]?.text } } })
        push({ type: 'transient', event: { type: 'assistant/live-chunk', seq: seq + 0.5, data: { chunk: { type: 'text-delta', text: '你' } } } })
        push({ type: 'transient', event: { type: 'assistant/live-chunk', seq: seq + 0.6, data: { chunk: { type: 'text-delta', text: '好' } } } })
        win.revision += 1
        win.change = { kind: 'settle-assistant' }
        for (const fn of [...eventSubs]) fn(win)
        push({ type: 'event', event: { type: 'assistant/message', seq: ++seq, data: { text: '你好' } } })
        push({ type: 'event', event: { type: 'turn/end', seq: ++seq } })
        state.running = false
        row.running = false
        emitStatus()
        emitList()
        return { ok: true, value: { accepted: true } }
      },
      async cancel() {
        log('cancel', id)
        return env.FAKE_CANCEL === 'reject'
          ? { ok: false, error: { code: 'NOT_RUNNING', message: '没有在跑的轮次' } }
          : { ok: true, value: {} }
      },
      async rename(title) {
        log('rename', id, title)
        if (env.FAKE_RENAME === 'reject') return { ok: false, error: { code: 'RENAME_FAILED', message: '改名失败' } }
        row.title = title
        row.displayTitle = title
        emitList()
        return { ok: true, value: { title, seq: ++seq } }
      },
      async loadOlder() {
        log('loadOlder', id)
        const entry = { type: 'event', event: { type: 'user/message', seq: ++seq, data: { text: '更早的一条' } } }
        win.entries.unshift(entry)
        win.revision += 1
        win.change = { kind: 'prepend', entries: [entry] }
        for (const fn of [...eventSubs]) fn(win)
      },
    }
    const eventSource = {
      getSnapshot: () => win,
      subscribe(fn) { eventSubs.add(fn); return () => eventSubs.delete(fn) },
    }
    return { session, eventSource, emitStatus }
  }

  const sessions = {
    list: {
      getSnapshot: () => listState,
      subscribe(fn) { listSubs.add(fn); return () => listSubs.delete(fn) },
    },
    retain(id, opts) {
      log('retain', id, JSON.stringify(opts ?? null))
      const s = store.get(id)
      const reopenFail = lostSeen && env.FAKE_REOPEN_FAIL === '1'
      // 真实现的形状：binding 挂在引用对象上，ready 是「绑定就绪」的 Promise（桥接先 await ready 再取 binding）
      const binding = s ? { sessionId: id, session: s.session, eventSource: s.eventSource } : undefined
      return {
        binding,
        ready: (async () => {
          if (!s) throw new Error('unknown session ' + id)
          if (reopenFail) throw new Error('reopen failed ' + id)
          if (env.FAKE_RETAIN === 'slow') await delay(Number(env.FAKE_RETAIN_DELAY_MS ?? 200))
          return binding
        })(),
        release() { log('release', id) },
      }
    },
    async create(opts) {
      log('create-session', JSON.stringify(opts ?? null))
      if (env.FAKE_CREATE === 'rpc') {
        throw Object.assign(new Error('create failed'), { rpcError: { code: 'SESSION_CREATE_FAILED', message: '创建失败' } })
      }
      if (env.FAKE_CREATE === 'plain') throw new Error('boom')
      const id = 'session-' + (++nextId)
      const row = addRow(id, { cwd: opts?.cwd ?? null })
      store.set(id, makeSession(id, row))
      emitList()
      return id
    },
  }

  for (const spec of (env.FAKE_PRELOAD ?? '').split(',').filter(Boolean)) {
    const [id, title = ''] = spec.split(':')
    const row = addRow(id, { title: title || null, displayTitle: title || id, blank: false })
    store.set(id, makeSession(id, row))
  }

  return {
    sessions,
    emitList,
    emitStatus(id) { store.get(id)?.emitStatus() },
    lost() {
      log('lost')
      lostSeen = true
      onLost?.()
    },
    async dispose() { log('dispose') },
  }
}

if (env.FAKE_CONTROL_ADDR) {
  // 控制通道走 TCP（测试进程当服务端）。别用 child 的 fd 管道 + createReadStream：
  // Node 26（实测 v26.13.1）上只要有一个「流式」的 fd ReadStream 活着，process.exit() 就挂住不返回。
  const [host, port] = env.FAKE_CONTROL_ADDR.split(':')
  const sock = net.connect(Number(port), host)
  sock.setEncoding('utf8')
  sock.on('data', (chunk) => {
    for (const line of chunk.split('\n')) {
      const [cmd, arg] = line.trim().split(' ')
      if (cmd === 'lost') current?.lost()
      else if (cmd === 'list') current?.emitList()
      else if (cmd === 'status') current?.emitStatus(arg)
    }
  })
  sock.on('error', () => { /* 测试进程关了 */ })
}
