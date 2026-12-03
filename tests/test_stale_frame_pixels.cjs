// 遮罩必须按「屏幕像素」撤, 不能按元数据撤。
// 真机症状: 四宫格四路同时显示同一块旧画面(街道/车侧面), 当前片段却是地库;
// iOS 在没有新帧时 readyState 仍 >=2、rvfc 的 mediaTime 也已到 seek 目标,
// 于是 26.0.30 的遮罩在 6 秒兜底/首个回调时被撤掉, 露出那块保留帧。
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const source = fs.readFileSync(path.join(__dirname, '..', 'sentry-viewer.py'), 'utf8');

function block(start, endMarker = '\n}') {
  const at = source.indexOf(start);
  assert(at >= 0, start);
  const stop = source.indexOf(endMarker, at) + endMarker.length;
  return source.slice(at, stop);
}

const sigConst = (source.match(/const SIG_W = \d+, SIG_H = \d+;/) || [])[0];
assert(sigConst, 'SIG_W/SIG_H');
const code = [
  sigConst,
  block('function frameSig('),
  block('function sigDiff('),
  block('function staleOn('),
  block('function staleOffIfCurrent('),
  'globalThis.__on = staleOn; globalThis.__off = staleOffIfCurrent;',
].join('\n');

function harness() {
  const clock = {now: 0, seq: 1};
  const timers = new Map();
  const frame = {value: 100};
  const ctx = {
    document: {
      createElement() {
        return {
          width: 0, height: 0, _c: null,
          getContext() {
            return {
              drawImage() {},
              getImageData() {
                const d = new Uint8ClampedArray(40 * 24 * 4);
                d.fill(frame.value);
                return {data: d};
              },
            };
          },
        };
      },
    },
    performance: {now: () => clock.now},
    setTimeout(fn) { const id = clock.seq++; timers.set(id, fn); return id; },
    clearTimeout(id) { timers.delete(id); },
    Uint8Array, Uint8ClampedArray, Math, Number, Object, Array, isFinite, Map, Set,
  };
  vm.createContext(ctx);
  vm.runInContext(code, ctx);
  const step = (ms = 150) => {
    clock.now += ms;
    const pending = [...timers.entries()];
    timers.clear();
    pending.forEach(([, fn]) => fn());
  };
  return {ctx, frame, step, clock, timers};
}

function makeVideo() {
  const classes = new Set();
  const mask = {
    classList: {
      add: c => classes.add(c),
      remove: c => classes.delete(c),
      contains: c => classes.has(c),
    },
    isConnected: true,
  };
  const cell = {
    querySelector: sel => (sel === '.stale' ? mask : null),
    append: () => {},
  };
  return {
    videoWidth: 1280, videoHeight: 960, currentTime: 0, readyState: 4,
    dataset: {}, parentElement: cell,
    _classes: classes,
    _mask: mask,
    addEventListener: () => {},
  };
}

function masked(v) { return v._classes.has('on'); }

// 1) 元数据「就绪」但屏幕一直是同一帧 -> 遮罩必须留着
{
  const h = harness();
  const v = makeVideo();
  h.ctx.__on(v, 0);
  assert.ok(masked(v), '上遮罩');
  for (let i = 0; i < 12; i++) h.step();       // 约 1.8s, readyState 一直是 4
  assert.ok(masked(v), '同一帧持续呈现时不能撤罩');
  v.readyState = 4;
  h.step();
  assert.ok(masked(v), 'readyState 就绪不是撤罩理由');
}

// 2) 屏幕像素真的变了 -> 撤罩
{
  const h = harness();
  const v = makeVideo();
  h.ctx.__on(v, 0);
  h.step();
  h.frame.value = 200;
  h.step();
  assert.ok(!masked(v), '新画面到达后应撤罩');
}

// 3) staleOffIfCurrent 不再按 timeupdate/seeked 撤罩
{
  const h = harness();
  const v = makeVideo();
  h.ctx.__on(v, 0);
  h.ctx.__off(v);
  assert.ok(masked(v), 'staleOffIfCurrent 不得撤罩');
}

// 4) 长时间同一帧: 不撤罩(降频继续等), 后面真的变了立刻撤
{
  const h = harness();
  const v = makeVideo();
  h.ctx.__on(v, 0);
  for (let i = 0; i < 60; i++) h.step(400);     // 约 24s, 一直同一帧
  assert.ok(masked(v), '超时不能撤罩 —— 露出保留帧比黑屏更糟');
  h.frame.value = 30;
  h.step(600);
  assert.ok(!masked(v), '降频轮询也要能捕捉到之后的画面变化');
}

// 5) 上遮罩时完全没有画面(元素还没解码) -> 没有旧帧可挡, 第一帧就撤罩
//    否则静止场景(地库/墙)像素永远不变, 遮罩退不掉, 整格一直是黑的
{
  const h = harness();
  const v = makeVideo();
  v.videoWidth = 0; v.videoHeight = 0;
  h.ctx.__on(v, 0);
  h.step(50);
  assert.ok(masked(v), '还没有画面时先盖着');
  v.videoWidth = 1280; v.videoHeight = 960;
  h.step(150);
  assert.ok(!masked(v), '本来就没有旧帧, 第一帧应立刻撤罩');
}

// 6) 空白(全黑)帧不能当基准, 否则旧帧一出现就会被当成"新画面"
{
  const h = harness();
  const v = makeVideo();
  h.frame.value = 0;
  h.ctx.__on(v, 0);
  h.step();
  h.step();
  h.frame.value = 90;              // 旧帧被画了出来
  h.step();
  assert.ok(masked(v), '全黑 → 旧帧 不算画面切换');
  h.frame.value = 150;             // 真正的新帧
  h.step();
  assert.ok(!masked(v), '真正的新帧应撤罩');
}

// 7) 片尾(ended): 缓冲已播到这一路自己的结尾, 屏上那帧只能是它自己的最后一帧
//    -> 必须撤罩, 否则最后两秒整格一直黑着
{
  const h = harness();
  const v = makeVideo();
  h.ctx.__on(v, 0);
  h.step();
  assert.ok(masked(v), '上遮罩');
  v.currentTime = 9.8; v.ended = true;
  h.step(150);
  assert.ok(!masked(v), 'ended 应立刻撤罩');
}

// 8) 已在播放且前进 >= 0.5s: 解码器确实在按这一路的缓冲出帧, 不是停在旧帧上等数据
//    -> 有界放行(否则静止场景/片尾永远退不掉遮罩, 整格全黑)
{
  const h = harness();
  const v = makeVideo();
  h.ctx.__on(v, 0);
  h.step(150);
  v.currentTime = 0.6;                 // 前进 0.6s, readyState 4, 未 seek
  h.step(150);                          // 累计 300ms, 还没到 1.2s 窗口
  assert.ok(masked(v), '放行需要至少 1.2s 观察窗口');
  for (let i = 0; i < 6; i++) h.step(150);
  assert.ok(!masked(v), '播放确实在前进时应撤罩');
}

// 9) 前进但不足 0.5s(卡在同一帧上等数据) -> 不许撤罩
{
  const h = harness();
  const v = makeVideo();
  h.ctx.__on(v, 0);
  h.step(150);
  v.currentTime = 0.3;
  for (let i = 0; i < 12; i++) h.step(150);   // 约 1.8s
  assert.ok(masked(v), '只前进 0.3s 不能算在正常出帧');
}

console.log('stale frame pixel gate: ok');
