// 分片归属校验: 链路里若把别人的分片塞回来, 必须丢弃重试, 绝不能 append 进这一路
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');

const source = fs.readFileSync(path.join(__dirname, '..', 'sentry-viewer.py'), 'utf8');
const begin = source.indexOf('function previewStream(');
const code = source.slice(begin, source.indexOf('\n}', begin) + 2);
assert.ok(code.includes('X-Preview-Key'), 'previewStream must verify part identity');

function harness() {
  let now = 0, tick, media, failures = 0, appended = [];
  const requests = [], deadlines = [];
  const ranges = [];
  const buffer = {
    updating: false,
    buffered: { get length() { return ranges.length; }, start: i => ranges[i][0], end: i => ranges[i][1] },
    appendBuffer(data) { appended.push(data); ranges.push([10, 11]); },
    addEventListener() {}
  };
  const video = { dataset: {}, currentTime: 10.4, seeking: false, addEventListener() {}, buffered: buffer.buffered };
  const ctx = vm.createContext({
    AbortController, URLSearchParams, video, buffer,
    URL: { createObjectURL: () => 'blob:test', revokeObjectURL() {} },
    MediaSource: class {
      constructor() { media = this; this.readyState = 'open'; }
      addEventListener(type, cb) { this.open = cb; }
      addSourceBuffer() { return buffer; }
    },
    performance: { now: () => now },
    setTimeout: (cb, ms) => { deadlines.push(ms); return deadlines.length; }, clearTimeout() {},
    setInterval: cb => { tick = cb; return 1; }, clearInterval() {},
    fetch: (url, { signal }) => new Promise((resolve, reject) => {
      const request = { url, resolve, reject, aborted: false };
      requests.push(request);
      signal.addEventListener('abort', () => { request.aborted = true; reject(Error('aborted')); });
    }),
    previewMime: () => '', supportsPreviewMse: () => true, hasPreviewLead: () => false,
    previewPartURL: (key, name, params) => (key ? '/api/pp/' + key + '/' + name : '/api/playback-preview/' + name) + '?' + params,
    bufferedPosition: (_v, at) => at, PREVIEW_START_SECONDS: 1.5, PREVIEW_HD_START_SECONDS: 2.5,
    PREVIEW_HD_READ_AHEAD_SECONDS: 12, editingSeek: false, wantedPlay: true, baseRate: 1,
    camSel: 'front', overviewPosition: null, watchId: 'a'.repeat(32),
    updateBufferedTimeline() {}, onFailure: () => { failures++; }
  });
  vm.runInContext(code, ctx);
  vm.runInContext("previewStream(video,{url:'/media/RecentClips/x/x-back.mp4',duration:60},1,'480p',new AbortController().signal,onFailure,'0123456789abcdef')", ctx);
  ranges.push([10, 11]);
  delete video.dataset.startBuffer;
  media.open();
  // 真实宏任务, 等 fetch/arrayBuffer 的 promise 链跑完 (沙箱内的 setTimeout 是受控桩)
  const flush = async () => { for (let i = 0; i < 4; i++) await new Promise(r => setTimeout(r, 4)); };
  return { requests, deadlines, appended, flush, tick: () => tick(), clock: t => { now = t; }, failures: () => failures };
}

// 按请求本身构造"正确归属"的响应, 便于用 over 覆盖出"别人的分片"
const reply = (over = {}, req = null) => {
  const part = req ? (new URL(req.url, 'http://x').searchParams.get('part') || '0') : '0';
  return {
    status: 200, ok: true,
    headers: { get: n => ({ 'X-Preview-Key': '0123456789abcdef', 'X-Preview-Part': part, 'X-Preview-Src': 'x-back.mp4', ...over })[n] ?? null },
    arrayBuffer: async () => new Uint8Array([1, 2, 3])
  };
};

(async () => {
  // 1. 正确归属: append, 且 URL 把身份写在路径里
  let h = harness();
  h.clock(100); h.tick(); await h.flush();
  assert.equal(h.requests.length, 1);
  assert.match(h.requests[0].url, /^\/api\/pp\/0123456789abcdef\/\d+\.mp4\?/, 'part identity belongs to the path, not the query');
  h.requests[0].resolve(reply({}, h.requests[0])); await h.flush();
  assert.equal(h.appended.length, 1, 'matching part is appended');
  assert.equal(h.failures(), 0);

  // 2. 别人的画面 (key 不符): 不 append, 换 nonce 重取
  h = harness();
  h.clock(100); h.tick(); await h.flush();
  const before = h.requests[0].url;
  h.requests[0].resolve(reply({ 'X-Preview-Key': 'ffffffffffffffff' })); await h.flush();
  assert.equal(h.appended.length, 0, 'foreign part must never reach the decoder');
  assert.equal(h.failures(), 0, 'one bad part is recoverable');
  h.clock(400); h.tick(); await h.flush();
  assert.equal(h.requests.length, 2, 'retry with a fresh nonce');
  assert.notEqual(h.requests[1].url, before, 'retry must not reuse the poisoned URL');
  h.requests[1].resolve(reply({}, h.requests[1])); await h.flush();
  assert.equal(h.appended.length, 1, 'recovered after a bad part');

  // 3. 分段错位 (part 不符) 同样拦截
  h = harness();
  h.clock(100); h.tick(); await h.flush();
  h.requests[0].resolve(reply({ 'X-Preview-Part': '999' })); await h.flush();
  assert.equal(h.appended.length, 0, 'wrong segment must not be appended');

  // 4. 摄像头错位 (src 不符)
  h = harness();
  h.clock(100); h.tick(); await h.flush();
  h.requests[0].resolve(reply({ 'X-Preview-Src': 'x-front.mp4' })); await h.flush();
  assert.equal(h.appended.length, 0, 'other camera must not be appended');

  // 5. 一直拿到别人的画面: 有界失败, 宁可不播也不显示错画面
  h = harness();
  for (let i = 0; i < 8 && h.failures() === 0; i++) {
    h.clock(1000 * (i + 1)); h.tick(); await h.flush();
    const last = h.requests[h.requests.length - 1];
    if (last) last.resolve(reply({ 'X-Preview-Part': '99' }));
    await h.flush();
  }
  assert.equal(h.appended.length, 0);
  assert.equal(h.failures(), 1, 'persistent foreign parts fail the cell instead of showing a wrong frame');

  console.log('PASS: preview part identity gate (path-keyed URL + header binding)');
})();
