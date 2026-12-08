#!/usr/bin/env node
/**
 * 盒音工坊 · 有限状态空间模型检测 + 协议/音频属性测试 + 基准测速（Node 22+，零外部依赖）
 *
 * 直接加载 entry/src/main/ets 真实源码：
 * 1. SppConnectGate 全状态空间 BFS（严格调度 + 乱序陈旧回调对抗调度）
 * 2. LinkConnector + SppConnectGate 闭环重试/升级 BFS（验证无死循环、无误升级）
 * 3. ByteUtils / MbbProtocol / PacketAssembler / WavCodec / AudioConvertService / ToneUploader / RatingService 属性测试
 * 4. 纯 CPU 热路径微基准（CRC16、拆包重组、Hex 编解码、音频转换与峰值计算）
 */
import { createHash } from 'node:crypto';
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join, relative } from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath, pathToFileURL } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const ETS = join(ROOT, 'entry/src/main/ets');
const TMP = join(ROOT, '.verify-tmp/invariants');

const SOURCES = [
  'common/utils/ByteUtils.ets',
  'models/ToneModel.ets',
  'services/bluetooth/MbbProtocol.ets',
  'services/bluetooth/ToneTypes.ets',
  'services/write/WriteTypes.ets',
  'services/write/SppConnectGate.ets',
  'services/write/FastRejectPolicy.ets',
  'services/write/PacketInbox.ets',
  'services/write/ToneUploader.ets',
  'services/audio/WavCodec.ets',
  'services/AudioConvertService.ets',
  'services/SettingsService.ets',
  'services/RatingService.ets'
];

const KITS = {
  'AbilityKit': 'export const common = {};\n',
  'ArkData': 'export const preferences = {};\n',
  'BasicServicesKit': 'export class BusinessError extends Error { code = 0; }\n',
  'PerformanceAnalysisKit': 'export const hilog = {};\n',
  'CryptoArchitectureKit': 'export const cryptoFramework = {};\n',
  'AppGalleryKit': 'export const commentManager = { showCommentDialog: async () => {} };\n'
};

function constantSubset() {
  const text = readFileSync(join(ETS, 'common/constants/AppConstants.ets'), 'utf8');
  const wanted = ['ToneSpec', 'MbbSpec', 'AppStorageKey'];
  const blocks = [
    'export const DeviceSupportLevel = { VERIFIED: 1, OFFICIAL: 2, UNKNOWN: 3 } as const;'
  ];
  for (const name of wanted) {
    const match = new RegExp(`export class ${name} \\{[\\s\\S]*?\\n\\}`).exec(text);
    if (!match) throw new Error(`Missing ${name} in AppConstants.ets`);
    blocks.push(match[0]);
  }
  const dsMatch = /export interface SupportedDevice[\s\S]*?export class DeviceSupport \{[\s\S]*?\n\}/.exec(text);
  if (dsMatch) blocks.push(dsMatch[0]);
  return `import { I18n } from '../i18n/I18n.ts';\n` + blocks.join('\n\n') + '\n';
}

function rewrite(target, text) {
  let out = text;
  out = out.replace(/from '(@kit\.[A-Za-z]+)'/g, (_all, spec) => {
    const name = spec.slice(5);
    const rel = relative(dirname(target), join(TMP, 'kit', `${name}.ts`)).replace(/\\/g, '/');
    return `from '${rel.startsWith('.') ? rel : `./${rel}`}'`;
  });
  out = out.replace(/from '(\.[^']*)'/g, (all, spec) => {
    return spec.endsWith('.ts') ? all : `from '${spec}.ts'`;
  });
  const typeModules = {
    'ToneModel.ts': new Set(['PcmAudio', 'SourceAudio', 'ConvertOptions', 'ConvertResult', 'ToneEntry', 'ToneIndex', 'WavePeaks']),
    'WriteTypes.ts': new Set(['StepProgress', 'StageProgress', 'TraceSink', 'UploadPort']),
    'SettingsService.ts': new Set(['RatingState', 'AppSettings', 'TimelineSnapshot']),
    'AppConstants.ts': new Set(['DeviceVerdict', 'SupportedDevice'])
  };
  out = out.replace(/import\s*\{([\s\S]*?)\}\s*from\s*'([^']+)';/g, (full, inner, spec) => {
    const base = spec.split('/').pop();
    const typeSet = typeModules[base];
    if (!typeSet) return full;
    const items = inner.split(',').map((s) => s.trim()).filter(Boolean);
    const vals = items.filter((x) => !typeSet.has(x));
    const types = items.filter((x) => typeSet.has(x));
    const lines = [];
    if (vals.length) lines.push(`import { ${vals.join(', ')} } from '${spec}';`);
    if (types.length) lines.push(`import type { ${types.join(', ')} } from '${spec}';`);
    return lines.join('\n');
  });
  return out;
}

function writeStub(rel, code) {
  const p = join(TMP, rel);
  mkdirSync(dirname(p), { recursive: true });
  writeFileSync(p, code, 'utf8');
}

function prepareWorkspace() {
  rmSync(TMP, { recursive: true, force: true });
  mkdirSync(join(TMP, 'kit'), { recursive: true });
  for (const [k, v] of Object.entries(KITS)) writeFileSync(join(TMP, 'kit', `${k}.ts`), v, 'utf8');
  writeStub('common/utils/Logger.ts', `export class Logger {
  static setSink() {} static dev() {} static debug() {} static info() {} static warn() {} static error() {} static exception() {}
}\n`);
  writeStub('common/utils/Sha256Utils.ts', `import { createHash } from 'node:crypto';
export class Sha256Utils {
  static digest(data: Uint8Array): Uint8Array { return new Uint8Array(createHash('sha256').update(Buffer.from(data)).digest()); }
}\n`);
  writeStub('common/utils/FormatUtils.ts', `export class FormatUtils {
  static seconds(ms: number): string { return (ms/1000).toFixed(2) + 's'; }
  static bytes(n: number): string { return n + 'B'; }
}\n`);
  writeStub('common/i18n/I18n.ts', `export class I18n {
  static t(key: string): string { return key; }
  static f(key: string, args: string[]): string { return \`\${key}:\${args.join(',')}\`; }
}\n`);
  writeStub('common/constants/AppConstants.ts', constantSubset());
  for (const rel of SOURCES) {
    const target = join(TMP, rel.replace(/\.ets$/, '.ts'));
    mkdirSync(dirname(target), { recursive: true });
    writeFileSync(target, rewrite(target, readFileSync(join(ETS, rel), 'utf8')), 'utf8');
  }
}

function assert(cond, msg) {
  if (!cond) throw new Error(msg);
}

prepareWorkspace();

let failed = false;
try {
  const load = (rel) => import(pathToFileURL(join(TMP, rel)).href);
  const { ByteUtils } = await load('common/utils/ByteUtils.ts');
  const { MbbProtocol, PacketAssembler } = await load('services/bluetooth/MbbProtocol.ts');
  const { SppConnectGate, GATE_HUNG_TAG } = await load('services/write/SppConnectGate.ts');
  const { BurstAction, FastRejectContext, FastRejectOutcome, FastRejectPolicy } = await load('services/write/FastRejectPolicy.ts');
  const { ToneUploader } = await load('services/write/ToneUploader.ts');
  const { UploadTiming } = await load('services/write/WriteTypes.ts');
  const { parseWavHeader, decodeWavSamples, wrapPcmAsWav } = await load('services/audio/WavCodec.ts');
  const { AudioConvertService } = await load('services/AudioConvertService.ts');
  const { RatingService } = await load('services/RatingService.ts');
  const { ToneSpec, DeviceSupport, DeviceSupportLevel } = await load('common/constants/AppConstants.ts');
  const { AckTimeoutError, ToneErrorReason } = await load('services/bluetooth/ToneTypes.ts');

  // 1. Exhaustive BFS model check of SppConnectGate
  const MAX_SEQ = 4;
  const makeGate = (s) => {
    const g = new SppConnectGate();
    Object.assign(g, {
      requestSeq: s.requestSeq, inFlightSeq: s.inFlightSeq, hungSeq: s.hungSeq,
      hungOpen: s.hungOpen, hungSecureMode: s.hungSecureMode,
      probeArmed: s.probeArmed, fastRejected: s.fastRejected, pendingTimeouts: s.pendingTimeouts
    });
    return g;
  };
  const snapGate = (g, timedOutSeqs) => ({
    requestSeq: g.requestSeq, inFlightSeq: g.inFlightSeq, hungSeq: g.hungSeq,
    hungOpen: g.hungOpen, hungSecureMode: g.hungSecureMode,
    probeArmed: g.probeArmed, fastRejected: g.fastRejected, pendingTimeouts: g.pendingTimeouts,
    timedOutSeqs: [...timedOutSeqs].sort((a, b) => a - b)
  });
  const exploreGate = (allowOutOfOrder) => {
    const init = {
      requestSeq: 0, inFlightSeq: 0, hungSeq: 0, hungOpen: false, hungSecureMode: false,
      probeArmed: false, fastRejected: false, pendingTimeouts: 0, timedOutSeqs: []
    };
    const visited = new Set([JSON.stringify(init)]);
    const queue = [init];
    let violations = 0;
    while (queue.length > 0) {
      const cur = queue.shift();
      assert(cur.pendingTimeouts === cur.timedOutSeqs.length, 'pendingTimeouts mismatch');
      assert(!cur.hungOpen || cur.timedOutSeqs.includes(cur.hungSeq), 'hungOpen without pending hungSeq');
      assert(!cur.probeArmed || cur.hungOpen, 'probeArmed without hungOpen');
      assert(cur.inFlightSeq <= cur.requestSeq && cur.hungSeq <= cur.requestSeq, 'seq out of bounds');

      const actions = [];
      if (cur.requestSeq < MAX_SEQ) actions.push({ run: (g) => g.acquire() });
      actions.push({ run: (g) => g.armProbe() });
      const settleSeqs = allowOutOfOrder
        ? Array.from({ length: cur.requestSeq }, (_, i) => i + 1)
        : (cur.inFlightSeq > 0 ? [cur.inFlightSeq] : []);
      for (const s of settleSeqs) {
        for (const [ok, fast] of [[true, false], [false, false], [false, true]]) {
          actions.push({
            run: (g) => {
              const prevIn = g.inFlightSeq, prevHung = g.hungOpen, prevProbe = g.probeArmed;
              g.onSettled(s, ok, fast);
              if (s !== prevIn) {
                if (prevIn !== 0 && g.inFlightSeq === 0) violations++;
                if (prevHung !== g.hungOpen || prevProbe !== g.probeArmed) violations++;
              }
            }
          });
        }
      }
      if (cur.inFlightSeq > 0) {
        for (const sec of [false, true]) {
          actions.push({ extra: cur.inFlightSeq, run: (g) => g.onTimeout(cur.inFlightSeq, sec) });
        }
      }
      for (const ts of cur.timedOutSeqs) {
        for (const ok of [false, true]) {
          actions.push({ consume: ts, run: (g) => g.onLate(ts, ok) });
        }
      }
      for (const act of actions) {
        const g = makeGate(cur);
        const nextTimed = new Set(cur.timedOutSeqs);
        try { act.run(g); } catch {}
        if (act.extra !== undefined) nextTimed.add(act.extra);
        if (act.consume !== undefined) nextTimed.delete(act.consume);
        const next = snapGate(g, nextTimed);
        const k = JSON.stringify(next);
        if (!visited.has(k)) { visited.add(k); queue.push(next); }
      }
    }
    return { states: visited.size, violations };
  };

  const gStrict = exploreGate(false);
  const gOoo = exploreGate(true);
  assert(gStrict.violations === 0 && gOoo.violations === 0, 'SppConnectGate invariant violation');
  console.log(`✓ SppConnectGate BFS (MAX_SEQ=${MAX_SEQ}): strict=${gStrict.states} states (0 violations), ooo=${gOoo.states} states (0 violations)`);

  // 2. Closed-loop LinkConnector + SppConnectGate BFS
  {
    const init = {
      gate: { req: 0, inFlight: 0, hungSeq: 0, hungOpen: false, hungSec: false, probeArmed: false, fastRejected: false, pending: 0 },
      wedgedPrev: false
    };
    const cloneG = (g) => {
      const o = new SppConnectGate();
      Object.assign(o, {
        requestSeq: g.req, inFlightSeq: g.inFlight, hungSeq: g.hungSeq, hungOpen: g.hungOpen,
        hungSecureMode: g.hungSec, probeArmed: g.probeArmed, fastRejected: g.fastRejected, pendingTimeouts: g.pending
      });
      return o;
    };
    const exportG = (o) => ({
      req: o.requestSeq, inFlight: o.inFlightSeq, hungSeq: o.hungSeq, hungOpen: o.hungOpen,
      hungSec: o.hungSecureMode, probeArmed: o.probeArmed, fastRejected: o.fastRejected, pending: o.pendingTimeouts
    });
    const queue = [{ state: init, depth: 0 }];
    const seen = new Set([JSON.stringify(init)]);
    let transitions = 0;
    while (queue.length > 0) {
      const { state, depth } = queue.shift();
      if (depth >= 4) continue;
      for (const o1 of ['ok', 'reject', 'fast_reject', 'timeout_stalled', 'timeout_cancelled']) {
        for (const o2 of ['ok', 'fast_reject', 'reject']) {
          const g = cloneG(state.gate);
          let wedgedPrev = state.wedgedPrev;
          let fastSeen = 0, roundEnd = '', acquired = 0;
          for (const outcome of [o1, o2]) {
            try {
              const t = g.acquire();
              acquired++;
              if (outcome === 'ok') { g.onSettled(t.seq, true, false); wedgedPrev = false; roundEnd = 'CONNECTED'; break; }
              if (outcome === 'reject') g.onSettled(t.seq, false, false);
              if (outcome === 'fast_reject') { g.onSettled(t.seq, false, true); fastSeen++; }
              if (outcome === 'timeout_stalled') { g.onTimeout(t.seq, false); g.armProbe(); wedgedPrev = true; roundEnd = 'STALLED'; break; }
              if (outcome === 'timeout_cancelled') { g.onTimeout(t.seq, false); roundEnd = 'CANCELLED'; break; }
            } catch (e) {
              if (e.diagnostic.startsWith(GATE_HUNG_TAG)) {
                if (g.shouldEscalateHung(fastSeen, wedgedPrev)) { wedgedPrev = true; roundEnd = 'WEDGED'; }
                else { g.armProbe(); wedgedPrev = true; roundEnd = 'STALLED'; }
                break;
              }
            }
          }
          if (!roundEnd) roundEnd = (wedgedPrev && fastSeen > 0) ? 'WEDGED' : 'FAILED';
          transitions++;
          assert(!(state.gate.hungOpen && !state.gate.probeArmed && !state.gate.fastRejected && roundEnd === 'WEDGED' && acquired === 0), 'cold hung skipped probe');
          assert(!(state.gate.hungOpen && !state.gate.probeArmed && roundEnd === 'STALLED' && !g.isProbeArmed()), 'STALLED without armProbe');
          assert(!(o1 === 'fast_reject' && state.gate.hungOpen && state.gate.probeArmed && wedgedPrev && roundEnd !== 'WEDGED'), 'missed WEDGED escalation');
          const next = { gate: exportG(g), wedgedPrev };
          if (next.gate.req <= 6) {
            const k = JSON.stringify(next);
            if (!seen.has(k)) { seen.add(k); queue.push({ state: next, depth: depth + 1 }); }
          }
        }
      }
    }
    console.log(`✓ LinkConnector + SppConnectGate closed-loop BFS: ${transitions} transitions across ${seen.size} states (0 violations)`);
  }

  // 3. Fuzz & counterexample verification across codecs & protocol
  {
    const badBits = wrapPcmAsWav(new ArrayBuffer(16), 16000, 1);
    new DataView(badBits).setUint16(34, 0, true);
    const hdr = parseWavHeader(badBits);
    const zeroFmt = Object.assign({}, hdr.format, { bitsPerSample: 0 });
    assert(!hdr.ok && !decodeWavSamples(new ArrayBuffer(16), zeroFmt).ok, 'zero-bits WAV must fail cleanly');

    const pkg = MbbProtocol.tonePackage(new Uint8Array(64), '一二三四五六七八九十十一');
    assert(pkg[52 + 30] === 0 && pkg[52 + 31] === 0, 'tonePackage UTF-8 truncation boundary broken');
    assert(Buffer.from(ByteUtils.utf8('🎵')).toString('hex') === 'f09f8eb5', 'UTF-8 surrogate pair mismatch');

    const verdict = DeviceSupport.judge('BTFT0027', ['Unknown']);
    assert(verdict.level === DeviceSupportLevel.VERIFIED, 'DeviceSupport judge mismatch');

    // ToneUploader anomalous 09 05 guard
    let clock = 0;
    const replies = [
      new Uint8Array([0x09, 0x01, 127, 4, 0, 0x01, 0x86, 0xa0]),
      new Uint8Array([0x09, 0x02, 3, 2, 0x03, 0xc9]),
      new Uint8Array([0x09, 0x05, 1, 4, 0, 0, 0, 100, 2, 4, 0, 0, 0, 100]),
      new Uint8Array([0x09, 0x06])
    ];
    const port = {
      send: async () => {}, sendWindow: async () => {}, chunkHint: () => {},
      next: async (ms) => { if (replies.length) return replies.shift(); clock += ms; throw new AckTimeoutError(); },
      preselect: async () => true, idle: async () => {}, now: () => clock
    };
    const timing = new UploadTiming();
    timing.totalMs = 10000; timing.idleMs = 100; timing.transferSliceMs = 10; timing.flushMs = 200; timing.flushSliceMs = 10; timing.confirmMs = 50;
    const up = new ToneUploader(port, timing, () => {}, () => {}, (p, _n, m) => ByteUtils.concat([p, m]));
    let report = null;
    let err = null;
    try { report = await up.run(new Uint8Array(1000), 2); } catch (e) { err = e; }
    assert(report === null && err !== null && err.reason === ToneErrorReason.FLUSH_TIMEOUT,
      'ToneUploader premature 09 05 guard failed');

    // RatingService low-frequency gating & stepped cooldown invariants
    const DAY = 24 * 60 * 60 * 1000;
    const HOUR = 60 * 60 * 1000;
    const T0 = 1_700_000_000_000;
    assert(RatingService.skipReason({ writeCount: 0, firstUseAt: 0, lastFailAt: 0, nextAskAt: 0, askCount: 0 }, T0) !== null,
      'RatingService must reject 0 writes');
    assert(RatingService.skipReason({ writeCount: 1, firstUseAt: T0, lastFailAt: 0, nextAskAt: 0, askCount: 0 }, T0) === null,
      'RatingService must allow 1st write immediately without 72h gate');
    assert(RatingService.engageSkipReason({ writeCount: 1, firstUseAt: T0 - HOUR + 1, lastFailAt: 0, nextAskAt: 0, askCount: 0 }, T0) !== null,
      'RatingService engage trigger must enforce 1h guard');
    assert(RatingService.engageSkipReason({ writeCount: 1, firstUseAt: T0 - HOUR, lastFailAt: 0, nextAskAt: 0, askCount: 0 }, T0) === null,
      'RatingService engage trigger must allow >=1h returning user');
    assert(RatingService.shownCooldownMs(0) === 3 * DAY && RatingService.shownCooldownMs(1) === 30 * DAY,
      'RatingService stepped shown cooldown mismatch');
    assert(RatingService.cooldownPolicy(1021500001).ms === 1 * DAY && RatingService.cooldownPolicy(1021500006).ms === 7 * DAY,
      'RatingService error cooldown policy mismatch');

    // FastRejectPolicy exhaustive state-space BFS across multi-round & burst combinations
    {
      const cloneP = (s) => {
        const p = new FastRejectPolicy();
        p.cleanStreak = s.streak;
        p.firstTransientAt = s.firstAt;
        return p;
      };
      const init = { streak: 0, firstAt: 0, wedgedPrev: false, hung: false, pending: 0, openCount: 0 };
      const q = [{ st: init, depth: 0 }];
      const visited = new Set([JSON.stringify(init)]);
      let checks = 0;
      while (q.length > 0) {
        const { st, depth } = q.shift();
        assert((st.streak > 0) === (st.firstAt > 0), 'FastRejectPolicy streak/timestamp mismatch');
        if (depth >= 4) continue;
        for (const ev of ['clean_fast_burst', 'ok', 'hung_fast', 'open_fast', 'busy_fast']) {
          const p = cloneP(st);
          let { wedgedPrev, hung, pending, openCount } = st;
          if (ev === 'ok') {
            p.recordSuccess(1000 + depth * 1000);
            wedgedPrev = false; hung = false; pending = 0; openCount = 0;
            assert(p.streakCount() === 0 && p.transientSince() === 0, 'recordSuccess failed to reset');
          } else {
            if (ev === 'hung_fast') { hung = true; pending = Math.min(2, pending + 1); }
            if (ev === 'open_fast') { openCount = 1; }
            const ctx = new FastRejectContext(hung, pending, openCount, ev === 'busy_fast', wedgedPrev);
            const clean = p.isCleanStack(ctx);
            assert(clean === (!hung && pending === 0 && openCount === 0 && ev !== 'busy_fast' && !wedgedPrev), 'isCleanStack mismatch');
            // Burst action check across backoffUsed & remaining budget combinations
            for (const used of [false, true]) {
              for (const rem of [3000, 5000, 11000]) {
                const act = p.evaluateBurst(4, 4, used, rem, 5000, ctx);
                if (clean && !used && rem >= 5000) assert(act === BurstAction.BACKOFF, 'clean burst must backoff');
                else assert(act === BurstAction.FAIL, 'non-clean or exhausted burst must fail without backoff');
                checks++;
              }
            }
            const priorStreak = st.streak;
            const out = p.recordFailure(ctx, 1000 + depth * 1000);
            if (clean && priorStreak === 0) assert(out === FastRejectOutcome.TRANSIENT, 'first clean fast reject must be transient');
            else assert(out === FastRejectOutcome.WEDGED, 'second clean or dirty fast reject must escalate to wedged');
            if (out === FastRejectOutcome.WEDGED) wedgedPrev = true;
          }
          checks++;
          const nxt = { streak: p.streakCount(), firstAt: p.transientSince(), wedgedPrev, hung, pending, openCount };
          const k = JSON.stringify(nxt);
          if (!visited.has(k)) { visited.add(k); q.push({ st: nxt, depth: depth + 1 }); }
        }
      }
      console.log(`✓ FastRejectPolicy closed-loop BFS: ${checks} checks across ${visited.size} states (0 violations)`);
    }
    console.log('✓ Regression & property invariants: WavCodec, ByteUtils, MbbProtocol, ToneUploader, DeviceSupport, RatingService, FastRejectPolicy all verified');
  }

  // 4. Microbenchmarks
  {
    const pcm93k = new Uint8Array(93520);
    for (let i = 0; i < pcm93k.length; i++) pcm93k[i] = (i * 37) & 0xFF;

    const t0 = performance.now();
    let chk = 0;
    for (let r = 0; r < 50; r++) chk ^= MbbProtocol.crc(pcm93k);
    const crcMs = performance.now() - t0;

    const frames = MbbProtocol.frames(pcm93k);
    const t1 = performance.now();
    let pkts = 0;
    for (let r = 0; r < 50; r++) {
      const asm = new PacketAssembler(() => { pkts++; }, () => {});
      for (const f of frames) asm.feed(f);
    }
    const asmMs = performance.now() - t1;

    const sample1k = pcm93k.slice(0, 1024);
    const t2 = performance.now();
    let hexBytes = 0;
    for (let r = 0; r < 1000; r++) hexBytes += ByteUtils.fromHex(ByteUtils.toHex(sample1k)).length;
    const hexMs = performance.now() - t2;

    const srcFrames = 48000 * 5;
    const stereo = new Float32Array(srcFrames * 2);
    for (let i = 0; i < srcFrames; i++) {
      const v = Math.sin(2 * Math.PI * 440 * i / 48000) * 0.5;
      stereo[i * 2] = v; stereo[i * 2 + 1] = v * 0.8;
    }
    const srcAudio = { sampleRate: 48000, channels: 2, frameCount: srcFrames, frames: stereo };
    const opts = { startMs: 0, durationMs: 2800, gainDb: 0, fadeInMs: 40, fadeOutMs: 120, normalize: true };
    const tCold = performance.now();
    const convRes = AudioConvertService.convert(srcAudio, opts);
    const coldMs = performance.now() - tCold;
    assert(convRes.byteLength <= ToneSpec.MAX_BYTES && convRes.byteLength % 2 === 0, 'convert invariant failed');

    const tWarm = performance.now();
    for (let r = 0; r < 20; r++) AudioConvertService.convert(srcAudio, opts);
    const warmMs = (performance.now() - tWarm) / 20;

    console.log(`✓ Benchmarks: CRC16 x50 (93.5KB)=${crcMs.toFixed(2)}ms [chk=${chk}], PacketAssembler x50=${asmMs.toFixed(2)}ms [pkts=${pkts}], Hex x1000=${hexMs.toFixed(2)}ms [bytes=${hexBytes}], Convert(48k->16.7k 2.8s) cold=${coldMs.toFixed(2)}ms warmAvg=${warmMs.toFixed(2)}ms`);
  }
} catch (err) {
  console.error('✗ Invariant verification failed:', err);
  failed = true;
} finally {
  rmSync(TMP, { recursive: true, force: true });
}
process.exit(failed ? 1 : 0);
