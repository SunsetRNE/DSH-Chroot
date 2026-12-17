// 最小 WebSocket 客户端（RFC 6455 的客户端一侧）。
//
// 为什么不用 Node 自带的 WebSocket：DSH 的 /api/remote.mux 要求握手带签名 Cookie，内置客户端不让加请求头。
// 只实现桥接用得到的：文本帧、分片、ping→pong、close；服务端发来的 pong 忽略。
// 不做：permessage-deflate、扩展协商、HTTP 代理。
import http from 'node:http'
import { createHash, randomBytes } from 'node:crypto'

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
const MAX_FRAME = 64 * 1024 * 1024

/** 客户端帧一律掩码（RFC 6455 §5.3）。 */
function encodeFrame(opcode, payload) {
  const len = payload.length
  let header
  if (len < 126) {
    header = Buffer.alloc(2)
    header[1] = 0x80 | len
  } else if (len < 65536) {
    header = Buffer.alloc(4)
    header[1] = 0x80 | 126
    header.writeUInt16BE(len, 2)
  } else {
    header = Buffer.alloc(10)
    header[1] = 0x80 | 127
    header.writeBigUInt64BE(BigInt(len), 2)
  }
  header[0] = 0x80 | opcode
  const mask = randomBytes(4)
  const masked = Buffer.alloc(len)
  for (let i = 0; i < len; i++) masked[i] = payload[i] ^ mask[i & 3]
  return Buffer.concat([header, mask, masked])
}

/**
 * 连一个 ws:// 地址。返回的对象只实现 DSH 客户端连接包用到的面：
 * readyState / send / close / addEventListener / removeEventListener。
 * 事件对象：open `{}`、message `{ data: string }`、error `{ message }`、close `{ code, reason }`。
 */
export function createWebSocket(url, headers = {}) {
  const target = new URL(url)
  const listeners = { open: new Set(), message: new Set(), close: new Set(), error: new Set() }
  let readyState = 0 // CONNECTING → OPEN(1) → CLOSING(2) → CLOSED(3)
  let buffer = Buffer.alloc(0)
  let fragments = []
  let socket = null
  const key = randomBytes(16).toString('base64')
  const emit = (type, event) => { for (const fn of [...listeners[type]]) fn(event) }
  const fail = (message) => {
    if (readyState === 3) return
    readyState = 3
    emit('error', { message })
    emit('close', { code: 1006, reason: message })
  }
  const deliver = () => {
    const data = Buffer.concat(fragments).toString('utf8')
    fragments = []
    emit('message', { data })
  }
  const onFrame = (fin, opcode, payload) => {
    if (opcode === 0x1 || opcode === 0x2) {
      fragments = [payload]
      if (fin) deliver()
    } else if (opcode === 0x0) {
      fragments.push(payload)
      if (fin) deliver()
    } else if (opcode === 0x8) {
      const code = payload.length >= 2 ? payload.readUInt16BE(0) : 1005
      const reason = payload.subarray(2).toString('utf8')
      if (readyState === 1) {
        try { socket.write(encodeFrame(0x8, payload.subarray(0, 2))) } catch { /* 对端已走 */ }
      }
      readyState = 3
      socket.end()
      emit('close', { code, reason })
    } else if (opcode === 0x9) {
      try { socket.write(encodeFrame(0xA, payload)) } catch { /* 对端已走 */ }
    }
    // 0xA（pong）不需要处理
  }
  const parse = () => {
    while (buffer.length >= 2) {
      const first = buffer[0]
      const second = buffer[1]
      const fin = (first & 0x80) !== 0
      const opcode = first & 0x0f
      const masked = (second & 0x80) !== 0
      let len = second & 0x7f
      let offset = 2
      if (len === 126) {
        if (buffer.length < 4) return
        len = buffer.readUInt16BE(2)
        offset = 4
      } else if (len === 127) {
        if (buffer.length < 10) return
        len = Number(buffer.readBigUInt64BE(2))
        offset = 10
      }
      if (len > MAX_FRAME) {
        fail('帧过大')
        socket.destroy()
        return
      }
      let maskKey = null
      if (masked) {
        if (buffer.length < offset + 4) return
        maskKey = buffer.subarray(offset, offset + 4)
        offset += 4
      }
      if (buffer.length < offset + len) return
      let payload = buffer.subarray(offset, offset + len)
      if (maskKey) {
        const plain = Buffer.alloc(len)
        for (let i = 0; i < len; i++) plain[i] = payload[i] ^ maskKey[i & 3]
        payload = plain
      }
      buffer = buffer.subarray(offset + len)
      onFrame(fin, opcode, payload)
      if (readyState === 3) return
    }
  }
  const req = http.request({
    host: target.hostname,
    port: target.port || 80,
    path: target.pathname + target.search,
    method: 'GET',
    headers: {
      connection: 'Upgrade',
      upgrade: 'websocket',
      'sec-websocket-version': '13',
      'sec-websocket-key': key,
      ...headers,
    },
  })
  req.on('upgrade', (res, sock, head) => {
    const accept = createHash('sha1').update(key + WS_GUID).digest('base64')
    if (res.headers['sec-websocket-accept'] !== accept) {
      sock.destroy()
      fail('Sec-WebSocket-Accept 不对')
      return
    }
    socket = sock
    if (head && head.length) buffer = Buffer.from(head)
    readyState = 1
    sock.on('data', (chunk) => { buffer = Buffer.concat([buffer, chunk]); parse() })
    sock.on('error', (err) => fail(String(err)))
    sock.on('close', () => fail('对端关闭'))
    emit('open', {})
    parse()
  })
  req.on('response', (res) => { fail(`HTTP ${res.statusCode}`) })
  req.on('error', (err) => { fail(String(err)) })
  req.end()
  return {
    get readyState() { return readyState },
    send(data) {
      if (readyState !== 1) throw new Error('WebSocket 还没开')
      socket.write(encodeFrame(0x1, Buffer.from(String(data), 'utf8')))
    },
    close(code = 1000, reason = '') {
      if (readyState !== 1) return
      readyState = 2
      const payload = Buffer.alloc(2 + Buffer.byteLength(reason))
      payload.writeUInt16BE(code, 0)
      payload.write(reason, 2)
      try { socket.write(encodeFrame(0x8, payload)) } catch { /* 对端已走 */ }
      setTimeout(() => { try { socket.destroy() } catch { /* 已关 */ } }, 500).unref()
    },
    addEventListener(type, fn, options) {
      if (!listeners[type]) return
      if (options && options.once) {
        const wrap = (event) => { listeners[type].delete(wrap); fn(event) }
        listeners[type].add(wrap)
      } else listeners[type].add(fn)
    },
    removeEventListener(type, fn) { if (listeners[type]) listeners[type].delete(fn) },
  }
}
