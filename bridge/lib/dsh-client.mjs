// 把 DSH 的 web 客户端包装配进一个 Cordis Context（纯 Node，无浏览器）。
//
// 装配顺序与三处垫片来自 2026-12-17 的真机探针（/sdcard/cccodroid/dsh-verify/probe-bridge3.mjs）：
//   ① /connect?token=…&interactions=answer 换签名 cookie；② 自写 WebSocket 客户端连 /api/remote.mux；
//   ③ connection → typert-registry → api-gateway → api-remotes → client-file-upload → api-session-controller。
// 垫片：浏览器包的 `window.<名字>.load({id, factory: require => …})` 装载器；带 cookie 罐的 fetch；
// 以及桥接层自带的真 `@deepseek-ai/dsh-client-store`（DSH 层里没有，浏览器里由前端包提供）。
import { createRequire } from 'node:module'
import { readFileSync } from 'node:fs'
import { fileURLToPath, pathToFileURL } from 'node:url'
import path from 'node:path'
import vm from 'node:vm'
import { createWebSocket } from './ws.mjs'

const HERE = path.dirname(fileURLToPath(import.meta.url))
/** DSH 层里 `@deepseek-ai/*` 的位置（容器内）。 */
const NM = process.env.DSH_BRIDGE_NM ?? '/opt/dsh/current/dsh/node_modules/@deepseek-ai/'
/** 桥接层自己的 node_modules：真 dsh-client-store + zustand + immer。 */
const SELF_NM = path.resolve(HERE, '..', 'node_modules')

const PLUGINS = [
  'dsh-typert-registry/lib/client.node.js',
  'dsh-api-gateway/lib/client.node.js',
  'dsh-api-remotes',
  'dsh-client-file-upload',
  'dsh-api-session-controller',
]

/** 读壳发布在容器里的 {port, token}（0600）。 */
export function readDsn(file) {
  const dsn = JSON.parse(readFileSync(file, 'utf8'))
  const port = Number(dsn.port)
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error(`${file} 里的 port 不合法`)
  if (typeof dsn.token !== 'string' || dsn.token === '') throw new Error(`${file} 里的 token 为空`)
  return { base: `http://127.0.0.1:${port}/`, token: dsn.token }
}

async function connect(base, token) {
  const res = await fetch(new URL('connect?token=' + encodeURIComponent(token) + '&interactions=answer', base), { redirect: 'manual' })
  const cookies = res.headers.getSetCookie().map((c) => c.split(';')[0]).join('; ')
  if (!cookies) throw new Error(`/connect 没给签名 cookie（HTTP ${res.status}）`)
  return cookies
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

/**
 * 连上 DSH web 并装配客户端。
 * @param {{ base: string, token: string, onLost?: () => void, readyTimeoutMs?: number }} options
 * @returns {Promise<{ ctx: object, sessions: object, base: string, dispose: () => Promise<void> }>}
 */
export async function createDshClient({ base, token, onLost, readyTimeoutMs = 20000 }) {
  const cookie = await connect(base, token)
  const cordis = await import(NM + 'cordis/lib/index.js')
  const gatewayMod = await import(NM + 'dsh-api-gateway/lib/client.node.js')
  const storePkg = JSON.parse(readFileSync(path.join(SELF_NM, '@deepseek-ai/dsh-client-store/package.json'), 'utf8'))
  const storeEntry = storePkg.exports?.['.']?.default ?? storePkg.main
  const store = await import(pathToFileURL(path.join(SELF_NM, '@deepseek-ai/dsh-client-store', storeEntry)).href)

  const ctx = new cordis.Context()
  // 最小 cookie 罐：fetch 响应里的 Set-Cookie 顶掉旧值，WebSocket 每次用当前值（浏览器就是这么做的）。
  const jar = new Map(cookie.split('; ').map((pair) => {
    const i = pair.indexOf('=')
    return [pair.slice(0, i), pair.slice(i + 1)]
  }))
  const jarHeader = () => [...jar].map(([k, v]) => k + '=' + v).join('; ')
  const nodeFetch = async (route, init) => {
    const res = await fetch(new URL(route, base), {
      ...init, redirect: 'manual', headers: { ...(init.headers ?? {}), cookie: jarHeader() },
    })
    for (const raw of res.headers.getSetCookie()) {
      const pair = raw.split(';')[0]
      const i = pair.indexOf('=')
      jar.set(pair.slice(0, i), pair.slice(i + 1))
    }
    return res
  }

  let disposed = false
  const sockets = new Set()
  const wsFactory = (url) => {
    const ws = createWebSocket(url, { cookie: jarHeader() })
    sockets.add(ws)
    // mux 连接断了，API peer 就没了（服务端源码：admission.peer?.signal.aborted → 401）。
    ws.addEventListener('close', () => {
      sockets.delete(ws)
      if (!disposed && typeof onLost === 'function') onLost()
    })
    return ws
  }

  const conn = await import(NM + 'dsh-client-connection/lib/client.node.js')
  conn.installConnection(ctx, {
    transport: { fetch: nodeFetch, createWebSocket: wsFactory, streamBaseUrl: base },
    location: { hostname: '127.0.0.1' },
    interactions: 'answer',
  })

  // ---- 浏览器模块装载器垫片 ----
  const nodeRequire = createRequire(NM + 'x.js')
  const registry = new Map()
  const native = new Map([
    ['@deepseek-ai/cordis', cordis],
    ['@deepseek-ai/dsh-api-gateway/client', gatewayMod],
    ['@deepseek-ai/dsh-client-store', store],
  ])
  globalThis.window = globalThis
  const loaderRequire = (spec) => {
    if (registry.has(spec)) return registry.get(spec)
    if (native.has(spec)) return native.get(spec)
    let file
    if (spec.startsWith('@deepseek-ai/')) {
      const parts = spec.split('/')
      const dir = NM + parts[1]
      const sub = parts.slice(2).join('/')
      const pkg = JSON.parse(readFileSync(dir + '/package.json', 'utf8'))
      const ex = pkg.exports ?? {}
      const pick = (v) => (v && typeof v === 'object') ? (v.browser ?? v.default ?? v.import ?? v.require ?? v.node) : v
      // 裸包名在浏览器里对应它的 client 包（id 就是包名）；带子路径的按 exports 走。
      let entry = sub ? pick(ex['./' + sub]) : (pick(ex['./client']) ?? pick(ex['.']))
      if (typeof entry !== 'string') entry = pkg.main
      file = dir + '/' + entry.replace(/^\.\//, '')
    } else file = nodeRequire.resolve(spec)
    const text = spec.startsWith('@deepseek-ai/') ? readFileSync(file, 'utf8') : ''
    const head = /window\.([A-Za-z_$][\w$]*)\.load\(\{id:/.exec(text)
    if (head) {
      globalThis[head[1]] = {
        load({ id, factory }) {
          if (registry.has(id)) return
          const module = { exports: {} }
          const exported = factory(loaderRequire)
          registry.set(id, exported ?? module.exports)
        },
      }
      vm.runInThisContext(text, { filename: file })
      if (registry.has(spec)) return registry.get(spec)
      throw new Error('装载器: ' + spec + ' 没有注册')
    }
    const mod = nodeRequire(file)
    registry.set(spec, mod)
    return mod
  }
  for (const rel of PLUGINS) {
    const mod = rel.includes('/') ? await import(NM + rel) : loaderRequire('@deepseek-ai/' + rel)
    ctx.plugin(typeof mod.apply === 'function' ? mod : mod.default)
  }

  // ---- 等 sessions 服务就绪 ----
  const deadline = Date.now() + readyTimeoutMs
  let sessions
  while (Date.now() < deadline) {
    try { sessions = ctx.get('sessions') } catch { sessions = undefined }
    if (sessions) break
    await sleep(200)
  }
  if (!sessions) {
    disposed = true
    for (const ws of sockets) ws.close(1000, 'bridge: sessions never became ready')
    throw new Error('DSH 客户端没在 ' + Math.round(readyTimeoutMs / 1000) + 's 内就绪（sessions 服务缺失）')
  }

  return {
    ctx,
    sessions,
    base,
    async dispose() {
      disposed = true
      for (const ws of sockets) ws.close(1000, 'bridge dispose')
      sockets.clear()
      try { await ctx.dispose() } catch { /* 已经在拆了 */ }
    },
  }
}
