import { describe, it, expect } from '@ohos/hypium';
import { ByteUtils } from '../main/ets/common/utils/ByteUtils';
import { MbbProtocol } from '../main/ets/services/bluetooth/MbbProtocol';
import {
  DeviceSupport,
  DeviceSupportLevel,
  DeviceVerdict,
  MbbSpec,
  ToneSpec
} from '../main/ets/common/constants/AppConstants';
import { CooldownPolicy, RatingService } from '../main/ets/services/RatingService';
import { RatingState } from '../main/ets/services/SettingsService';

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
        writeCount: 2,
        firstUseAt: NOW - 3 * DAY_MS,
        lastFailAt: 0,
        nextAskAt: 0
      };
      expect(RatingService.skipReason(base, NOW)).assertNull();

      const waiting: RatingState = {
        writeCount: 2,
        firstUseAt: NOW - 3 * DAY_MS,
        lastFailAt: 0,
        nextAskAt: NOW + 1
      };
      const waitReason: string | null = RatingService.skipReason(waiting, NOW);
      expect(waitReason !== null && waitReason.indexOf('下次可问') >= 0).assertTrue();

      const due: RatingState = {
        writeCount: 2,
        firstUseAt: NOW - 3 * DAY_MS,
        lastFailAt: 0,
        nextAskAt: NOW
      };
      expect(RatingService.skipReason(due, NOW)).assertNull();
    });

    it('write_count_boundary', 0, () => {
      const zeroWrite: RatingState = {
        writeCount: 0,
        firstUseAt: NOW - 3 * DAY_MS,
        lastFailAt: 0,
        nextAskAt: 0
      };
      const zeroReason: string | null = RatingService.skipReason(zeroWrite, NOW);
      expect(zeroReason !== null && zeroReason.indexOf('成功写入') >= 0).assertTrue();

      const oneWrite: RatingState = {
        writeCount: 1,
        firstUseAt: NOW - 3 * DAY_MS,
        lastFailAt: 0,
        nextAskAt: 0
      };
      const reason: string | null = RatingService.skipReason(oneWrite, NOW);
      expect(reason !== null && reason.indexOf('成功写入') >= 0).assertTrue();
    });

    it('condition_priority_order', 0, () => {
      // 四个条件同时不满足时，必须按 冷却 → 次数 → 时长 → 失败 顺序命中第一条
      const allFail: RatingState = {
        writeCount: 0,
        firstUseAt: 0,
        lastFailAt: NOW - 1000,
        nextAskAt: NOW + 1000
      };
      const r1: string | null = RatingService.skipReason(allFail, NOW);
      expect(r1 !== null && r1.indexOf('下次可问') >= 0).assertTrue();

      const fail234: RatingState = {
        writeCount: 1,
        firstUseAt: 0,
        lastFailAt: NOW - 1000,
        nextAskAt: 0
      };
      const r2: string | null = RatingService.skipReason(fail234, NOW);
      expect(r2 !== null && r2.indexOf('成功写入') >= 0).assertTrue();

      const fail34: RatingState = {
        writeCount: 2,
        firstUseAt: 0,
        lastFailAt: NOW - 1000,
        nextAskAt: 0
      };
      const r3: string | null = RatingService.skipReason(fail34, NOW);
      expect(r3 !== null && r3.indexOf('需满') >= 0).assertTrue();
    });

    it('first_use_72h_boundary', 0, () => {
      const neverUsed: RatingState = {
        writeCount: 2,
        firstUseAt: 0,
        lastFailAt: 0,
        nextAskAt: 0
      };
      const neverReason: string | null = RatingService.skipReason(neverUsed, NOW);
      expect(neverReason !== null && neverReason.indexOf('需满') >= 0).assertTrue();

      const oneMsShort: RatingState = {
        writeCount: 2,
        firstUseAt: NOW - (3 * DAY_MS - 1),
        lastFailAt: 0,
        nextAskAt: 0
      };
      const shortReason: string | null = RatingService.skipReason(oneMsShort, NOW);
      expect(shortReason !== null && shortReason.indexOf('需满') >= 0).assertTrue();

      const exact72h: RatingState = {
        writeCount: 2,
        firstUseAt: NOW - 3 * DAY_MS,
        lastFailAt: 0,
        nextAskAt: 0
      };
      expect(RatingService.skipReason(exact72h, NOW)).assertNull();
    });

    it('failure_quiet_24h_boundary', 0, () => {
      const within24h: RatingState = {
        writeCount: 2,
        firstUseAt: NOW - 3 * DAY_MS,
        lastFailAt: NOW - (24 * HOUR_MS - 1),
        nextAskAt: 0
      };
      const reason: string | null = RatingService.skipReason(within24h, NOW);
      expect(reason !== null && reason.indexOf('串口卡死') >= 0).assertTrue();

      const exact24h: RatingState = {
        writeCount: 2,
        firstUseAt: NOW - 3 * DAY_MS,
        lastFailAt: NOW - 24 * HOUR_MS,
        nextAskAt: 0
      };
      expect(RatingService.skipReason(exact24h, NOW)).assertNull();
    });

    it('cooldown_policy_for_error_codes', 0, () => {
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
      expect(pAccount.ms).assertEqual(30 * DAY_MS);
      expect(pAccount.tag).assertEqual('未登录华为账号');

      const t1: CooldownPolicy = RatingService.cooldownPolicy(1021500001);
      expect(t1.ms).assertEqual(3 * DAY_MS);
      expect(t1.tag).assertEqual('临时故障');

      const t2: CooldownPolicy = RatingService.cooldownPolicy(1021500002);
      expect(t2.ms).assertEqual(3 * DAY_MS);
      expect(t2.tag).assertEqual('临时故障');

      const t3: CooldownPolicy = RatingService.cooldownPolicy(1021500003);
      expect(t3.ms).assertEqual(3 * DAY_MS);
      expect(t3.tag).assertEqual('临时故障');

      const pOther: CooldownPolicy = RatingService.cooldownPolicy(0);
      expect(pOther.ms).assertEqual(30 * DAY_MS);
      expect(pOther.tag).assertEqual('其他错误');
    });
  });
}
