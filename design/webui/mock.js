/* design/webui/mock.js —— 仓库预览用的示例数据（不是真机读数）。
   形状照 docs/webui.md §5 的 --json 约定；只有 webroot/index.html?mock 会加载它（design/webui/index.html 跳过去）。
   改 UI 改 webroot/index.html；这里只放数据。 */
window.__DSH_MOCK__ = (() => {
'use strict';
/* ═════════ 示例数据：形状照 docs/webui.md §5 的 --json 约定（不是真机读数） ═════════ */
const DSH = '/data/local/dsh';
const CTL = DSH + '/dsh-ctl';
const pad2 = (n) => String(n).padStart(2, '0');
const stamp = (t = Date.now()) => { const d = new Date(t); return `${d.getFullYear()}-${pad2(d.getMonth() + 1)}-${pad2(d.getDate())} ${pad2(d.getHours())}:${pad2(d.getMinutes())}:${pad2(d.getSeconds())}`; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const MOCK_KEYS = [
  'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGZha2UtbW9jay1rZXktZm9yLXdlYnVpLXByb3RvdHlwZQ== sample-key-1',
  'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGZha2UtbW9jay1rZXktZm9yLXdlYnVpLXByb3RvdHlwZQ== sample-key-2',
];
const MANIFEST = {
  schema: 1, state_version: 1,
  module: { id: 'Zodiac-Quill-Saga', name: 'DSH Chroot', author: 'SunsetRNE', version: '1.4.0.3', versionCode: 44, managed_features: [] },
  baked: '0.3.0-rc.2', baked_seq: 3, floor: '0.3.0-rc.2', node_floor: '26.13.1',
  distro: { name: 'ubuntu', release: 'noble', version: '24.04', libc: 'glibc' },
  paths: { root: DSH, state: DSH + '/state', base: DSH + '/base', user: DSH + '/user', active: DSH + '/active', run: DSH + '/run', container_rootfs: '/data/local/chroot-distro/ubuntu' },
  layers: { 'base/node': 'a82dfb83115450b515e9f4f1bc04b47ea1fe770790b465ed373513ec7ce24343', 'base/dsh-0.3.0-rc.2': '69acec060bb31aa1a0c083de17772e5d3ad9f8755b0249df7b31c72ec5678fdd' },
  runtime: { dsh_cmd: 'dsh', web_profile: 'web', port: 0, ssh_port: 22, host: '127.0.0.1', extra_args: ['--no-open'], trusted_hosts: ['127.0.0.1', 'localhost'] },
  access: { mode: 'local' },
  files: { provider: 'rclone', serve: 'webdav', root_in_container: '/data/shared', expose_sdcard: false },
  guards: { check_on_start: true, check_interval_sec: 300, verify_layer_hashes: true, on_violation: 'fallback_to_base' },
};
const sampleTail = (seed) => { let h = 2166136261; for (const ch of 'sample:' + seed) { h ^= ch.charCodeAt(0); h = Math.imul(h, 16777619) >>> 0; } let s = ''; for (let i = 0; i < 7; i++) { h = (Math.imul(h, 1664525) + 1013904223) >>> 0; s += h.toString(16).padStart(8, '0'); } return s; };
const LAYERS = {
  node: { dir: 'node', version: '26.13.1', sha256: 'a82dfb83115450b515e9f4f1bc04b47ea1fe770790b465ed373513ec7ce24343' },
  dsh: { dir: 'dsh-0.3.0-rc.2', version: '0.3.0-rc.2', sha256: '69acec060bb31aa1a0c083de17772e5d3ad9f8755b0249df7b31c72ec5678fdd' },
  ssh: { dir: 'ssh', version: '1.0.0', sha256: '3fce2ae0' + sampleTail('ssh') },
  bridge: { dir: 'bridge', version: '1.0.1', sha256: '2d953e20' + sampleTail('bridge') },
};
const ERR = {
  'E-L1C-MNT-001': { layer: 'L1C', status: 'verified', title: '只读 bind 其实是 rw（toybox 静默失败）', fix: 'service.sh 的 rt_make_ro：toybox 两种写法 → busybox → 仍失败则写 run/layers-rw 并在 status 显式报', probe: "grep ' /opt/dsh/current ' /proc/mounts | cut -d' ' -f4", expect: '以 ro, 开头' },
  'E-L1C-MNT-002': { layer: 'L1C', status: 'verified', title: '容器里有壳没登记的宿主挂载（android-bind）', fix: 'chroot-distro android-bind disable 后 chroot-distro unmount <distro>；或在宿主 umount 这些挂载点', probe: 'grep " <rootfs>/ " /proc/mounts | grep -v -e /opt/dsh/node -e /opt/dsh/current -e /root/.dsh -e /proc -e /dev', expect: '没有输出（在宿主执行，rootfs 前缀按实际替换）' },
  'E-L2D-PORT-001': { layer: 'L2D', status: 'verified', title: 'dsh 起来了但没在超时内报出端口', fix: '看 dsh.log；确认 /root/.dsh 可写（0700）与 PATH 里有 node；必要时 RT_READY_TIMEOUT 调大', probe: 'tail -20 <DSH_ROOT>/log/dsh.log', expect: '看到 dsh 自己打印的启动行 `dsh web: http://127.0.0.1:<port>/?token=…`' },
};
const SIG = { 'E-L1C-MNT-001': { id: 'SIG-RW-LAYERS', verdict: '完整性保护缺失（层可写）——功能不受影响，但 AI 能改自己的运行时', next: '确认 busybox 可用，或接受并在 run/layers-rw 里记账' } };
const M = { scenario: 'running', run: true, stale: false, rw: false, foreign: false, failStart: false, port: 40575, pid: 4709, sshdPid: 4490, started: 0, serviceLog: [], ctlLog: [], dshLog: [] };
const mock = { tmp: '', tmpText: '' };
const SCENARIOS = {
  running: { label: '运行中', set: { run: true } },
  stopped: { label: '已停止', set: { run: false } },
  stale: { label: '进程没了', set: { run: false, stale: true } },
  hit: { label: '诊断命中', set: { run: true, rw: true, foreign: true } },
  startfail: { label: '启动失败', set: { run: false, failStart: true } },
};
function setScenario(name) {
  Object.assign(M, { run: false, stale: false, rw: false, foreign: false, failStart: false }, SCENARIOS[name].set, { scenario: name, port: 40575, pid: 4709, sshdPid: 4490, started: Date.now() - (3 * 3600 + 12 * 60) * 1000 });
  if (name === 'stale') M.started = Date.now() - (9 * 3600 + 5 * 60) * 1000;
  M.serviceLog = [
    `[${stamp(M.started - 4000)}] bootstrap 完成：node=26.13.1 dsh=0.3.0-rc.2 ssh=1.0.0 bridge=1.0.1`,
    `[${stamp(M.started - 2500)}] runtime: dsh 就绪 pid=${M.pid} port=${M.port}（token 只进 run/dsh.json，不进日志）`,
    `[${stamp(M.started - 2400)}] started (pid ${M.pid}, dsh=dsh-0.3.0-rc.2)`,
  ];
  M.ctlLog = [`${stamp(M.started - 9000)} uid=0 pid=4127 verb="boot"`, `${stamp(Date.now() - 42 * 60000)} uid=0 pid=9310 verb="status"`, `${stamp(Date.now() - 7 * 60000)} uid=0 pid=9482 verb="diag"`];
  M.dshLog = [];
}
const ok = (stdout) => ({ errno: 0, stdout, stderr: '' });
const body = (lines, mark) => lines.join('\n') + '\n' + (mark ? `DSH_SERVICE_${mark}\n` : '');
const CG = ['cgroup memory   : 已搬到 /apps（原 /apps/me.weishu.kernelsu）', 'cgroup cpu      : 已搬到 /apps（原 /apps/me.weishu.kernelsu）', 'cgroup v2       : 无需搬（/）', 'cgroup: 搬成功 2，无需搬 1'].join('\n') + '\n';
const keyInfo = (line) => { const p = line.trim().split(/\s+/); return { type: p[0], comment: p.slice(2).join(' '), id: (p[1] || '').slice(-12) }; };
const layerJson = (kind) => { const L = LAYERS[kind], pinned = kind === 'node' || kind === 'dsh' ? MANIFEST.layers['base/' + L.dir] : null; return { kind, dir: L.dir, state: 'ok', version: L.version, sha256: L.sha256, pinned, match: pinned ? pinned === L.sha256 : null }; };

function statusJson() {
  const running = M.run, hasJson = running || M.stale;
  return {
    schema: 1,
    module: { id: 'Zodiac-Quill-Saga', name: 'DSH Chroot', version: '1.4.0.3', versionCode: 44 },
    root: DSH,
    node: { state: 'ok' },
    layer: { name: '0.3.0-rc.2', state: 'ok' },
    manifest: DSH + '/manifest.json',
    version: { kind: '', verdict: 'ok', reason: 'baked', installed: '0.3.0-rc.2', floor: '0.3.0-rc.2', baked: '0.3.0-rc.2', safeMode: false, node: '26.13.1', nodeState: 'ok', note: '' },
    dsh: { running, pid: running ? M.pid : null },
    runtime: { configured: 'real', actual: hasJson ? 'real' : null, stale: M.stale },
    workspace: { exists: true, host: DSH + '/workspace', container: '/home/workspace' },
    ssh: { state: running ? 'running' : 'stopped', pid: running ? M.sshdPid : null, port: 22, keys: MOCK_KEYS.map(keyInfo) },
    bridge: { installed: true },
    layersRw: M.rw,
    foreignMounts: M.foreign ? ['/data', '/system'] : [],
    port: running ? M.port : null,
    dshJsonStale: M.stale,
    startedAt: hasJson ? stamp(M.started) : null,
    bootstrap: 'ready',
    mode: 'local',
    active: '0.3.0-rc.2',
    layers: ['node', 'dsh', 'ssh', 'bridge'].map(layerJson),
    inbox: [],
  };
}

function diagJson() {
  const hasJson = M.run || M.stale;
  const evidence = [
    { key: 'payload', mark: 'ok', text: 'node + layer 0.3.0-rc.2' },
    M.run ? { key: 'dev/null', mark: 'ok', text: '字符设备' } : { key: 'dev/null', mark: 'na', text: '容器没起（/dev 每次启动重建，停机时不判）' },
    M.run ? { key: 'devpts', mark: 'ok', text: '已挂载' } : { key: 'devpts', mark: 'na', text: '容器没起（devpts 每次启动挂载，停机时不判）' },
    !M.run ? { key: 'layers', mark: 'na', text: 'current 未挂载（容器没起时正常）' } : M.rw ? { key: 'layers', mark: 'bad', text: 'current 是 rw（完整性保护缺失）' } : { key: 'layers', mark: 'ok', text: 'current 是 ro' },
    M.foreign ? { key: 'mounts', mark: 'bad', text: 'rootfs 下有 /data、/system 壳没登记的挂载' } : { key: 'mounts', mark: 'ok', text: '没有壳没登记的挂载' },
    { key: 'version', mark: 'ok', text: 'ok (baked) · installed=0.3.0-rc.2 floor=0.3.0-rc.2 baked=0.3.0-rc.2 safemode=0 · node=26.13.1' },
    M.run ? { key: 'port', mark: 'ok', text: String(M.port) } : M.stale ? { key: 'port', mark: 'bad', text: `run/dsh.json 在（port ${M.port}）但进程没了 —— 是上次运行留下的旧记录` } : { key: 'port', mark: 'na', text: '未运行（没在跑就不算故障）' },
  ];
  const hits = [];
  if (M.rw) hits.push('E-L1C-MNT-001');
  if (M.foreign) hits.push('E-L1C-MNT-002');
  if (M.stale) hits.push('E-L2D-PORT-001');
  return {
    schema: 1,
    subject: { root: DSH, rootfs: '/data/local/chroot-distro/ubuntu', runtime: { configured: 'real', actual: hasJson ? 'real' : null, stale: M.stale } },
    evidence,
    hits: hits.map((c) => ({ code: c, ...ERR[c] })),
    signatures: hits.filter((c) => SIG[c]).map((c) => SIG[c]),
    clean: !hits.length,
    note: hits.length ? '（只列命中的签名；一条都没列 = 这些证据的组合还没登记，按「自证」逐条确认，别猜）' : '没发现已知故障（表里任何一条都没命中）。',
  };
}

async function mockStart() {
  if (M.run) return { errno: 10, stdout: CG + body([`already running (pid ${M.pid})`], 'START already-running'), stderr: '' };
  await sleep(900);
  if (M.failStart) {
    M.dshLog = ['node: libatomic.so.1: cannot open shared object file: No such file or directory'];
    const line = 'runtime: 起不来（dsh 在 45s 内没报出端口（看 /data/local/dsh/log/dsh.log））';
    M.serviceLog.push(`[${stamp()}] ${line}`);
    return { errno: 60, stdout: CG + body([line], 'START runtime-failed'), stderr: '' };
  }
  M.run = true; M.stale = false; M.pid += 1; M.sshdPid += 1; M.port = 30000 + Math.floor(Math.random() * 30000); M.started = Date.now(); M.dshLog = [];
  const lines = [`runtime: dsh 就绪 pid=${M.pid} port=${M.port}（token 只进 run/dsh.json，不进日志）`, `started (pid ${M.pid}, dsh=dsh-0.3.0-rc.2)`];
  for (const l of lines) M.serviceLog.push(`[${stamp()}] ${l}`);
  return { errno: 0, stdout: CG + body(lines, 'START ok'), stderr: '' };
}
async function mockStop() {
  if (!M.run) { M.stale = false; return { errno: 10, stdout: CG + body(['already stopped'], 'STOP already-stopped'), stderr: '' }; }
  await sleep(500);
  M.run = false; M.stale = false;
  M.serviceLog.push(`[${stamp()}] stopped`);
  return { errno: 0, stdout: CG + body(['stopped'], 'STOP ok'), stderr: '' };
}
// 壳的 open 动词：页面不碰 token，壳决定交给浏览器什么（docs/webui.md §7.1 方案甲：不带凭据）
function mockOpen() {
  return M.run ? ok(body([`open: 已交给浏览器 http://127.0.0.1:${M.port}/`], 'OPEN ok')) : { errno: 60, stdout: body(['open: DSH 没在运行（run/dsh.json 不在）'], 'OPEN not-running'), stderr: '' };
}

async function mockExec(cmd) {
  await sleep(120 + Math.random() * 160);
  let m;
  if (cmd === `${CTL} status --json`) return ok(JSON.stringify(statusJson()) + '\n');
  if (cmd === `${CTL} diag --json`) { const d = diagJson(); return { errno: d.clean ? 0 : 1, stdout: JSON.stringify(d) + '\n', stderr: '' }; }
  if ((m = new RegExp(`^${CTL} logs --tail (\\d+)$`).exec(cmd))) return ok(M.serviceLog.slice(-Number(m[1])).join('\n') + '\nDSH_SERVICE_LOGS ok\n');
  if ((m = new RegExp(`^tail -n (\\d+) ${DSH}/log/(ctl|dsh)\\.log$`).exec(cmd))) { const src = m[2] === 'ctl' ? M.ctlLog : M.dshLog; return ok(src.slice(-Number(m[1])).join('\n') + (src.length ? '\n' : '')); }
  if (cmd === `cat ${DSH}/manifest.json`) return ok(JSON.stringify(MANIFEST, null, 2) + '\n');
  if (cmd === `cat ${DSH}/run/bootstrap.json`) return ok('{"state":"ready","stage":"ready","progress":100,"error":"","payload":"0.3.0-rc.2"}\n');
  if ((m = new RegExp(`^printf '%s' '([A-Za-z0-9+/=]+)' \\| base64 -d > '(${DSH}/run/tmp/webui-key\\.[0-9a-z]+\\.pub)'$`).exec(cmd))) { mock.tmp = m[2]; mock.tmpText = new TextDecoder().decode(Uint8Array.from(atob(m[1]), (c) => c.charCodeAt(0))); return ok(''); }
  if ((m = new RegExp(`^${CTL} ssh authorize '(${DSH}/run/tmp/webui-key\\.[0-9a-z]+\\.pub)'$`).exec(cmd))) {
    if (m[1] !== mock.tmp) return { errno: 30, stdout: '', stderr: 'ssh authorize: 公钥文件不存在' };
    const ls = mock.tmpText.split(/\r?\n/).filter((l) => l.trim() !== '' && !l.trim().startsWith('#'));
    const bad = ls.filter((l) => !/^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+=*(\s.*)?$/.test(l)).length;
    if (!ls.length || bad) return { errno: 30, stdout: CG + body([`ssh authorize: 拒绝 —— 共 ${ls.length} 行，其中 ${bad} 行不是干净的公钥；什么都没写`], 'SSH bad-key'), stderr: '' };
    MOCK_KEYS.push(...ls);
    return ok(CG + body([`ssh authorize: 新增 ${ls.length} 把、已存在 0 把（共 ${ls.length} 行公钥）→ ${DSH}/ssh/authorized_keys`], 'SSH ok'));
  }
  if ((m = new RegExp(`^rm -f '(${DSH}/run/tmp/webui-key\\.[0-9a-z]+\\.pub)'$`).exec(cmd))) { mock.tmp = ''; mock.tmpText = ''; return ok(''); }
  if (cmd === `${CTL} start`) return mockStart();
  if (cmd === `${CTL} stop`) return mockStop();
  if (cmd === `${CTL} restart`) { const s = await mockStop(); if (s.errno === 20) return s; return mockStart(); }
  if (cmd === `${CTL} open`) return mockOpen();
  return { errno: 127, stdout: '', stderr: `mock: 不在白名单里的命令：${cmd}` };
}
return { exec: mockExec, scenarios: SCENARIOS, set: setScenario, current: () => M.scenario };
})();
