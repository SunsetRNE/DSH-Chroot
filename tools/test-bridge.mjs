#!/usr/bin/env node
// tools/test-bridge.mjs —— 桥接层（bridge/）的单元测试：node --test tools/test-bridge.mjs
//
// 不装真包、不联网、不起容器：
//   · ws.mjs          对着一个用 node:http + 手写帧搭的假 WebSocket 服务端
//   · dsh-client.mjs  用临时目录里的桩包（cordis / 连接包 / 浏览器格式的插件包）走真实的装配与三处垫片
//   · index.mjs       把 index.mjs 原样拷到临时目录，旁边放一个假 dsh-client.mjs，按行 JSON-RPC 对谈
// 断言用 node:assert/strict；任何一个用例失败，进程以非 0 退出（门禁靠它）。
import { test, describe } from 'node:test'
import assert from 'node:assert/strict'
import http from 'node:http'
import net from 'node:net'
import { createHash, randomBytes } from 'node:crypto'
import { spawn } from 'node:child_process'
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'
import { createWebSocket } from '../bridge/lib/ws.mjs'
import { readDsn } from '../bridge/lib/dsh-client.mjs'

const HERE = dirname(fileURLToPath(import.meta.url))
const ROOT = resolve(HERE, '..')
const BRIDGE_LIB = join(ROOT, 'bridge', 'lib')
const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'

// ------------------------------------------------------------------ 小工具
const sleep = (ms) => new Promise((r) => setTimeout(r, ms))
const count = (text, needle) => text.split(needle).length - 1

function withTimeout(promise, ms, label) {
  let timer
  const guard = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`超时 ${ms}ms：${label}`)), ms)
  })
  return Promise.race([promise, guard]).finally(() => clearTimeout(timer))
}

async function waitFor(predicate, ms = 4000, label = '条件成立') {
  const deadline = Date.now() + ms
  while (!predicate()) {
    if (Date.now() > deadline) throw new Error(`超时 ${ms}ms：${label}`)
    await sleep(10)
  }
}

function once(target, type, ms = 4000) {
  return withTimeout(new Promise((r) => target.addEventListener(type, r, { once: true })), ms, `等 ${type}`)
}

/** createDshClient 一有 sessions 服务就 resolve，不等 mux 连接开好；要用到连接时先等它开。 */
async function muxOpen(client) {
  if (client.ctx.mux.readyState !== 1) await once(client.ctx.mux, 'open')
  return client.ctx.mux
}

function writeFiles(root, files) {
  for (const [rel, content] of Object.entries(files)) {
    const p = join(root, rel)
    mkdirSync(dirname(p), { recursive: true })
    writeFileSync(p, content)
  }
}

// ------------------------------------------------------------------ 假 WebSocket 服务端（手写帧）
function serverFrame(opcode, payload, { fin = true, mask = false } = {}) {
  const body = Buffer.from(payload)
  const len = body.length
  let header
  if (len < 126) {
    header = Buffer.alloc(2)
    header[1] = len
  } else if (len < 65536) {
    header = Buffer.alloc(4)
    header[1] = 126
    header.writeUInt16BE(len, 2)
  } else {
    header = Buffer.alloc(10)
    header[1] = 127
    header.writeBigUInt64BE(BigInt(len), 2)
  }
  header[0] = (fin ? 0x80 : 0) | opcode
  if (!mask) return Buffer.concat([header, body])
  const key = randomBytes(4)
  header[1] |= 0x80
  const masked = Buffer.from(body.map((b, i) => b ^ key[i & 3]))
  return Buffer.concat([header, key, masked])
}

/** 客户端发来的帧：必须带掩码（RFC 6455 §5.3），这里解出来。 */
function decodeFrames(buffer) {
  const frames = []
  while (buffer.length >= 2) {
    const fin = (buffer[0] & 0x80) !== 0
    const opcode = buffer[0] & 0x0f
    const masked = (buffer[1] & 0x80) !== 0
    let len = buffer[1] & 0x7f
    let offset = 2
    if (len === 126) {
      if (buffer.length < 4) break
      len = buffer.readUInt16BE(2)
      offset = 4
    } else if (len === 127) {
      if (buffer.length < 10) break
      len = Number(buffer.readBigUInt64BE(2))
      offset = 10
    }
    if (!masked) throw new Error('客户端发来的帧没有掩码')
    if (buffer.length < offset + 4 + len) break
    const key = buffer.subarray(offset, offset + 4)
    const payload = Buffer.from(buffer.subarray(offset + 4, offset + 4 + len).map((b, i) => b ^ key[i & 3]))
    frames.push({ fin, opcode, payload })
    buffer = buffer.subarray(offset + 4 + len)
  }
  return { frames, rest: buffer }
}

function makeServerConn(req, socket, head) {
  const conn = {
    req,
    socket,
    frames: [],
    raw: head && head.length ? Buffer.from(head) : Buffer.alloc(0),
    consumed: 0,
    waiters: [],
  }
  const pump = () => {
    const { frames, rest } = decodeFrames(conn.raw)
    conn.raw = rest
    for (const frame of frames) {
      conn.frames.push(frame)
      const index = conn.frames.length - 1
      for (const w of [...conn.waiters]) {
        if (w.predicate(frame)) {
          conn.waiters.splice(conn.waiters.indexOf(w), 1)
          conn.consumed = index + 1 // 排队等来的帧也算取走：下一次 nextFrame 从它后面找
          w.resolve(frame)
        }
      }
    }
  }
  conn.send = (opcode, payload, opts) => socket.write(serverFrame(opcode, payload, opts))
  conn.writeRaw = (buf) => socket.write(buf)
  /** 按到达顺序取下一帧满足条件的客户端帧（已取过的不会重复给）。 */
  conn.nextFrame = (predicate = () => true, ms = 4000) => {
    for (let i = conn.consumed; i < conn.frames.length; i += 1) {
      if (predicate(conn.frames[i])) {
        conn.consumed = i + 1
        return Promise.resolve(conn.frames[i])
      }
    }
    return withTimeout(new Promise((r) => conn.waiters.push({ predicate, resolve: r })), ms, '等服务端收到帧')
  }
  socket.on('data', (chunk) => {
    conn.raw = Buffer.concat([conn.raw, chunk])
    pump()
  })
  socket.on('error', () => { /* 对端走了 */ })
  pump()
  return conn
}

async function listen(server) {
  await new Promise((r) => server.listen(0, '127.0.0.1', r))
  return server.address().port
}

/** 只做 WebSocket 的服务端：accept=false 回错的 Sec-WebSocket-Accept；status≠101 当普通 HTTP 回应。 */
async function startWsServer({ accept = true, status = 101 } = {}) {
  const conns = []
  const server = http.createServer((req, res) => {
    res.writeHead(status === 101 ? 401 : status, { connection: 'close' })
    res.end()
  })
  server.on('upgrade', (req, socket, head) => {
    if (status !== 101) {
      // 不升级：按普通 HTTP 回应（客户端该收到 'response' 而不是 'upgrade'）
      socket.write(`HTTP/1.1 ${status} Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n`)
      socket.end()
      return
    }
    const key = req.headers['sec-websocket-key']
    const value = accept ? createHash('sha1').update(key + WS_GUID).digest('base64') : 'wrong'
    socket.write(['HTTP/1.1 101 Switching Protocols', 'Upgrade: websocket', 'Connection: Upgrade', `Sec-WebSocket-Accept: ${value}`, '', ''].join('\r\n'))
    conns.push(makeServerConn(req, socket, head))
  })
  const port = await listen(server)
  return {
    conns,
    url: (p = '/api/remote.mux') => `ws://127.0.0.1:${port}${p}`,
    async close() {
      for (const c of conns) c.socket.destroy()
      await new Promise((r) => server.close(r))
    },
  }
}

// ------------------------------------------------------------------ ws.mjs
describe('bridge/lib/ws.mjs —— 最小 WebSocket 客户端', () => {
  test('握手：带自定义头（Cookie），校验 Sec-WebSocket-Accept，开后 readyState=1 并触发 open', async () => {
    const server = await startWsServer()
    try {
      const ws = createWebSocket(server.url(), { cookie: 'dsh_sig=abc' })
      await once(ws, 'open')
      assert.equal(ws.readyState, 1)
      const conn = server.conns[0]
      assert.equal(conn.req.headers.cookie, 'dsh_sig=abc')
      assert.equal(conn.req.headers.upgrade, 'websocket')
      assert.equal(conn.req.headers['sec-websocket-version'], '13')
      assert.equal(conn.req.url, '/api/remote.mux')
      assert.match(conn.req.headers['sec-websocket-key'], /^[A-Za-z0-9+/]{22}==$/)
    } finally {
      await server.close()
    }
  })

  test('收帧：三种长度、分片合成一条、跨 TCP 块、服务端带掩码的帧、二进制帧', async () => {
    const server = await startWsServer()
    try {
      const ws = createWebSocket(server.url())
      const messages = []
      ws.addEventListener('message', (e) => messages.push(e.data))
      await once(ws, 'open')
      const conn = server.conns[0]
      conn.send(0x1, '短')
      conn.send(0x1, 'x'.repeat(1000))
      conn.send(0x1, 'y'.repeat(70000))
      conn.send(0x1, '甲', { fin: false })
      conn.send(0x0, '乙', { fin: false })
      conn.send(0x0, '丙')
      const split = serverFrame(0x1, '跨块')
      conn.writeRaw(split.subarray(0, 3))
      await sleep(30)
      conn.writeRaw(split.subarray(3))
      conn.send(0x1, '带掩码', { mask: true })
      conn.send(0x2, '二进制帧')
      await waitFor(() => messages.length === 7, 4000, '收齐 7 条消息')
      assert.deepEqual(messages, ['短', 'x'.repeat(1000), 'y'.repeat(70000), '甲乙丙', '跨块', '带掩码', '二进制帧'])
    } finally {
      await server.close()
    }
  })

  test('发帧：一律带掩码，三种长度服务端都解得对；没开时 send 抛错', async () => {
    const server = await startWsServer()
    try {
      const ws = createWebSocket(server.url())
      assert.throws(() => ws.send('太早'), /WebSocket 还没开/)
      await once(ws, 'open')
      const conn = server.conns[0]
      ws.send('hi')
      ws.send('m'.repeat(2000))
      ws.send('L'.repeat(70000))
      ws.send('中文')
      const texts = []
      for (let i = 0; i < 4; i += 1) texts.push((await conn.nextFrame((f) => f.opcode === 0x1)).payload.toString('utf8'))
      assert.deepEqual(texts, ['hi', 'm'.repeat(2000), 'L'.repeat(70000), '中文'])
    } finally {
      await server.close()
    }
  })

  test('ping → 原样回 pong；服务端发来的 pong 不触发 message', async () => {
    const server = await startWsServer()
    try {
      const ws = createWebSocket(server.url())
      const messages = []
      ws.addEventListener('message', (e) => messages.push(e.data))
      await once(ws, 'open')
      const conn = server.conns[0]
      conn.send(0x9, 'ping-payload')
      conn.send(0xA, 'pong-payload')
      conn.send(0x1, '之后')
      const pong = await conn.nextFrame((f) => f.opcode === 0xA)
      assert.equal(pong.payload.toString(), 'ping-payload')
      await waitFor(() => messages.length === 1)
      await sleep(50)
      assert.deepEqual(messages, ['之后'])
    } finally {
      await server.close()
    }
  })

  test('服务端 close：回一个 close 帧，close 事件带 code / reason，readyState=3', async () => {
    const server = await startWsServer()
    try {
      const ws = createWebSocket(server.url())
      await once(ws, 'open')
      const conn = server.conns[0]
      const closed = once(ws, 'close')
      conn.send(0x8, Buffer.concat([Buffer.from([0x03, 0xe8]), Buffer.from('bye')]))
      const ev = await closed
      assert.equal(ev.code, 1000)
      assert.equal(ev.reason, 'bye')
      assert.equal(ws.readyState, 3)
      const echo = await conn.nextFrame((f) => f.opcode === 0x8)
      assert.equal(echo.payload.readUInt16BE(0), 1000)
    } finally {
      await server.close()
    }
  })

  test('客户端 close(code, reason)：服务端收到同样的 close 帧；之后 send 抛错；没开时 close 不做事', async () => {
    const server = await startWsServer()
    try {
      const ws = createWebSocket(server.url())
      await once(ws, 'open')
      const conn = server.conns[0]
      ws.close(4001, '走人')
      const f = await conn.nextFrame((x) => x.opcode === 0x8)
      assert.equal(f.payload.readUInt16BE(0), 4001)
      assert.equal(f.payload.subarray(2).toString('utf8'), '走人')
      assert.equal(ws.readyState, 2)
      assert.throws(() => ws.send('x'), /WebSocket 还没开/)
      const late = createWebSocket(server.url())
      late.close()
      assert.equal(late.readyState, 0)
    } finally {
      await server.close()
    }
  })

  test('Accept 不对 / HTTP 非 101 / 连不上：error + close(1006)，只触发一次', async () => {
    const bad = await startWsServer({ accept: false })
    try {
      const ws = createWebSocket(bad.url())
      const errors = []
      const closes = []
      ws.addEventListener('error', (e) => errors.push(e.message))
      ws.addEventListener('close', (e) => closes.push(e.code))
      await waitFor(() => closes.length === 1)
      await sleep(50)
      assert.deepEqual(errors, ['Sec-WebSocket-Accept 不对'])
      assert.deepEqual(closes, [1006])
      assert.equal(ws.readyState, 3)
    } finally {
      await bad.close()
    }

    const deny = await startWsServer({ status: 401 })
    try {
      const ws = createWebSocket(deny.url())
      const errors = []
      const closes = []
      ws.addEventListener('error', (e) => errors.push(e.message))
      ws.addEventListener('close', (e) => closes.push(e.code))
      await waitFor(() => closes.length === 1)
      assert.deepEqual(errors, ['HTTP 401'])
      assert.deepEqual(closes, [1006])
    } finally {
      await deny.close()
    }

    const refused = createWebSocket('ws://127.0.0.1:1/')
    const errors = []
    refused.addEventListener('error', (e) => errors.push(e.message))
    await waitFor(() => errors.length === 1)
    assert.match(errors[0], /ECONNREFUSED/)
    assert.equal(refused.readyState, 3)
  })

  test('帧过大（> 64 MiB）：只凭帧头就判错并断开', async () => {
    const server = await startWsServer()
    try {
      const ws = createWebSocket(server.url())
      await once(ws, 'open')
      const header = Buffer.alloc(10)
      header[0] = 0x81
      header[1] = 127
      header.writeBigUInt64BE(1n << 40n, 2)
      server.conns[0].writeRaw(header)
      const e = await once(ws, 'error')
      assert.equal(e.message, '帧过大')
      assert.equal(ws.readyState, 3)
    } finally {
      await server.close()
    }
  })

  test('addEventListener：once 只触发一次；removeEventListener 之后不再触发；未知事件类型忽略', async () => {
    const server = await startWsServer()
    try {
      const ws = createWebSocket(server.url())
      await once(ws, 'open')
      const conn = server.conns[0]
      let a = 0
      let b = 0
      const fa = () => { a += 1 }
      const fb = () => { b += 1 }
      ws.addEventListener('message', fa)
      ws.addEventListener('message', fb, { once: true })
      ws.addEventListener('bogus', () => { throw new Error('不该被调用') })
      conn.send(0x1, '一')
      await waitFor(() => a === 1 && b === 1)
      ws.removeEventListener('message', fa)
      conn.send(0x1, '二')
      await sleep(100)
      assert.equal(a, 1)
      assert.equal(b, 1)
    } finally {
      await server.close()
    }
  })
})

// ------------------------------------------------------------------ dsh-client.mjs（桩包）
const CORDIS_STUB = `export class Context {
  constructor() { this.services = new Map(); this.plugins = []; this.disposed = false }
  plugin(p) { this.plugins.push(p); if (p && typeof p.apply === 'function') p.apply(this) }
  provide(name, value) { this.services.set(name, value) }
  get(name) { if (!this.services.has(name)) throw new Error('service not found: ' + name); return this.services.get(name) }
  async dispose() { this.disposed = true }
}
`
const CONNECTION_STUB = `export function installConnection(ctx, options) {
  ctx.connectionOptions = options
  ctx.provide('connection', { ok: true })
  ctx.mux = options.transport.createWebSocket(options.transport.streamBaseUrl.replace(/^http/, 'ws') + 'api/remote.mux')
}
`
const GATEWAY_STUB = `export const marker = 'gateway-node'
export default { apply(ctx) { ctx.gatewayApplied = true } }
`
const TYPERT_STUB = "export default { apply(ctx) { ctx.typertApplied = true } }\n"
const EVAL_COUNT = 'globalThis.__bridgeStubEvals = (globalThis.__bridgeStubEvals || 0) + 1;\n'
const REMOTES_BROWSER = `${EVAL_COUNT}window.__ModuleLoader__.load({id: '@deepseek-ai/dsh-api-remotes', factory: function (require) {
  var cordis = require('@deepseek-ai/cordis')
  var helper = require('@deepseek-ai/dsh-api-remotes-helper')
  var helperAgain = require('@deepseek-ai/dsh-api-remotes-helper')
  return { apply: function (ctx) { ctx.remotesApplied = { cordisIsContext: typeof cordis.Context === 'function', helper: helper.tag, helperSame: helper === helperAgain } } }
} })
`
const HELPER_BROWSER = `${EVAL_COUNT}window.__ModuleLoader__.load({id: '@deepseek-ai/dsh-api-remotes-helper', factory: function (require) { return { tag: 'helper-ok' } } })
`
const FILE_UPLOAD_BROWSER = `${EVAL_COUNT}window.__ModuleLoader__.load({id: '@deepseek-ai/dsh-client-file-upload', factory: function (require) {
  var store = require('@deepseek-ai/dsh-client-store')
  return { apply: function (ctx) { ctx.fileUploadApplied = { storeFns: [typeof store.createSnapshotStore, typeof store.notifySubscribers] } } }
} })
`
const sessionControllerBrowser = (withSessions, id) => `${EVAL_COUNT}window.__ModuleLoader__.load({id: ${JSON.stringify(id)}, factory: function (require) {
  var gateway = require('@deepseek-ai/dsh-api-gateway/client')
  var store = require('@deepseek-ai/dsh-client-store')
  var storeAgain = require('@deepseek-ai/dsh-client-store')
  return { apply: function (ctx) {
    ${withSessions ? "ctx.provide('sessions', { list: { getSnapshot: function () { return { phase: 'ready', ids: [], byId: {} } }, subscribe: function () { return function () {} } }, retain: function () {}, create: function () {} })" : ''}
    ctx.sessionControllerApplied = { gatewayMarker: gateway.marker, sameStore: store === storeAgain }
  } }
} })
`

/** 临时目录里现造一套桩包：DSH_BRIDGE_NM 指过去，dsh-client.mjs / ws.mjs 是仓库里那两份的拷贝。 */
function makeStubs({ sessions = true, remotesExports = 'browser', fileUpload = 'browser', sessionControllerId = '@deepseek-ai/dsh-api-session-controller' } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-bridge-stub-'))
  const nm = `${join(dir, 'nm')}/`
  const files = {
    'cordis/package.json': '{"type":"module","main":"lib/index.js"}',
    'cordis/lib/index.js': CORDIS_STUB,
    'dsh-api-gateway/package.json': '{"type":"module","main":"lib/client.node.js"}',
    'dsh-api-gateway/lib/client.node.js': GATEWAY_STUB,
    'dsh-typert-registry/package.json': '{"type":"module","main":"lib/client.node.js"}',
    'dsh-typert-registry/lib/client.node.js': TYPERT_STUB,
    'dsh-client-connection/package.json': '{"type":"module","main":"lib/client.node.js"}',
    'dsh-client-connection/lib/client.node.js': CONNECTION_STUB,
    'dsh-api-remotes-helper/package.json': '{"exports":{"./client":"./lib/client.js"}}',
    'dsh-api-remotes-helper/lib/client.js': HELPER_BROWSER,
    'dsh-api-remotes/package.json': remotesExports === 'string'
      ? '{"exports":{"./client":"./lib/client.js"}}'
      : '{"exports":{"./client":{"browser":"./lib/client.js"}}}',
    'dsh-api-remotes/lib/client.js': REMOTES_BROWSER,
    'dsh-api-session-controller/package.json': '{"exports":{"./client":"./lib/client.js"}}',
    'dsh-api-session-controller/lib/client.js': sessionControllerBrowser(sessions, sessionControllerId),
  }
  if (fileUpload === 'cjs') {
    files['dsh-client-file-upload/package.json'] = '{"main":"lib/index.js"}'
    files['dsh-client-file-upload/lib/index.js'] = "module.exports = { apply(ctx) { ctx.fileUploadApplied = 'cjs' } }\n"
  } else {
    files['dsh-client-file-upload/package.json'] = '{"exports":{"./client":"./lib/client.js"}}'
    files['dsh-client-file-upload/lib/client.js'] = FILE_UPLOAD_BROWSER
  }
  writeFiles(nm, files)
  writeFiles(join(dir, 'node_modules'), {
    '@deepseek-ai/dsh-client-store/package.json': '{"name":"@deepseek-ai/dsh-client-store","type":"module","exports":{".":{"default":"./lib/index.js"}}}',
    '@deepseek-ai/dsh-client-store/lib/index.js': 'export function createSnapshotStore() {}\nexport function notifySubscribers() {}\n',
  })
  // 与真层同样的布局：lib/*.mjs + ../node_modules（dsh-client.mjs 按模块所在目录找自己的 node_modules）
  mkdirSync(join(dir, 'lib'), { recursive: true })
  copyFileSync(join(BRIDGE_LIB, 'dsh-client.mjs'), join(dir, 'lib', 'dsh-client.mjs'))
  copyFileSync(join(BRIDGE_LIB, 'ws.mjs'), join(dir, 'lib', 'ws.mjs'))
  process.env.DSH_BRIDGE_NM = nm // dsh-client.mjs 在模块顶层读它：DSH 层里 @deepseek-ai/* 的位置
  return { dir, nm, url: pathToFileURL(join(dir, 'lib', 'dsh-client.mjs')).href }
}

/** 假的 DSH web：/connect 发签名 cookie（303），/api/echo 回显请求并换 cookie，/api/remote.mux 接受升级。 */
async function startFakeDsh({ cookie = true } = {}) {
  const requests = []
  const conns = []
  const server = http.createServer((req, res) => {
    const chunks = []
    req.on('data', (c) => chunks.push(c))
    req.on('end', () => {
      const body = Buffer.concat(chunks).toString('utf8')
      requests.push({ method: req.method, url: req.url, cookie: req.headers.cookie ?? null, body })
      const { pathname } = new URL(req.url, 'http://x')
      if (pathname === '/connect') {
        if (!cookie) {
          res.writeHead(401, { connection: 'close' })
          res.end()
          return
        }
        res.writeHead(303, { location: '/', 'set-cookie': ['dsh_sig=abc; Path=/; HttpOnly', 'dsh_locale=zh; Path=/'] })
        res.end()
      } else if (pathname === '/api/echo') {
        res.writeHead(200, { 'content-type': 'application/json', 'set-cookie': 'dsh_sig=def; Path=/' })
        res.end(JSON.stringify({ method: req.method, cookie: req.headers.cookie ?? null, body, test: req.headers['x-test'] ?? null }))
      } else {
        res.writeHead(404, { connection: 'close' })
        res.end()
      }
    })
  })
  server.on('upgrade', (req, socket, head) => {
    const accept = createHash('sha1').update(req.headers['sec-websocket-key'] + WS_GUID).digest('base64')
    socket.write(['HTTP/1.1 101 Switching Protocols', 'Upgrade: websocket', 'Connection: Upgrade', `Sec-WebSocket-Accept: ${accept}`, '', ''].join('\r\n'))
    conns.push(makeServerConn(req, socket, head))
  })
  const port = await listen(server)
  return {
    requests,
    conns,
    httpUrl: (p = '/') => `http://127.0.0.1:${port}${p}`,
    async close() {
      for (const c of conns) c.socket.destroy()
      await new Promise((r) => server.close(r))
    },
  }
}

describe('bridge/lib/dsh-client.mjs —— 连接、cookie 罐、浏览器包装载器', () => {
  test('readDsn：合法文件 → base / token；port 不合法、token 为空、不是 JSON 都报错', () => {
    const dir = mkdtempSync(join(tmpdir(), 'dsh-bridge-dsn-'))
    try {
      const file = join(dir, 'dsn.json')
      writeFileSync(file, JSON.stringify({ port: 43687, token: 'tok' }))
      assert.deepEqual(readDsn(file), { base: 'http://127.0.0.1:43687/', token: 'tok' })
      const bad = [
        { port: 0, token: 't' },
        { port: 70000, token: 't' },
        { port: 1.5, token: 't' },
        { port: 1, token: '' },
        { port: 1 },
      ]
      for (const value of bad) {
        writeFileSync(file, JSON.stringify(value))
        assert.throws(() => readDsn(file), undefined, JSON.stringify(value))
      }
      writeFileSync(file, 'not json')
      assert.throws(() => readDsn(file))
    } finally {
      rmSync(dir, { recursive: true, force: true })
    }
  })

  test('装配：/connect 换 cookie → 连接包拿到 transport → 浏览器包按裸包名装载 → sessions 就绪', async () => {
    const stubs = makeStubs()
    const dsh = await startFakeDsh()
    globalThis.__bridgeStubEvals = 0
    try {
      const { createDshClient } = await import(stubs.url)
      let lost = 0
      const client = await createDshClient({ base: dsh.httpUrl('/'), token: 'tok en/+', onLost: () => { lost += 1 }, readyTimeoutMs: 3000 })
      assert.equal(dsh.requests[0].url, '/connect?token=tok%20en%2F%2B&interactions=answer')
      const ctx = client.ctx
      assert.equal(ctx.gatewayApplied, true)
      assert.equal(ctx.typertApplied, true)
      assert.deepEqual(ctx.remotesApplied, { cordisIsContext: true, helper: 'helper-ok', helperSame: true })
      assert.deepEqual(ctx.fileUploadApplied, { storeFns: ['function', 'function'] })
      assert.deepEqual(ctx.sessionControllerApplied, { gatewayMarker: 'gateway-node', sameStore: true })
      // 四个浏览器包各求值一次：重复 require 命中 registry，不会再跑一遍
      assert.equal(globalThis.__bridgeStubEvals, 4)
      assert.equal(client.sessions, ctx.get('sessions'))
      assert.equal(client.base, dsh.httpUrl('/'))
      await muxOpen(client) // createDshClient 不等 mux 连接开好
      assert.equal(ctx.mux.readyState, 1)
      assert.equal(lost, 0)
      await client.dispose()
      assert.equal(ctx.disposed, true)
    } finally {
      await dsh.close()
      rmSync(stubs.dir, { recursive: true, force: true })
    }
  })

  test('cookie 罐：fetch 带当前 cookie，响应里的 Set-Cookie 顶掉旧值；之后开的 WebSocket 用最新值', async () => {
    const stubs = makeStubs()
    const dsh = await startFakeDsh()
    try {
      const { createDshClient } = await import(stubs.url)
      const client = await createDshClient({ base: dsh.httpUrl('/'), token: 't', readyTimeoutMs: 3000 })
      await muxOpen(client)
      const options = client.ctx.connectionOptions
      assert.deepEqual(options.location, { hostname: '127.0.0.1' })
      assert.equal(options.interactions, 'answer')
      assert.equal(options.transport.streamBaseUrl, dsh.httpUrl('/'))
      assert.equal(dsh.conns[0].req.headers.cookie, 'dsh_sig=abc; dsh_locale=zh')
      const res = await options.transport.fetch('api/echo', { method: 'POST', body: 'hi', headers: { 'x-test': '1' } })
      assert.equal(res.status, 200)
      assert.deepEqual(await res.json(), { method: 'POST', cookie: 'dsh_sig=abc; dsh_locale=zh', body: 'hi', test: '1' })
      const ws = options.transport.createWebSocket(dsh.httpUrl('/api/remote.mux').replace('http', 'ws'))
      await once(ws, 'open')
      assert.equal(dsh.conns[1].req.headers.cookie, 'dsh_sig=def; dsh_locale=zh')
      await client.dispose()
    } finally {
      await dsh.close()
      rmSync(stubs.dir, { recursive: true, force: true })
    }
  })

  test('mux 连接断开 → onLost；dispose 之后连接再关也不再回调', async () => {
    const stubs = makeStubs()
    const dsh = await startFakeDsh()
    try {
      const { createDshClient } = await import(stubs.url)
      let lost = 0
      const client = await createDshClient({ base: dsh.httpUrl('/'), token: 't', onLost: () => { lost += 1 }, readyTimeoutMs: 3000 })
      await muxOpen(client)
      dsh.conns[0].socket.destroy()
      await waitFor(() => lost === 1, 4000, 'onLost')
      await client.dispose()
      await sleep(700) // 客户端 close() 之后 500ms 主动 destroy
      assert.equal(lost, 1)
      assert.equal(client.ctx.mux.readyState, 3)
    } finally {
      await dsh.close()
      rmSync(stubs.dir, { recursive: true, force: true })
    }
  })

  test('sessions 迟迟不就绪：超时报错，并主动关掉 mux 连接（close 1000）', async () => {
    const stubs = makeStubs({ sessions: false })
    const dsh = await startFakeDsh()
    try {
      const { createDshClient } = await import(stubs.url)
      const started = Date.now()
      await assert.rejects(createDshClient({ base: dsh.httpUrl('/'), token: 't', readyTimeoutMs: 600 }), /没在 1s 内就绪/)
      assert.ok(Date.now() - started >= 500)
      const f = await dsh.conns[0].nextFrame((x) => x.opcode === 0x8)
      assert.equal(f.payload.readUInt16BE(0), 1000)
      assert.equal(f.payload.subarray(2).toString('utf8'), 'bridge: sessions never became ready')
    } finally {
      await dsh.close()
      rmSync(stubs.dir, { recursive: true, force: true })
    }
  })

  test('/connect 不给签名 cookie（HTTP 401）→ 报错', async () => {
    const stubs = makeStubs()
    const dsh = await startFakeDsh({ cookie: false })
    try {
      const { createDshClient } = await import(stubs.url)
      await assert.rejects(createDshClient({ base: dsh.httpUrl('/'), token: 't' }), /没给签名 cookie（HTTP 401）/)
    } finally {
      await dsh.close()
      rmSync(stubs.dir, { recursive: true, force: true })
    }
  })

  test('装载器垫片：exports["./client"] 是字符串也认；没有浏览器装载器的包退回 CommonJS；没注册的包报错', async () => {
    const stubs = makeStubs({ remotesExports: 'string', fileUpload: 'cjs' })
    const dsh = await startFakeDsh()
    try {
      const { createDshClient } = await import(stubs.url)
      const client = await createDshClient({ base: dsh.httpUrl('/'), token: 't', readyTimeoutMs: 3000 })
      assert.equal(client.ctx.remotesApplied.helper, 'helper-ok')
      assert.equal(client.ctx.fileUploadApplied, 'cjs')
      await client.dispose()
    } finally {
      await dsh.close()
      rmSync(stubs.dir, { recursive: true, force: true })
    }

    const bad = makeStubs({ sessionControllerId: 'someone-else' })
    const dsh2 = await startFakeDsh()
    try {
      const { createDshClient } = await import(bad.url)
      await assert.rejects(
        createDshClient({ base: dsh2.httpUrl('/'), token: 't' }),
        /装载器: @deepseek-ai\/dsh-api-session-controller 没有注册/,
      )
    } finally {
      await dsh2.close()
      rmSync(bad.dir, { recursive: true, force: true })
    }
  })
})

// ------------------------------------------------------------------ index.mjs（假 dsh-client）
async function startBridge({ env = {}, control = false, args } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'dsh-bridge-test-'))
  copyFileSync(join(BRIDGE_LIB, 'index.mjs'), join(dir, 'index.mjs'))
  // 测的就是仓库里那份 index.mjs：拷贝必须逐字节相同（顶替的只有它 import 的 ./dsh-client.mjs）
  assert.equal(readFileSync(join(dir, 'index.mjs'), 'utf8'), readFileSync(join(BRIDGE_LIB, 'index.mjs'), 'utf8'))
  copyFileSync(join(HERE, 'test-bridge', 'fake-dsh-client.mjs'), join(dir, 'dsh-client.mjs'))
  const dsnFile = join(dir, 'dsn.json')
  writeFileSync(dsnFile, JSON.stringify({ port: 4321, token: 'tok-abc' }))
  // 控制通道：测试进程当服务端，假 dsh-client 连上来（别用 child 的 fd 管道，原因见 fake 里的注释）
  let ctl = null
  if (control) {
    ctl = net.createServer((sock) => {
      ctl.sock = sock
      for (const text of ctl.queue.splice(0)) sock.write(text)
    })
    ctl.queue = []
    ctl.sock = null
    await new Promise((r) => ctl.listen(0, '127.0.0.1', r))
  }
  const child = spawn(process.execPath, [join(dir, 'index.mjs'), ...(args ?? ['--dsn', dsnFile])], {
    stdio: ['pipe', 'pipe', 'pipe'],
    env: { ...process.env, ...(control ? { FAKE_CONTROL_ADDR: `127.0.0.1:${ctl.address().port}` } : {}), ...env },
  })
  child.stdin.on('error', () => { /* 进程已退出 */ })
  const b = {
    dir,
    child,
    dsnFile,
    notes: [],
    responses: [],
    sentIds: new Set(),
    pending: new Map(),
    waiters: [],
    stderr: '',
    nextId: 1,
    exitCode: new Promise((r) => child.on('exit', (code) => r(code))),
    write(text) { child.stdin.write(text) },
    control(text) { if (ctl.sock) ctl.sock.write(text); else ctl.queue.push(text) },
    /** stderr 是另一条管道，会比 stdout 慢半拍：断言前先等它追上。 */
    settle: (ms = 80) => sleep(ms),
    async stderrHas(re, ms = 4000) { await waitFor(() => re.test(b.stderr), ms, `stderr 里出现 ${re}`) },
    async stderrCount(needle, n, ms = 4000) {
      await waitFor(() => count(b.stderr, needle) >= n, ms, `stderr 里 ${needle} 出现 ${n} 次`)
      await b.settle()
      assert.equal(count(b.stderr, needle), n)
    },
    /** 只登记请求、返回应答的 Promise，不写 stdin（配合 write() 测拆行 / 多行）。 */
    send(method, params = {}, id = b.nextId++) {
      b.sentIds.add(id)
      return new Promise((resolve, reject) => b.pending.set(id, { resolve, reject, method }))
    },
    call(method, params = {}) {
      const id = b.nextId++
      const p = b.send(method, params, id)
      b.write(`${JSON.stringify({ id, method, params })}\n`)
      return p
    },
    /** 下一条还没被取走的该方法通知。 */
    next(method, ms = 8000) {
      const found = b.notes.find((n) => n.method === method && !n.consumed)
      if (found) {
        found.consumed = true
        return Promise.resolve(found)
      }
      return withTimeout(new Promise((r) => b.waiters.push({ method, resolve: r })), ms, `等通知 ${method}`)
    },
    notesOf(method) { return b.notes.filter((n) => n.method === method) },
    async shutdown() {
      const result = await b.call('shutdown')
      await withTimeout(b.exitCode, 5000, 'shutdown 之后退出')
      return result
    },
    async stop() {
      try { child.stdin.end() } catch { /* 已关 */ }
      const code = await Promise.race([b.exitCode, sleep(1500).then(() => 'timeout')])
      if (code === 'timeout') {
        child.kill('SIGKILL')
        await b.exitCode
      }
      for (const p of b.pending.values()) p.reject(new Error('桥接进程已结束'))
      if (process.env.BRIDGE_TEST_DEBUG) process.stderr.write(`--- 桥接 stderr ---\n${b.stderr}\n`)
      if (ctl) {
        ctl.sock?.destroy()
        await new Promise((r) => ctl.close(r))
      }
      rmSync(dir, { recursive: true, force: true })
    },
  }
  let buf = ''
  child.stdout.setEncoding('utf8')
  child.stdout.on('data', (chunk) => {
    buf += chunk
    let i
    while ((i = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, i).trim()
      buf = buf.slice(i + 1)
      if (line === '') continue
      let msg
      try { msg = JSON.parse(line) } catch { throw new Error(`桥接吐了不是 JSON 的一行：${line.slice(0, 200)}`) }
      if (msg.id !== undefined && msg.id !== null) {
        b.responses.push(msg)
        const p = b.pending.get(msg.id)
        if (!p) continue
        b.pending.delete(msg.id)
        if (msg.error) {
          const e = new Error(msg.error.message)
          e.code = msg.error.code
          e.data = msg.error.data
          e.method = p.method
          p.reject(e)
        } else p.resolve(msg.result)
      } else if (msg.id === null) {
        b.responses.push(msg) // 解析失败的应答（id 为 null）
      } else if (msg.method) {
        msg.consumed = false
        b.notes.push(msg)
        const w = b.waiters.findIndex((x) => x.method === msg.method)
        if (w >= 0) {
          const [waiter] = b.waiters.splice(w, 1)
          msg.consumed = true
          waiter.resolve(msg)
        }
      }
    }
  })
  child.stderr.setEncoding('utf8')
  child.stderr.on('data', (d) => { b.stderr += d })
  return b
}

describe('bridge/lib/index.mjs —— 按行 JSON-RPC（假 dsh-client）', () => {
  test('initialize：读 --dsn 里的 port / token，连一次，回报 serverInfo 与 capabilities', async () => {
    const b = await startBridge()
    try {
      const r = await b.call('initialize')
      assert.deepEqual(r, {
        serverInfo: { name: 'dsh-bridge', version: '1.0.1' },
        capabilities: { streaming: true, cancel: true, attachments: false },
      })
      await b.stderrHas(/\[fake\] readDsn .*dsn\.json 4321 tok-abc/)
      await b.stderrCount('[fake] create ', 1)
      assert.deepEqual(await b.shutdown(), { bye: true })
      await b.stderrHas(/\[fake\] dispose/)
    } finally {
      await b.stop()
    }
  })

  test('没有 --dsn 时用 DSH_BRIDGE_DSN', async () => {
    const b = await startBridge()
    const b2 = await startBridge({ args: [], env: { DSH_BRIDGE_DSN: b.dsnFile } })
    try {
      await b2.call('initialize')
      await b2.stderrHas(new RegExp(`\\[fake\\] readDsn ${b.dsnFile.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')} 4321 tok-abc`))
      await b2.shutdown()
    } finally {
      await b2.stop()
      await b.stop()
    }
  })

  test('协议层：不是 JSON → -32700；未知方法 → -32601；没有 id 的通知不回；参数不对 → -32602', async () => {
    const b = await startBridge()
    try {
      await b.call('initialize')
      b.write('这不是 JSON\n')
      await waitFor(() => b.responses.some((r) => r.id === null), 4000, '解析错误的应答')
      const parseError = b.responses.find((r) => r.id === null)
      assert.equal(parseError.error.code, -32700)
      assert.match(parseError.error.message, /不是 JSON/)

      await assert.rejects(b.call('nope'), (e) => e.code === -32601 && /未知方法 nope/.test(e.message))
      b.write(`${JSON.stringify({ method: 'session/list' })}\n`) // 没有 id：当成通知，不回
      await assert.rejects(b.call('session/open'), (e) => e.code === -32602 && /sessionId/.test(e.message))
      await assert.rejects(b.call('session/open', { sessionId: 42 }), (e) => e.code === -32602)
      await assert.rejects(b.call('session/prompt', { sessionId: 'x', text: '' }), (e) => e.code === -32602 && /text/.test(e.message))
      await assert.rejects(b.call('session/rename', { sessionId: 'x', title: '' }), (e) => e.code === -32602 && /title/.test(e.message))
      await assert.rejects(b.call('session/open', { sessionId: 'x' }), (e) => e.code === -32000 && /unknown session x/.test(e.message))

      const list = await b.call('session/list')
      assert.equal(list.phase, 'ready')
      // 应答只属于发出去的 id（外加那条 id 为 null 的解析错误）：没 id 的通知没有应答
      assert.ok(b.responses.every((r) => r.id === null || b.sentIds.has(r.id)))
      await b.shutdown()
    } finally {
      await b.stop()
    }
  })

  test('一行拆成两半、一次写多行、CRLF、空行：都能处理', async () => {
    const b = await startBridge()
    try {
      const p1 = b.send('initialize', {}, 101)
      const line1 = `${JSON.stringify({ id: 101, method: 'initialize', params: {} })}\n`
      b.write(line1.slice(0, 9))
      await sleep(40)
      assert.equal(b.responses.length, 0) // 半行不该有应答
      b.write(line1.slice(9))
      assert.equal((await p1).serverInfo.name, 'dsh-bridge')

      const p2 = b.send('session/list', {}, 102)
      const p3 = b.send('session/list', {}, 103)
      b.write(`${JSON.stringify({ id: 102, method: 'session/list' })}\r\n${JSON.stringify({ id: 103, method: 'session/list' })}\n\n`)
      assert.equal((await p2).phase, 'ready')
      assert.equal((await p3).phase, 'ready')
      await b.shutdown()
    } finally {
      await b.stop()
    }
  })

  test('session/list：字段映射与缺省；BigInt 的 updatedAt 序列化成字符串', async () => {
    const b = await startBridge({ env: { FAKE_PRELOAD: 'session-a:甲,session-b:' } })
    try {
      assert.deepEqual(await b.call('session/list'), {
        phase: 'ready',
        items: [
          { id: 'session-a', title: '甲', displayTitle: '甲', cwd: null, parentId: null, running: false, blank: false, updatedAt: 1700000000000 },
          { id: 'session-b', title: null, displayTitle: 'session-b', cwd: null, parentId: null, running: false, blank: false, updatedAt: 1700000000000 },
        ],
      })
      await b.shutdown()
    } finally {
      await b.stop()
    }
    const big = await startBridge({ env: { FAKE_PRELOAD: 'session-a:甲', FAKE_PRELOAD_BIGINT: '1' } })
    try {
      const list = await big.call('session/list')
      assert.equal(list.items[0].updatedAt, '1700000000000')
      await big.shutdown()
    } finally {
      await big.stop()
    }
  })

  test('session/create：只透传非空字符串；rpcError → -32001 带 data.code；普通异常 → -32001 不带 data', async () => {
    const b = await startBridge()
    try {
      const r = await b.call('session/create', { cwd: '/home/workspace', agentPreset: '', extra: 1 })
      assert.match(r.sessionId, /^session-/)
      await b.stderrHas(/\[fake\] create-session \{"cwd":"\/home\/workspace"\}/)
      const r2 = await b.call('session/create')
      await b.stderrHas(/\[fake\] create-session \{\}/)
      assert.notEqual(r2.sessionId, r.sessionId)
      await b.shutdown()
    } finally {
      await b.stop()
    }

    const rpc = await startBridge({ env: { FAKE_CREATE: 'rpc' } })
    try {
      await assert.rejects(rpc.call('session/create'), (e) => e.code === -32001 && e.message === '创建失败' && e.data?.code === 'SESSION_CREATE_FAILED')
      await rpc.shutdown()
    } finally {
      await rpc.stop()
    }

    const plain = await startBridge({ env: { FAKE_CREATE: 'plain' } })
    try {
      await assert.rejects(plain.call('session/create'), (e) => e.code === -32001 && e.message === 'boom' && e.data === undefined)
      await plain.shutdown()
    } finally {
      await plain.stop()
    }
  })

  test('session/open：retain + 等 ready，回快照与事件窗口；已打开的不重复 retain；openState=error → -32001 并 release', async () => {
    const b = await startBridge({ env: { FAKE_PRELOAD: 'session-a:甲' } })
    try {
      const opened = await b.call('session/open', { sessionId: 'session-a' })
      assert.equal(opened.sessionId, 'session-a')
      assert.equal(opened.snapshot.openState, 'open')
      assert.deepEqual(opened.window.entries, [])
      await b.stderrHas(/\[fake\] retain session-a \{"source":"bridge"\}/)
      await b.call('session/open', { sessionId: 'session-a' })
      await b.stderrCount('[fake] retain session-a', 1)
      await b.shutdown()
    } finally {
      await b.stop()
    }

    const bad = await startBridge({ env: { FAKE_PRELOAD: 'session-a:甲', FAKE_OPEN_STATE: 'error' } })
    try {
      await assert.rejects(bad.call('session/open', { sessionId: 'session-a' }), (e) => e.code === -32001 && e.message === '会话打不开' && e.data?.code === 'OPEN_FAILED')
      await bad.stderrHas(/\[fake\] release session-a/)
      await bad.shutdown()
    } finally {
      await bad.stop()
    }
  })

  test('session/prompt：beginSubmission → prompt([{type:text}])；事件 / 状态 / 列表通知按契约转出', async () => {
    const b = await startBridge()
    try {
      const { sessionId } = await b.call('session/create', { cwd: '/home/workspace' })
      await b.call('session/open', { sessionId })
      const listsBefore = b.notesOf('session/list').length // session/create 自己发过一条
      const res = await b.call('session/prompt', { sessionId, text: '你好' })
      assert.equal(res.accepted, true)
      assert.match(res.requestId, /^req-/)
      await b.stderrHas(new RegExp(`\\[fake\\] beginSubmission ${sessionId} queue "你好" \\[\\]`))
      await b.stderrHas(new RegExp(`\\[fake\\] prompt ${sessionId} queue \\[\\{"type":"text","text":"你好"\\}\\] ${res.requestId}`))

      const events = b.notesOf('session/event')
      assert.deepEqual(events.map((n) => n.params.change.kind), ['append', 'append', 'append', 'append', 'settle-assistant', 'append', 'append'])
      assert.ok(events.every((n) => n.params.sessionId === sessionId))
      assert.deepEqual(events.map((n) => n.params.revision), [1, 2, 3, 4, 5, 6, 7])
      assert.equal(events[0].params.change.entries[0].event.type, 'turn/start')
      assert.equal(events[2].params.change.entries[0].type, 'transient')
      assert.equal(events[2].params.change.entries[0].event.type, 'assistant/live-chunk')
      assert.equal(events.at(-1).params.change.entries[0].event.type, 'turn/end')

      const status = b.notesOf('session/status')
      assert.deepEqual(status[0].params.snapshot.pendingSubmissions, [res.requestId])
      assert.equal(status[0].params.snapshot.running, false)
      assert.equal(status[1].params.snapshot.running, true)
      assert.equal(status.at(-1).params.snapshot.running, false)

      const lists = b.notesOf('session/list').slice(listsBefore)
      assert.equal(lists.length, 2) // 假 store 故意多发了一次内容相同的：不该原样转发
      assert.equal(lists[0].params.items[0].running, true)
      assert.equal(lists.at(-1).params.items[0].running, false)
      assert.equal(lists.at(-1).params.items[0].title, '你好')
      await b.shutdown()
    } finally {
      await b.stop()
    }
  })

  test('session/prompt：mode=steer 透传，别的值按 queue；DSH 拒绝 → -32001；prompt 抛异常 → abandon 后 -32000', async () => {
    const b = await startBridge()
    try {
      const { sessionId } = await b.call('session/create')
      await b.call('session/prompt', { sessionId, text: 'x', mode: 'steer' })
      await b.call('session/prompt', { sessionId, text: 'x', mode: '乱写' })
      await b.stderrHas(new RegExp(`\\[fake\\] prompt ${sessionId} steer `))
      await b.stderrHas(new RegExp(`\\[fake\\] prompt ${sessionId} queue `))
      await b.shutdown()
    } finally {
      await b.stop()
    }

    const rejected = await startBridge({ env: { FAKE_PROMPT: 'reject' } })
    try {
      const { sessionId } = await rejected.call('session/create')
      await assert.rejects(rejected.call('session/prompt', { sessionId, text: 'x' }), (e) => e.code === -32001 && e.message === '上一轮还在跑' && e.data?.code === 'TURN_BUSY')
      await rejected.shutdown()
    } finally {
      await rejected.stop()
    }

    const thrown = await startBridge({ env: { FAKE_PROMPT: 'throw' } })
    try {
      const { sessionId } = await thrown.call('session/create')
      await assert.rejects(thrown.call('session/prompt', { sessionId, text: 'x' }), (e) => e.code === -32000 && /prompt exploded/.test(e.message))
      await thrown.stderrHas(new RegExp(`\\[fake\\] abandon ${sessionId} req-`))
      await thrown.shutdown()
    } finally {
      await thrown.stop()
    }
  })

  test('session/cancel / session/rename：成功与 DSH 拒绝（-32001 带 data.code）；改名后列表通知带新标题', async () => {
    const b = await startBridge({ env: { FAKE_PRELOAD: 'session-a:甲', FAKE_CANCEL: 'reject' } })
    try {
      await assert.rejects(b.call('session/cancel', { sessionId: 'session-a' }), (e) => e.code === -32001 && e.data?.code === 'NOT_RUNNING')
      const renamed = await b.call('session/rename', { sessionId: 'session-a', title: '新标题' })
      assert.equal(renamed.title, '新标题')
      assert.equal(typeof renamed.seq, 'number')
      assert.equal(b.notesOf('session/list').at(-1).params.items[0].title, '新标题')
      await b.shutdown()
    } finally {
      await b.stop()
    }

    const b2 = await startBridge({ env: { FAKE_PRELOAD: 'session-a:甲', FAKE_RENAME: 'reject' } })
    try {
      await assert.rejects(b2.call('session/rename', { sessionId: 'session-a', title: 'x' }), (e) => e.code === -32001 && e.data?.code === 'RENAME_FAILED')
      assert.deepEqual(await b2.call('session/cancel', { sessionId: 'session-a' }), { accepted: true })
      await b2.shutdown()
    } finally {
      await b2.stop()
    }
  })

  test('session/older：往前取一页，change 是 prepend；session/close：release，之后再 prompt 会重新 retain', async () => {
    const b = await startBridge({ env: { FAKE_PRELOAD: 'session-a:甲' } })
    try {
      await b.call('session/open', { sessionId: 'session-a' })
      const older = await b.call('session/older', { sessionId: 'session-a' })
      assert.equal(older.sessionId, 'session-a')
      assert.equal(older.window.entries.length, 1)
      assert.equal(b.notesOf('session/event').at(-1).params.change.kind, 'prepend')

      assert.deepEqual(await b.call('session/close', { sessionId: 'session-a' }), { closed: true })
      await b.stderrHas(/\[fake\] release session-a/)
      assert.deepEqual(await b.call('session/close', { sessionId: 'never-opened' }), { closed: true })
      await b.call('session/prompt', { sessionId: 'session-a', text: 'x' })
      await b.stderrCount('[fake] retain session-a', 2)
      await b.shutdown()
    } finally {
      await b.stop()
    }
  })

  test('快照没变就不重复发：session/list 与 session/status 各只发一次，变了才发', async () => {
    const b = await startBridge({ control: true, env: { FAKE_PRELOAD: 'session-a:甲' } })
    try {
      await b.call('initialize')
      await b.call('session/open', { sessionId: 'session-a' })
      b.control('list\nlist\nlist\nstatus session-a\nstatus session-a\n')
      await waitFor(() => b.notesOf('session/list').length >= 1 && b.notesOf('session/status').length >= 1)
      await sleep(150)
      assert.equal(b.notesOf('session/list').length, 1)
      assert.equal(b.notesOf('session/status').length, 1)
      assert.equal(b.notesOf('session/status')[0].params.sessionId, 'session-a')
      assert.equal(b.notesOf('session/status')[0].params.snapshot.openState, 'open')
      await b.call('session/rename', { sessionId: 'session-a', title: '乙' })
      assert.equal(b.notesOf('session/list').length, 2)
      assert.equal(b.notesOf('session/list').at(-1).params.items[0].title, '乙')
      await b.shutdown()
    } finally {
      await b.stop()
    }
  })

  test('shutdown：回 bye 后自己退出（0）并 dispose；没有 id 的 shutdown 通知直接退出', async () => {
    const b = await startBridge()
    try {
      await b.call('initialize')
      assert.deepEqual(await b.call('shutdown'), { bye: true })
      assert.equal(await withTimeout(b.exitCode, 5000, '退出'), 0)
      await b.stderrHas(/\[fake\] dispose/)
    } finally {
      await b.stop()
    }

    const b2 = await startBridge()
    try {
      await b2.call('initialize')
      b2.write(`${JSON.stringify({ method: 'shutdown' })}\n`)
      assert.equal(await withTimeout(b2.exitCode, 5000, '退出'), 0)
    } finally {
      await b2.stop()
    }
  })

  test('stdin 关掉：没有在途请求就退出；有在途请求等它回完再退出', async () => {
    const idle = await startBridge()
    try {
      await idle.call('initialize')
      idle.child.stdin.end()
      assert.equal(await withTimeout(idle.exitCode, 5000, '退出'), 0)
    } finally {
      await idle.stop()
    }

    const slow = await startBridge({ env: { FAKE_PROMPT: 'slow', FAKE_PROMPT_DELAY_MS: '400' } })
    try {
      const { sessionId } = await slow.call('session/create')
      const pending = slow.call('session/prompt', { sessionId, text: '慢' })
      slow.child.stdin.end()
      const res = await withTimeout(pending, 5000, '在途请求')
      assert.equal(res.accepted, true)
      assert.equal(await withTimeout(slow.exitCode, 5000, '退出'), 0)
    } finally {
      await slow.stop()
    }
  })

  test('连接丢了：connection/status lost → 退避重连 → ready，并重新打开应用开过的会话（reopened）', async () => {
    const b = await startBridge({ control: true, env: { FAKE_PRELOAD: 'session-a:甲,session-b:乙' } })
    try {
      await b.call('initialize')
      await b.call('session/open', { sessionId: 'session-a' })
      b.control('lost\n')
      assert.deepEqual((await b.next('connection/status')).params, { state: 'lost' })
      assert.deepEqual((await b.next('connection/status')).params, { state: 'ready' })
      const reopened = await b.next('session/event')
      assert.equal(reopened.params.sessionId, 'session-a')
      assert.equal(reopened.params.reopened, true)
      await b.stderrCount('[fake] create ', 2)
      await b.stderrCount('[fake] retain session-a', 2)
      await b.stderrCount('[fake] release session-a', 1) // 旧的引用在丢失时释放
      await b.stderrCount('[fake] retain session-b', 0) // 没开过的会话不碰
      // 重连后接着用：已打开的会话不再 retain
      await b.call('session/open', { sessionId: 'session-a' })
      await b.stderrCount('[fake] retain session-a', 2)
      await b.shutdown()
    } finally {
      await b.stop()
    }
  })

  test('重连失败：connection/status retrying（带 detail）→ 退避加倍 → 再成功；重连后打不开的会话发 session/error', async () => {
    const b = await startBridge({ control: true, env: { FAKE_CONNECT_FAIL: '2', FAKE_PRELOAD: 'session-a:甲', FAKE_REOPEN_FAIL: '1' } })
    try {
      await b.call('initialize')
      await b.call('session/open', { sessionId: 'session-a' })
      const t0 = Date.now()
      b.control('lost\n')
      assert.deepEqual((await b.next('connection/status')).params, { state: 'lost' })
      const retrying = await b.next('connection/status')
      assert.equal(retrying.params.state, 'retrying')
      assert.match(retrying.params.detail, /假连接失败 #2/)
      assert.deepEqual((await b.next('connection/status')).params, { state: 'ready' })
      const second = Date.now() - t0
      assert.ok(second >= 2500, `两次重连之间应退避 1s + 2s（实得 ${second}ms）`)
      const err = await b.next('session/error')
      assert.equal(err.params.sessionId, 'session-a')
      assert.match(err.params.message, /reopen failed session-a/)
      await b.stderrCount('[fake] create ', 3)
      await b.shutdown()
    } finally {
      await b.stop()
    }
  })
})
