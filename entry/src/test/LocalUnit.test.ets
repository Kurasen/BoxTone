import { describe, it, expect } from '@ohos/hypium';
import { ByteUtils } from '../main/ets/common/utils/ByteUtils';
import { MbbProtocol, PacketAssembler } from '../main/ets/services/bluetooth/MbbProtocol';
import {
  DeviceSupport,
  DeviceSupportLevel,
  DeviceVerdict,
  MbbSpec,
  ToneSpec
} from '../main/ets/common/constants/AppConstants';
import { CooldownPolicy, RatingService } from '../main/ets/services/RatingService';
import { RatingState } from '../main/ets/services/SettingsService';
import {
  decodeWavSamples,
  parseWavHeader,
  WavFormat,
  WavParseResult,
  WavSamplesResult,
  wrapPcmAsWav
} from '../main/ets/services/audio/WavCodec';
import { AudioConvertService } from '../main/ets/services/AudioConvertService';
import { ConvertOptions, ConvertResult, PcmAudio } from '../main/ets/models/ToneModel';

/** 确定性 PRNG（Mulberry32），保证属性测试可复现 */
class Rng {
  private state: number;

  constructor(seed: number) {
    this.state = seed >>> 0;
  }

  nextU32(): number {
    this.state = (this.state + 0x6D2B79F5) | 0;
    let t: number = Math.imul(this.state ^ (this.state >>> 15), 1 | this.state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return (t ^ (t >>> 14)) >>> 0;
  }

  intBetween(min: number, max: number): number {
    return min + (this.nextU32() % (max - min + 1));
  }

  bytes(len: number): Uint8Array {
    const out: Uint8Array = new Uint8Array(len);
    for (let i = 0; i < len; i++) {
      out[i] = this.nextU32() & 0xFF;
    }
    return out;
  }
}

/** 慢速逐位 CRC16-CCITT（0x1021，初值 0）作参考预言机，校验查表优化完全等价 */
function refCrcBitwise(data: Uint8Array): number {
  let crc: number = 0;
  for (let i = 0; i < data.length; i++) {
    crc = crc ^ ((data[i] & 0xFF) << 8);
    for (let bit = 0; bit < 8; bit++) {
      crc = (crc & 0x8000) !== 0 ? ((crc << 1) ^ 0x1021) : (crc << 1);
    }
    crc = crc & 0xFFFF;
  }
  return crc;
}

function bytesEqual(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

class TlvSample {
  tag: number;
  value: Uint8Array;

  constructor(tag: number, value: Uint8Array) {
    this.tag = tag;
    this.value = value;
  }
}

/**
 * 纯逻辑单测（L1）。
 *
 * 这些用例之前散落在 SelfCheckService 里、只能靠 tools/verify-logic.mjs 在 Node 上跑；
 * 现在补进 hypium，保证 hvigorw test 能覆盖协议编解码这条最容易回归的链路。
 */
export default function localUnitTest() {
  describe('ByteUtils', () => {
    it('hex_roundtrip', 0, () => {
      const source: Uint8Array = new Uint8Array([0x00, 0x5A, 0xFF, 0x10]);
      const roundtrip: Uint8Array = ByteUtils.fromHex(ByteUtils.toHex(source));
      expect(roundtrip.length).assertEqual(source.length);
      for (let i = 0; i < source.length; i++) {
        expect(roundtrip[i]).assertEqual(source[i]);
      }
    });

    it('be16_and_intBE', 0, () => {
      const bytes: Uint8Array = ByteUtils.be16(0xABCD);
      expect(bytes[0]).assertEqual(0xAB);
      expect(bytes[1]).assertEqual(0xCD);
      const wide: Uint8Array = ByteUtils.be32(0x01020304);
      expect(ByteUtils.intBE(wide)).assertEqual(0x01020304);
    });

    it('little_endian', 0, () => {
      const le16: Uint8Array = ByteUtils.u16le(0x1234);
      expect(le16[0]).assertEqual(0x34);
      expect(le16[1]).assertEqual(0x12);
      const le32: Uint8Array = ByteUtils.u32le(0x89ABCDEF);
      expect(le32[0]).assertEqual(0xEF);
      expect(le32[3]).assertEqual(0x89);
    });

    it('slice_bounds', 0, () => {
      const source: Uint8Array = ByteUtils.fromHex('000102030405');
      expect(ByteUtils.slice(source, 1, 4).length).assertEqual(3);
      expect(ByteUtils.slice(source, -5, 999).length).assertEqual(source.length);
      expect(ByteUtils.slice(source, 5, 2).length).assertEqual(0);
    });

    it('utf8_length', 0, () => {
      expect(ByteUtils.utf8('盒').length).assertEqual(3);
      expect(ByteUtils.utf8('A').length).assertEqual(1);
    });

    it('utf8_surrogate_pairs_and_lone_surrogates', 0, () => {
      // 4 字节 UTF-8 字符（🎵 = U+1F3B5 -> F0 9F 8E B5），不能编成 6 字节 CESU-8 代理
      const music: Uint8Array = ByteUtils.utf8('🎵');
      expect(music.length).assertEqual(4);
      expect(music[0]).assertEqual(0xF0);
      expect(music[1]).assertEqual(0x9F);
      expect(music[2]).assertEqual(0x8E);
      expect(music[3]).assertEqual(0xB5);

      // 孤立高低代理应降级为 U+FFFD（EF BF BD）
      const loneHigh: Uint8Array = ByteUtils.utf8('\uD800');
      expect(loneHigh.length).assertEqual(3);
      expect(loneHigh[0]).assertEqual(0xEF);
      expect(loneHigh[1]).assertEqual(0xBF);
      expect(loneHigh[2]).assertEqual(0xBD);
    });

    it('prop_hex_and_endian_roundtrips', 0, () => {
      const rng: Rng = new Rng(0xB0701E01);
      for (let i = 0; i < 100; i++) {
        const len: number = rng.intBetween(0, 256);
        const src: Uint8Array = rng.bytes(len);
        const hex: string = ByteUtils.toHex(src);
        const back: Uint8Array = ByteUtils.fromHex(hex);
        expect(bytesEqual(src, back)).assertTrue();

        const u32: number = rng.nextU32();
        expect(ByteUtils.intBE(ByteUtils.be32(u32))).assertEqual(u32);
        const le32: Uint8Array = ByteUtils.u32le(u32);
        expect(le32[0]).assertEqual(u32 & 0xFF);
        expect(le32[3]).assertEqual((u32 >>> 24) & 0xFF);
      }
    });
  });

  describe('MbbProtocol', () => {
    it('frame_header_and_crc', 0, () => {
      const payload: Uint8Array = ByteUtils.fromHex('09010101');
      const packet: Uint8Array = MbbProtocol.frame(payload);
      expect(packet[0]).assertEqual(MbbSpec.FRAME_HEAD);
      expect(packet.length).assertEqual(payload.length + 6);
      expect(MbbProtocol.crc(packet)).assertEqual(0);
    });

    it('fragment_split', 0, () => {
      const big: Uint8Array = new Uint8Array(3000);
      for (let i = 0; i < big.length; i++) {
        big[i] = i & 0xFF;
      }
      const frames: Uint8Array[] = MbbProtocol.frames(big);
      expect(frames.length > 1).assertTrue();
      expect(frames[0][3]).assertEqual(MbbProtocol.CONTROL_FIRST);
      expect(frames[frames.length - 1][3]).assertEqual(MbbProtocol.CONTROL_LAST);
    });

    it('tlv_roundtrip', 0, () => {
      const shortValue: Uint8Array = new Uint8Array([1, 2, 3]);
      const longValue: Uint8Array = new Uint8Array(300);
      const packet: Uint8Array = ByteUtils.concat([
        ByteUtils.fromHex('0901'),
        MbbProtocol.field(1, shortValue),
        MbbProtocol.field(2, longValue)
      ]);
      const fields: Map<number, Uint8Array> = MbbProtocol.tlv(packet);
      expect(fields.get(1)?.length).assertEqual(3);
      expect(fields.get(2)?.length).assertEqual(300);
    });

    it('tone_package_rejects_oversize', 0, () => {
      let rejected: boolean = false;
      try {
        MbbProtocol.tonePackage(new Uint8Array(ToneSpec.MAX_BYTES + ToneSpec.BYTES_PER_FRAME));
      } catch (error) {
        rejected = true;
      }
      expect(rejected).assertTrue();
    });

    it('prop_crc_lut_matches_bitwise_reference', 0, () => {
      for (let b = 0; b < 256; b++) {
        const one: Uint8Array = new Uint8Array([b]);
        expect(MbbProtocol.crc(one)).assertEqual(refCrcBitwise(one));
      }
      const rng: Rng = new Rng(0xC2C16001);
      for (let i = 0; i < 100; i++) {
        const buf: Uint8Array = rng.bytes(rng.intBetween(0, 600));
        expect(MbbProtocol.crc(buf)).assertEqual(refCrcBitwise(buf));
        const framed: Uint8Array = MbbProtocol.frame(buf);
        expect(MbbProtocol.crc(framed)).assertEqual(0);
      }
    });

    it('prop_framing_and_resync_arbitrary_splits', 0, () => {
      const rng: Rng = new Rng(0xFA3E0002);
      for (let round = 0; round < 60; round++) {
        const payloadLen: number = rng.intBetween(1, 3200);
        const payload: Uint8Array = rng.bytes(payloadLen);
        // 故意往载荷里插 0x5A 干扰字节，验证不会错切
        if (payloadLen > 4) {
          payload[0] = MbbSpec.FRAME_HEAD;
          payload[Math.floor(payloadLen / 2)] = MbbSpec.FRAME_HEAD;
        }
        const frames: Uint8Array[] = MbbProtocol.frames(payload);
        // 帧前加一段假 0x5A（size=9 <= 总长，但 CRC 必然失败），验证能滑过假帧头并恢复真包
        const falseHeader: Uint8Array = new Uint8Array([0x5A, 0x00, 0x04, 0xAA, 0xBB]);
        const stream: Uint8Array = ByteUtils.concat([falseHeader, ByteUtils.concat(frames)]);

        const recovered: Uint8Array[] = [];
        let errCount: number = 0;
        const asm: PacketAssembler = new PacketAssembler((pkt: Uint8Array): void => {
          recovered.push(pkt);
        }, (_msg: string): void => {
          errCount++;
        });

        let offset: number = 0;
        while (offset < stream.length) {
          const step: number = rng.intBetween(1, 140);
          asm.feed(ByteUtils.slice(stream, offset, offset + step));
          offset += step;
        }
        expect(recovered.length).assertEqual(1);
        expect(bytesEqual(recovered[0], payload)).assertTrue();
        expect(errCount >= 1).assertTrue();
      }
    });

    it('fragments_over_256_sequence_wrap', 0, () => {
      const payload: Uint8Array = new Uint8Array(260 * MbbSpec.FRAME_CHUNK_SIZE);
      for (let i = 0; i < payload.length; i++) {
        payload[i] = (i * 13) & 0xFF;
      }
      const frames: Uint8Array[] = MbbProtocol.frames(payload);
      expect(frames.length).assertEqual(260);
      const out: Uint8Array[] = [];
      const asm: PacketAssembler = new PacketAssembler((pkt: Uint8Array): void => {
        out.push(pkt);
      }, (_msg: string): void => {
      });
      for (let i = 0; i < frames.length; i++) {
        asm.feed(frames[i]);
      }
      expect(out.length).assertEqual(1);
      expect(bytesEqual(out[0], payload)).assertTrue();
    });

    it('prop_tlv_roundtrip_boundaries', 0, () => {
      const rng: Rng = new Rng(0x71F00003);
      const lengths: number[] = [0, 1, 127, 128, 129, 300];
      for (let round = 0; round < 60; round++) {
        const samples: TlvSample[] = [];
        const parts: Uint8Array[] = [new Uint8Array([0x09, 0x01])];
        const usedTags: number[] = [];
        const count: number = rng.intBetween(1, 6);
        for (let j = 0; j < count; j++) {
          const tag: number = rng.intBetween(1, 200);
          if (usedTags.indexOf(tag) >= 0) {
            continue;
          }
          usedTags.push(tag);
          const len: number = j === 0 ? lengths[round % lengths.length] : rng.intBetween(0, 260);
          const val: Uint8Array = rng.bytes(len);
          samples.push(new TlvSample(tag, val));
          parts.push(MbbProtocol.field(tag, val));
        }
        const parsed: Map<number, Uint8Array> = MbbProtocol.tlv(ByteUtils.concat(parts));
        for (let j = 0; j < samples.length; j++) {
          const got: Uint8Array | undefined = parsed.get(samples[j].tag);
          expect(got !== undefined && bytesEqual(got, samples[j].value)).assertTrue();
        }
      }
    });

    it('tone_package_utf8_boundary_no_split_char', 0, () => {
      const pcm: Uint8Array = new Uint8Array(64);
      const longZh: string = '一二三四五六七八九十十一';
      const pkg: Uint8Array = MbbProtocol.tonePackage(pcm, longZh);
      // body(48+pcm) + mcu(4) 位于包尾：即使在单测桩返回空摘要时，名称槽仍稳落在 pkg.length - 36 - pcm.length 起 32 字节
      const nameStart: number = pkg.length - 36 - pcm.length;
      const nameField: Uint8Array = pkg.slice(nameStart, nameStart + 32);
      // 10 个中文 = 30 字节；第 11 个字跨 30..32，截断后 [30] 与 [31] 必须为 0
      expect(nameField[29] !== 0).assertTrue();
      expect(nameField[30]).assertEqual(0);
      expect(nameField[31]).assertEqual(0);
    });
  });

  describe('ToneSpec', () => {
    // 界面按秒算、写入按字节拦，两个上限必须能互相推导出来
    it('limits_consistent', 0, () => {
      expect(ToneSpec.BYTES_PER_SECOND)
        .assertEqual(ToneSpec.SAMPLE_RATE * ToneSpec.BYTES_PER_FRAME);
      expect(ToneSpec.MAX_BYTES)
        .assertEqual(Math.floor(ToneSpec.BYTES_PER_SECOND * ToneSpec.MAX_SECONDS));
      expect(ToneSpec.MAX_BYTES % ToneSpec.BYTES_PER_FRAME).assertEqual(0);
      // 导入允许旧版本的长音效，但不能比可写入上限还小
      expect(ToneSpec.MAX_IMPORT_BYTES > ToneSpec.MAX_BYTES).assertTrue();
      expect(ToneSpec.MAX_IMPORT_BYTES % ToneSpec.BYTES_PER_FRAME).assertEqual(0);
    });

    it('custom_slot_in_range', 0, () => {
      // 官方音效表里 100~179 才是自建槽位；43 是出厂预置槽
      expect(MbbSpec.TONE_CUSTOM_ID >= 100).assertTrue();
      expect(MbbSpec.TONE_CUSTOM_ID <= 179).assertTrue();
    });
  });

  describe('DeviceSupport', () => {
    it('model_wins_over_name', 0, () => {
      const verdict: DeviceVerdict = DeviceSupport.judge('BTFT0027', ['HUAWEI FreeBuds 7']);
      expect(verdict.level).assertEqual(DeviceSupportLevel.VERIFIED);
    });

    it('name_fallback', 0, () => {
      const verdict: DeviceVerdict = DeviceSupport.judge('', ['华为 FreeClip 2 耳夹耳机']);
      expect(verdict.level).assertEqual(DeviceSupportLevel.VERIFIED);
    });

    it('model_suffix_variant', 0, () => {
      const verdict: DeviceVerdict = DeviceSupport.judge('btft0023-000167', []);
      expect(verdict.level).assertEqual(DeviceSupportLevel.VERIFIED);
    });

    it('freebuds6_verified', 0, () => {
      const verdict: DeviceVerdict = DeviceSupport.judge('BTFT0020', []);
      expect(verdict.level).assertEqual(DeviceSupportLevel.VERIFIED);
    });

    it('unknown_device', 0, () => {
      const verdict: DeviceVerdict = DeviceSupport.judge('BTFT9999', ['Unknown Buds']);
      expect(verdict.level).assertEqual(DeviceSupportLevel.UNKNOWN);
    });
  });

  describe('RatingService', () => {
    const DAY_MS: number = 24 * 60 * 60 * 1000;
    const HOUR_MS: number = 60 * 60 * 1000;
    const NOW: number = 1_700_000_000_000;

    it('cooldown_zero_and_boundary', 0, () => {
      const base: RatingState = {
        writeCount: 1,
        firstUseAt: NOW,
        lastFailAt: 0,
        nextAskAt: 0,
        askCount: 0
      };
      expect(RatingService.skipReason(base, NOW)).assertNull();

      const waiting: RatingState = {
        writeCount: 1,
        firstUseAt: NOW,
        lastFailAt: 0,
        nextAskAt: NOW + 1,
        askCount: 1
      };
      const waitReason: string | null = RatingService.skipReason(waiting, NOW);
      expect(waitReason !== null && waitReason.indexOf('下次可问') >= 0).assertTrue();

      const due: RatingState = {
        writeCount: 1,
        firstUseAt: NOW,
        lastFailAt: 0,
        nextAskAt: NOW,
        askCount: 1
      };
      expect(RatingService.skipReason(due, NOW)).assertNull();
    });

    it('write_count_boundary_no_day_gate', 0, () => {
      const zeroWrite: RatingState = {
        writeCount: 0,
        firstUseAt: NOW - 10 * DAY_MS,
        lastFailAt: 0,
        nextAskAt: 0,
        askCount: 0
      };
      const zeroReason: string | null = RatingService.skipReason(zeroWrite, NOW);
      expect(zeroReason !== null && zeroReason.indexOf('成功写入') >= 0).assertTrue();

      // 低频工具：首次成功写入即可触发，不设 72 小时等待门槛
      const firstWriteSameSecond: RatingState = {
        writeCount: 1,
        firstUseAt: NOW,
        lastFailAt: 0,
        nextAskAt: 0,
        askCount: 0
      };
      expect(RatingService.skipReason(firstWriteSameSecond, NOW)).assertNull();
    });

    it('condition_priority_order', 0, () => {
      // 三个核心条件同时不满足时，必须按 冷却 → 次数 → 失败 顺序命中第一条
      const allFail: RatingState = {
        writeCount: 0,
        firstUseAt: 0,
        lastFailAt: NOW - 1000,
        nextAskAt: NOW + 1000,
        askCount: 0
      };
      const r1: string | null = RatingService.skipReason(allFail, NOW);
      expect(r1 !== null && r1.indexOf('下次可问') >= 0).assertTrue();

      const fail23: RatingState = {
        writeCount: 0,
        firstUseAt: 0,
        lastFailAt: NOW - 1000,
        nextAskAt: 0,
        askCount: 0
      };
      const r2: string | null = RatingService.skipReason(fail23, NOW);
      expect(r2 !== null && r2.indexOf('成功写入') >= 0).assertTrue();

      const fail3: RatingState = {
        writeCount: 1,
        firstUseAt: 0,
        lastFailAt: NOW - 1000,
        nextAskAt: 0,
        askCount: 0
      };
      const r3: string | null = RatingService.skipReason(fail3, NOW);
      expect(r3 !== null && r3.indexOf('串口卡死') >= 0).assertTrue();
    });

    it('engage_1h_boundary', 0, () => {
      const neverUsed: RatingState = {
        writeCount: 1,
        firstUseAt: 0,
        lastFailAt: 0,
        nextAskAt: 0,
        askCount: 0
      };
      const neverReason: string | null = RatingService.engageSkipReason(neverUsed, NOW);
      expect(neverReason !== null && neverReason.indexOf('辅助入口') >= 0).assertTrue();

      const oneMsShort: RatingState = {
        writeCount: 1,
        firstUseAt: NOW - (HOUR_MS - 1),
        lastFailAt: 0,
        nextAskAt: 0,
        askCount: 0
      };
      const shortReason: string | null = RatingService.engageSkipReason(oneMsShort, NOW);
      expect(shortReason !== null && shortReason.indexOf('辅助入口') >= 0).assertTrue();

      const exact1h: RatingState = {
        writeCount: 1,
        firstUseAt: NOW - HOUR_MS,
        lastFailAt: 0,
        nextAskAt: 0,
        askCount: 0
      };
      expect(RatingService.engageSkipReason(exact1h, NOW)).assertNull();
    });

    it('failure_quiet_24h_boundary', 0, () => {
      const within24h: RatingState = {
        writeCount: 1,
        firstUseAt: NOW - 3 * DAY_MS,
        lastFailAt: NOW - (24 * HOUR_MS - 1),
        nextAskAt: 0,
        askCount: 0
      };
      const reason: string | null = RatingService.skipReason(within24h, NOW);
      expect(reason !== null && reason.indexOf('串口卡死') >= 0).assertTrue();

      const exact24h: RatingState = {
        writeCount: 1,
        firstUseAt: NOW - 3 * DAY_MS,
        lastFailAt: NOW - 24 * HOUR_MS,
        nextAskAt: 0,
        askCount: 0
      };
      expect(RatingService.skipReason(exact24h, NOW)).assertNull();
    });

    it('shown_cooldown_stepped_and_error_codes', 0, () => {
      expect(RatingService.shownCooldownMs(0)).assertEqual(3 * DAY_MS);
      expect(RatingService.shownCooldownMs(1)).assertEqual(30 * DAY_MS);
      expect(RatingService.shownCooldownMs(2)).assertEqual(30 * DAY_MS);

      const pYear: CooldownPolicy = RatingService.cooldownPolicy(1021500009);
      expect(pYear.ms).assertEqual(365 * DAY_MS);
      expect(pYear.tag).assertEqual('一年内已评');

      const pRated: CooldownPolicy = RatingService.cooldownPolicy(1021500007);
      expect(pRated.ms).assertEqual(30 * DAY_MS);
      expect(pRated.tag).assertEqual('本版本已评或次数上限');

      const pQuota: CooldownPolicy = RatingService.cooldownPolicy(1021500008);
      expect(pQuota.ms).assertEqual(30 * DAY_MS);
      expect(pQuota.tag).assertEqual('本版本已评或次数上限');

      const pAccount: CooldownPolicy = RatingService.cooldownPolicy(1021500006);
      expect(pAccount.ms).assertEqual(7 * DAY_MS);
      expect(pAccount.tag).assertEqual('未登录华为账号');

      const t1: CooldownPolicy = RatingService.cooldownPolicy(1021500001);
      expect(t1.ms).assertEqual(1 * DAY_MS);
      expect(t1.tag).assertEqual('临时故障');

      const t2: CooldownPolicy = RatingService.cooldownPolicy(1021500002);
      expect(t2.ms).assertEqual(1 * DAY_MS);
      expect(t2.tag).assertEqual('临时故障');

      const t3: CooldownPolicy = RatingService.cooldownPolicy(1021500003);
      expect(t3.ms).assertEqual(1 * DAY_MS);
      expect(t3.tag).assertEqual('临时故障');

      const pOther: CooldownPolicy = RatingService.cooldownPolicy(0);
      expect(pOther.ms).assertEqual(14 * DAY_MS);
      expect(pOther.tag).assertEqual('其他错误');
    });

    it('prop_rating_priority_and_monotonicity', 0, () => {
      const rng: Rng = new Rng(0x2A719004);
      for (let i = 0; i < 150; i++) {
        const now: number = 1_700_000_000_000 + rng.intBetween(0, 10 * DAY_MS);
        const state: RatingState = {
          writeCount: rng.intBetween(0, 4),
          firstUseAt: rng.intBetween(0, 2) === 0 ? 0 : now - rng.intBetween(0, 3 * HOUR_MS),
          lastFailAt: rng.intBetween(0, 2) === 0 ? 0 : now - rng.intBetween(0, 3 * DAY_MS),
          nextAskAt: rng.intBetween(0, 2) === 0 ? 0 : now + rng.intBetween(-DAY_MS, DAY_MS),
          askCount: rng.intBetween(0, 3)
        };
        const reason: string | null = RatingService.skipReason(state, now);
        const expectCool: boolean = state.nextAskAt > 0 && now < state.nextAskAt;
        const expectCount: boolean = state.writeCount < 1;
        const expectFail: boolean = state.lastFailAt > 0 && now - state.lastFailAt < DAY_MS;

        if (expectCool) {
          expect(reason !== null && reason.indexOf('下次可问') >= 0).assertTrue();
        } else if (expectCount) {
          expect(reason !== null && reason.indexOf('成功写入') >= 0).assertTrue();
        } else if (expectFail) {
          expect(reason !== null && reason.indexOf('串口卡死') >= 0).assertTrue();
        } else {
          expect(reason).assertNull();
          // 单调性：只要已满足且状态不变，未来任意时刻也必须继续满足
          expect(RatingService.skipReason(state, now + rng.intBetween(1, 30 * DAY_MS))).assertNull();
          const engage: string | null = RatingService.engageSkipReason(state, now);
          if (state.firstUseAt <= 0 || now - state.firstUseAt < HOUR_MS) {
            expect(engage !== null && engage.indexOf('辅助入口') >= 0).assertTrue();
          } else {
            expect(engage).assertNull();
            expect(RatingService.engageSkipReason(state, now + rng.intBetween(1, 30 * DAY_MS))).assertNull();
          }
        }
      }
    });
  });

  describe('WavCodecAndAudioConvert', () => {
    it('wav_rejects_zero_bits_and_malformed_headers_without_throw', 0, () => {
      const zeroBits: ArrayBuffer = wrapPcmAsWav(new ArrayBuffer(16), 16000, 1);
      new DataView(zeroBits).setUint16(34, 0, true);
      const hdr: WavParseResult = parseWavHeader(zeroBits);
      expect(hdr.ok).assertFalse();
      const zeroFmt: WavFormat = {
        audioFormat: 1,
        channels: 1,
        sampleRate: 16000,
        bitsPerSample: 0,
        dataOffset: 44,
        dataSize: 16,
        totalFrames: 0
      };
      const samples: WavSamplesResult = decodeWavSamples(new ArrayBuffer(16), zeroFmt);
      expect(samples.ok).assertFalse();
      expect(samples.samples.length).assertEqual(0);

      // data 在 fmt 之前仍可按 RIFF 正常解析
      const dataFirst: ArrayBuffer = new ArrayBuffer(56);
      const dv: DataView = new DataView(dataFirst);
      const put4 = (off: number, s: string): void => {
        for (let k = 0; k < 4; k++) {
          dv.setUint8(off + k, s.charCodeAt(k));
        }
      };
      put4(0, 'RIFF');
      dv.setUint32(4, 48, true);
      put4(8, 'WAVE');
      put4(12, 'data');
      dv.setUint32(16, 4, true);
      put4(24, 'fmt ');
      dv.setUint32(28, 16, true);
      dv.setUint16(32, 1, true);
      dv.setUint16(34, 1, true);
      dv.setUint32(36, 16000, true);
      dv.setUint16(46, 16, true);
      const parsedOrder: WavParseResult = parseWavHeader(dataFirst);
      expect(parsedOrder.ok).assertTrue();
      expect(parsedOrder.format.totalFrames).assertEqual(2);

      // IEEE Float32 里的 NaN / Infinity 不得污染输出采样
      const badFloat: ArrayBuffer = new ArrayBuffer(12);
      const fv: DataView = new DataView(badFloat);
      fv.setFloat32(0, Number.NaN, true);
      fv.setFloat32(4, Number.POSITIVE_INFINITY, true);
      fv.setFloat32(8, 0.5, true);
      const floatFmt: WavFormat = {
        audioFormat: 3,
        channels: 1,
        sampleRate: 16000,
        bitsPerSample: 32,
        dataOffset: 0,
        dataSize: 12,
        totalFrames: 3
      };
      const floatDecoded: WavSamplesResult = decodeWavSamples(badFloat, floatFmt);
      expect(floatDecoded.ok).assertTrue();
      expect(floatDecoded.samples[0]).assertEqual(0);
      expect(floatDecoded.samples[1]).assertEqual(0);
      expect(floatDecoded.samples[2]).assertEqual(0.5);
    });

    it('prop_wav_wrap_parse_decode_roundtrip', 0, () => {
      const rng: Rng = new Rng(0xA0D10005);
      const rates: number[] = [8000, 16000, 16700, 44100, 48000];
      for (let i = 0; i < 40; i++) {
        const rate: number = rates[i % rates.length];
        const ch: number = (i % 2) + 1;
        const frames: number = rng.intBetween(10, 400);
        const pcm: ArrayBuffer = new ArrayBuffer(frames * ch * 2);
        const pv: DataView = new DataView(pcm);
        for (let k = 0; k < frames * ch; k++) {
          pv.setInt16(k * 2, rng.intBetween(-32768, 32767), true);
        }
        const wav: ArrayBuffer = wrapPcmAsWav(pcm, rate, ch);
        const parsed: WavParseResult = parseWavHeader(wav);
        expect(parsed.ok).assertTrue();
        expect(parsed.format.sampleRate).assertEqual(rate);
        expect(parsed.format.channels).assertEqual(ch);
        expect(parsed.format.totalFrames).assertEqual(frames);
        const rawData: ArrayBuffer = wav.slice(parsed.format.dataOffset,
          parsed.format.dataOffset + parsed.format.dataSize);
        const dec: WavSamplesResult = decodeWavSamples(rawData, parsed.format);
        expect(dec.ok).assertTrue();
        expect(dec.samples.length).assertEqual(frames * ch);
      }
    });

    it('prop_audio_convert_output_invariants', 0, () => {
      const rng: Rng = new Rng(0x16700006);
      const rates: number[] = [8000, 16000, 16700, 44100, 48000, 44101];
      for (let i = 0; i < 12; i++) {
        const rate: number = rates[i % rates.length];
        const ch: number = (i % 2) + 1;
        const srcFrames: number = Math.floor(rate * rng.intBetween(3, 12) / 10);
        const samples: Float32Array = new Float32Array(srcFrames * ch);
        for (let k = 0; k < samples.length; k++) {
          samples[k] = ((rng.nextU32() % 2000) - 1000) / 1000;
        }
        const pcm: PcmAudio = {
          sampleRate: rate,
          channels: ch,
          frameCount: srcFrames,
          frames: samples
        };
        const opts: ConvertOptions = {
          startMs: rng.intBetween(0, 100),
          durationMs: rng.intBetween(200, 900),
          gainDb: rng.intBetween(-12, 12),
          fadeInMs: rng.intBetween(0, 80),
          fadeOutMs: rng.intBetween(0, 100),
          normalize: (i % 2) === 0
        };
        const res: ConvertResult = AudioConvertService.convert(pcm, opts);
        expect(res.byteLength % ToneSpec.BYTES_PER_FRAME).assertEqual(0);
        expect(res.byteLength <= ToneSpec.MAX_BYTES).assertTrue();
        expect(res.byteLength).assertEqual(res.sampleCount * 2);
        expect(Number.isFinite(res.peak) && res.peak >= 0 && res.peak <= 1).assertTrue();
        const decoded: Float32Array = AudioConvertService.decodeInt16(res.buffer);
        expect(decoded.length).assertEqual(res.sampleCount);
        for (let k = 0; k < decoded.length; k += 17) {
          expect(Number.isFinite(decoded[k])).assertTrue();
        }
      }
      // 硬上限截断校验（16700Hz 免重采样路径，秒级完成）
      const overFrames: number = ToneSpec.SAMPLE_RATE * 4;
      const overPcm: PcmAudio = {
        sampleRate: ToneSpec.SAMPLE_RATE,
        channels: 1,
        frameCount: overFrames,
        frames: new Float32Array(overFrames)
      };
      const overOpts: ConvertOptions = {
        startMs: 0,
        durationMs: 4000,
        gainDb: 0,
        fadeInMs: 0,
        fadeOutMs: 0,
        normalize: false
      };
      const trimmedRes: ConvertResult = AudioConvertService.convert(overPcm, overOpts);
      expect(trimmedRes.trimmed).assertTrue();
      expect(trimmedRes.byteLength).assertEqual(ToneSpec.MAX_BYTES);
    });
  });
}
