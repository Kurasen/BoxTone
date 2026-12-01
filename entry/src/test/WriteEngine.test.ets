import { describe, it, expect } from '@ohos/hypium';
import { ByteUtils } from '../main/ets/common/utils/ByteUtils';
import { MbbProtocol } from '../main/ets/services/bluetooth/MbbProtocol';
import { AckTimeoutError, CancelledError, ToneError, ToneErrorReason } from '../main/ets/services/bluetooth/ToneTypes';
import { PacketInbox } from '../main/ets/services/write/PacketInbox';
import {
  ConnectTicket,
  GATE_BUSY_TAG,
  GATE_HUNG_TAG,
  SppConnectGate
} from '../main/ets/services/write/SppConnectGate';
import { SppErrors } from '../main/ets/services/write/SppErrors';
import { PackageBuilder, ToneUploader } from '../main/ets/services/write/ToneUploader';
import { UploadPort, UploadReport, UploadTiming } from '../main/ets/services/write/WriteTypes';

/** 不依赖加密框架的音效包：单测只关心长度与分窗 */
const FAKE_BUILDER: PackageBuilder = (pcm: Uint8Array, name: string, mcu: Uint8Array): Uint8Array => {
  return ByteUtils.concat([pcm, mcu]);
};

function reply(service: number, command: number, fields: Uint8Array[]): Uint8Array {
  const parts: Uint8Array[] = [new Uint8Array([service, command])];
  for (let i = 0; i < fields.length; i++) {
    parts.push(fields[i]);
  }
  return ByteUtils.concat(parts);
}

/** 假耳机的结局 */
class Ending {
  /** 正常：擦写走满并补 09 06 */
  static readonly CONFIRMED: string = 'confirmed';
  /** FreeClip 2 常见：走满但不补 09 06 */
  static readonly SILENT: string = 'silent';
  /** 长音效：擦写第二阶段卡在半路 */
  static readonly STALL: string = 'stall';
  /** 数据传到一半串口被收回 */
  static readonly DROP: string = 'drop';
  /** 声明阶段就拒收格式 */
  static readonly REJECT: string = 'reject';
}

/**
 * 假耳机：按协议 2 的时序回包，用虚拟时钟（每次等不到包就把时钟拨快一个切片）。
 */
class FakeEarbud implements UploadPort {
  clock: number = 0;
  ending: string;
  chunk: number = 960;
  packageBytes: number = 0;
  receivedBytes: number = 0;
  windowOffset: number = 0;
  windows: number = 0;
  dead: boolean = false;
  preselectCalls: number = 0;
  private queue: Uint8Array[] = [];

  constructor(ending: string) {
    this.ending = ending;
  }

  send(payload: Uint8Array): Promise<void> {
    const service: number = payload[0];
    const command: number = payload[1];
    if (service === 0x09 && command === 0x01) {
      this.packageBytes = ByteUtils.intBE(payload.slice(17, 21));
      const result: number = this.ending === Ending.REJECT ? 109999 : 100000;
      this.queue.push(reply(0x09, 0x01, [MbbProtocol.field(127, ByteUtils.be32(result))]));
    } else if (service === 0x09 && command === 0x02) {
      this.queue.push(reply(0x09, 0x02, [MbbProtocol.field(3, ByteUtils.be16(this.chunk + 9))]));
    } else if (service === 0x09 && command === 0x09) {
      this.pushWindow();
    }
    return Promise.resolve();
  }

  sendWindow(payloads: Uint8Array[]): Promise<void> {
    for (let i = 0; i < payloads.length; i++) {
      // 0904 ff | offset(4) | index(1) | chunk
      this.receivedBytes += payloads[i].length - 8;
    }
    this.windows++;
    this.windowOffset += this.chunk * 8;
    if (this.ending === Ending.DROP && this.windows === 1) {
      this.dead = true;
      return Promise.resolve();
    }
    if (this.windowOffset < this.packageBytes) {
      this.pushWindow();
      return Promise.resolve();
    }
    const total: number = this.packageBytes * 2;
    this.queue.push(this.progress(total, this.packageBytes));
    if (this.ending === Ending.STALL) {
      this.queue.push(this.progress(total, Math.floor(total * 0.53)));
    } else {
      this.queue.push(this.progress(total, total));
      if (this.ending === Ending.CONFIRMED) {
        this.queue.push(new Uint8Array([0x09, 0x06]));
      }
    }
    return Promise.resolve();
  }

  chunkHint(chunkSize: number): void {
  }

  next(timeoutMs: number): Promise<Uint8Array> {
    if (this.dead) {
      return Promise.reject(SppErrors.linkLost());
    }
    const packet: Uint8Array | undefined = this.queue.shift();
    if (packet !== undefined) {
      return Promise.resolve(packet);
    }
    this.clock += timeoutMs;
    return Promise.reject(new AckTimeoutError());
  }

  preselect(): Promise<boolean> {
    this.preselectCalls++;
    return Promise.resolve(true);
  }

  idle(suppressAudio: boolean): Promise<void> {
    return Promise.resolve();
  }

  now(): number {
    return this.clock;
  }

  private pushWindow(): void {
    this.queue.push(reply(0x09, 0x03, [
      MbbProtocol.field(1, ByteUtils.be32(this.windowOffset)),
      MbbProtocol.field(3, new Uint8Array([0]))
    ]));
  }

  private progress(total: number, done: number): Uint8Array {
    return reply(0x09, 0x05, [MbbProtocol.field(1, ByteUtils.be32(total)), MbbProtocol.field(2, ByteUtils.be32(done))]);
  }
}

function fastTiming(): UploadTiming {
  const timing: UploadTiming = new UploadTiming();
  timing.totalMs = 100000;
  timing.idleMs = 100;
  timing.transferSliceMs = 10;
  timing.flushMs = 200;
  timing.flushSliceMs = 10;
  timing.confirmMs = 50;
  return timing;
}

/** 约 2.5 秒的音效（83500 字节），覆盖多窗 */
function samplePcm(): Uint8Array {
  return new Uint8Array(83500);
}

class RunResult {
  report: UploadReport | null = null;
  error: ToneError | null = null;
  ratios: number[] = [];
}

async function runUpload(earbud: FakeEarbud, uploader: ToneUploader, result: RunResult): Promise<void> {
  try {
    result.report = await uploader.run(samplePcm(), 2);
  } catch (error) {
    result.error = error as ToneError;
  }
}

function makeUploader(earbud: FakeEarbud, result: RunResult): ToneUploader {
  return new ToneUploader(earbud, fastTiming(), (line: string): void => {
  }, (ratio: number, stage: string): void => {
    result.ratios.push(ratio);
  }, FAKE_BUILDER);
}

function monotonic(values: number[]): boolean {
  for (let i = 1; i < values.length; i++) {
    if (values[i] < values[i - 1]) {
      return false;
    }
  }
  return true;
}

export default function writeEngineTest() {
  describe('ToneUploader', () => {
    it('confirmed_flush', 0, async (done: Function) => {
      const earbud: FakeEarbud = new FakeEarbud(Ending.CONFIRMED);
      const result: RunResult = new RunResult();
      await runUpload(earbud, makeUploader(earbud, result), result);
      expect(result.error === null).assertTrue();
      const report: UploadReport | null = result.report;
      expect(report !== null).assertTrue();
      if (report !== null) {
        expect(report.flushConfirmed).assertTrue();
        expect(report.preselected).assertTrue();
        expect(report.receivedAll).assertTrue();
        // 包长 = PCM + 4 字节 MCU；每帧 960 字节
        expect(report.framesSent).assertEqual(Math.ceil((83500 + 4) / 960));
      }
      expect(earbud.receivedBytes).assertEqual(83500 + 4);
      expect(earbud.preselectCalls).assertEqual(1);
      expect(monotonic(result.ratios)).assertTrue();
      done();
    });

    it('silent_flush_is_unconfirmed_success', 0, async (done: Function) => {
      const earbud: FakeEarbud = new FakeEarbud(Ending.SILENT);
      const result: RunResult = new RunResult();
      await runUpload(earbud, makeUploader(earbud, result), result);
      expect(result.error === null).assertTrue();
      const report: UploadReport | null = result.report;
      expect(report !== null && !report.flushConfirmed).assertTrue();
      done();
    });

    it('stalled_flush_fails_without_retry', 0, async (done: Function) => {
      const earbud: FakeEarbud = new FakeEarbud(Ending.STALL);
      const result: RunResult = new RunResult();
      const uploader: ToneUploader = makeUploader(earbud, result);
      await runUpload(earbud, uploader, result);
      const error: ToneError | null = result.error;
      expect(error !== null).assertTrue();
      if (error !== null) {
        expect(error.reason).assertEqual(ToneErrorReason.FLUSH_TIMEOUT);
      }
      // 数据已全部送达：引擎据此不再整包重传，而是回滚
      expect(uploader.state.receivedAll).assertTrue();
      done();
    });

    it('link_drop_before_received_all_is_retryable', 0, async (done: Function) => {
      const earbud: FakeEarbud = new FakeEarbud(Ending.DROP);
      const result: RunResult = new RunResult();
      const uploader: ToneUploader = makeUploader(earbud, result);
      await runUpload(earbud, uploader, result);
      const error: ToneError | null = result.error;
      expect(error !== null).assertTrue();
      if (error !== null) {
        expect(error.reason).assertEqual(ToneErrorReason.LINK);
      }
      expect(uploader.state.receivedAll).assertFalse();
      expect(uploader.state.preselected).assertTrue();
      done();
    });

    it('format_rejected_before_any_pcm', 0, async (done: Function) => {
      const earbud: FakeEarbud = new FakeEarbud(Ending.REJECT);
      const result: RunResult = new RunResult();
      const uploader: ToneUploader = makeUploader(earbud, result);
      await runUpload(earbud, uploader, result);
      const error: ToneError | null = result.error;
      expect(error !== null).assertTrue();
      if (error !== null) {
        expect(error.reason).assertEqual(ToneErrorReason.FORMAT);
      }
      expect(uploader.state.preselected).assertFalse();
      expect(earbud.receivedBytes).assertEqual(0);
      done();
    });
  });

  describe('PacketInbox', () => {
    const isStatus: (packet: Uint8Array) => boolean = (packet: Uint8Array): boolean => packet.length >= 2 && packet[0] === 0x2b;

    it('queued_packet_resolves_immediately', 0, async (done: Function) => {
      const inbox: PacketInbox = new PacketInbox();
      inbox.push(new Uint8Array([0x09, 0x03]));
      inbox.push(new Uint8Array([0x2b, 0xb4]));
      const packet: Uint8Array = await inbox.wait(isStatus, 1000);
      expect(packet[1]).assertEqual(0xb4);
      done();
    });

    it('waiter_woken_by_push', 0, async (done: Function) => {
      const inbox: PacketInbox = new PacketInbox();
      const pending: Promise<Uint8Array> = inbox.wait(isStatus, 1000);
      inbox.push(new Uint8Array([0x2b, 0xb4]));
      const packet: Uint8Array = await pending;
      expect(packet[0]).assertEqual(0x2b);
      done();
    });

    it('fail_wakes_waiters', 0, async (done: Function) => {
      const inbox: PacketInbox = new PacketInbox();
      const pending: Promise<Uint8Array> = inbox.wait(isStatus, 60000);
      inbox.fail(new CancelledError());
      let cancelled: boolean = false;
      try {
        await pending;
      } catch (error) {
        cancelled = error instanceof CancelledError;
      }
      expect(cancelled).assertTrue();
      done();
    });

    it('timeout_rejects_with_ack_timeout', 0, async (done: Function) => {
      const inbox: PacketInbox = new PacketInbox();
      let timedOut: boolean = false;
      try {
        await inbox.wait(isStatus, 5);
      } catch (error) {
        timedOut = error instanceof AckTimeoutError;
      }
      expect(timedOut).assertTrue();
      done();
    });
  });

  describe('SppConnectGate', () => {
    it('blocks_concurrent_acquire_and_ignores_stale_late_callback', 0, () => {
      const gate: SppConnectGate = new SppConnectGate();
      const first: ConnectTicket = gate.acquire();
      expect(gate.isInFlight()).assertTrue();

      let busyTag: boolean = false;
      try {
        gate.acquire();
      } catch (error) {
        busyTag = (error as ToneError).diagnostic.indexOf(GATE_BUSY_TAG) === 0;
      }
      expect(busyTag).assertTrue();

      gate.onTimeout(first.seq, true);
      expect(gate.isInFlight()).assertFalse();
      expect(gate.isHung()).assertTrue();
      expect(gate.hungSecure()).assertTrue();
      expect(gate.pendingCount()).assertEqual(1);

      // 等满等待窗前再次申请直接被 GATE_HUNG 拦截
      let hungTag: boolean = false;
      try {
        gate.acquire();
      } catch (error) {
        hungTag = (error as ToneError).diagnostic.indexOf(GATE_HUNG_TAG) === 0;
      }
      expect(hungTag).assertTrue();

      // 等满窗口放行探测，再起第二条请求且正在飞：此时 first(仍是 hungSeq) 迟到回来只清 hungOpen，绝不能误清 second 的 inFlight
      gate.armProbe();
      const second: ConnectTicket = gate.acquire();
      expect(second.probing).assertTrue();
      expect(gate.isInFlight()).assertTrue();

      const wasLatest: boolean = gate.onLate(first.seq, false);
      expect(wasLatest).assertTrue();
      expect(gate.isInFlight()).assertTrue();
      expect(gate.isHung()).assertFalse();
      expect(gate.pendingCount()).assertEqual(0);

      gate.onSettled(second.seq, true, false);
      expect(gate.isInFlight()).assertFalse();
    });

    it('allows_full_probe_round_so_second_shot_recovers_like_section_17', 0, () => {
      const gate: SppConnectGate = new SppConnectGate();
      const first: ConnectTicket = gate.acquire();
      gate.onTimeout(first.seq, false);
      expect(gate.hungSecure()).assertFalse();

      // 模拟 waitHungConnect 等满窗口仍无回调 → 抛 STALLED 前 armProbe
      gate.armProbe();
      expect(gate.isProbeArmed()).assertTrue();

      // 下一轮重试（17 节 23:44:00）：pending=1 仍在，第一枪被耳机正常拒（-1，非秒拒）
      const shot1: ConnectTicket = gate.acquire();
      expect(shot1.probing).assertTrue();
      gate.onSettled(shot1.seq, false, false);
      expect(gate.isHung()).assertTrue();
      // 关键：probeArmed 必须保持为 true，不能被第一枪消费掉
      expect(gate.isProbeArmed()).assertTrue();

      // 第二枪必须能发出去并成功恢复
      const shot2: ConnectTicket = gate.acquire();
      expect(shot2.probing).assertTrue();
      gate.onSettled(shot2.seq, true, false);
      expect(gate.isHung()).assertFalse();
      expect(gate.isProbeArmed()).assertFalse();
      expect(gate.pendingCount()).assertEqual(1);
    });

    it('disarms_probe_immediately_on_fast_reject', 0, () => {
      const gate: SppConnectGate = new SppConnectGate();
      const first: ConnectTicket = gate.acquire();
      gate.onTimeout(first.seq, true);
      gate.armProbe();

      const probe: ConnectTicket = gate.acquire();
      // 10ms 级 2900099 秒拒：协议栈在拒一切，立刻关闸
      gate.onSettled(probe.seq, false, true);
      expect(gate.isProbeArmed()).assertFalse();
      expect(gate.isHung()).assertTrue();

      let blocked: boolean = false;
      try {
        gate.acquire();
      } catch (error) {
        blocked = (error as ToneError).diagnostic.indexOf(GATE_HUNG_TAG) === 0;
      }
      expect(blocked).assertTrue();
    });

    it('escalates_to_wedged_after_fast_reject_disarms_probe_and_rearms_from_cold_hung', 0, () => {
      const gate: SppConnectGate = new SppConnectGate();
      const first: ConnectTicket = gate.acquire();
      // 模拟：第一轮超时后未调 armProbe()（例如 waitHungConnect 中途被用户取消），之后新一轮撞上 GATE_HUNG
      gate.onTimeout(first.seq, true);
      let firstHung: boolean = false;
      try {
        gate.acquire();
      } catch (error) {
        firstHung = (error as ToneError).diagnostic.indexOf(GATE_HUNG_TAG) === 0;
      }
      expect(firstHung).assertTrue();
      // 即使此前 wedgedPreviously=true，只要本轮没观测到秒拒，就绝不能直接升级 WEDGED，而是显式 armProbe 再判 STALLED
      expect(gate.shouldEscalateHung(0, true)).assertFalse();
      gate.armProbe();
      expect(gate.isProbeArmed()).assertTrue();

      // 用户点重试：第一枪探测在 10ms 内被 2900099 秒拒 → 立刻关闸并记 fastRejected
      const probe: ConnectTicket = gate.acquire();
      gate.onSettled(probe.seq, false, true);
      expect(gate.isProbeArmed()).assertFalse();
      expect(gate.wasFastRejected()).assertTrue();

      // 同轮下一枪撞 GATE_HUNG：即使因 1ms 边界导致调用方 fastRejectsSeen=0，也必须能升级成 WEDGED
      let secondHung: boolean = false;
      try {
        gate.acquire();
      } catch (error) {
        secondHung = (error as ToneError).diagnostic.indexOf(GATE_HUNG_TAG) === 0;
      }
      expect(secondHung).assertTrue();
      expect(gate.shouldEscalateHung(0, true)).assertTrue();
    });

    it('never_escalates_cold_hung_even_when_wedged_previously_if_no_fast_reject', 0, () => {
      const gate: SppConnectGate = new SppConnectGate();
      const first: ConnectTicket = gate.acquire();
      gate.onTimeout(first.seq, false);
      // 场景：首轮在 waitHungConnect 期间被取消（未 armProbe），之前进程又曾有过 STALLED（wedgedSince>0）
      expect(gate.wasFastRejected()).assertFalse();
      expect(gate.shouldEscalateHung(0, true)).assertFalse();
      gate.armProbe();
      expect(gate.isProbeArmed()).assertTrue();
      // 下一轮探测可以正常发出（不会被卡死在 STALLED）
      const retry: ConnectTicket = gate.acquire();
      expect(retry.probing).assertTrue();
      gate.onSettled(retry.seq, true, false);
      expect(gate.isHung()).assertFalse();
    });

    it('rearms_off_and_updates_hung_secure_on_second_timeout', 0, () => {
      const gate: SppConnectGate = new SppConnectGate();
      const first: ConnectTicket = gate.acquire();
      gate.onTimeout(first.seq, true);
      gate.armProbe();

      const second: ConnectTicket = gate.acquire();
      gate.onTimeout(second.seq, false);
      expect(gate.isHung()).assertTrue();
      expect(gate.isProbeArmed()).assertFalse();
      expect(gate.hungSecure()).assertFalse();
      expect(gate.pendingCount()).assertEqual(2);

      // 更早的 first 迟到回来，不能把 second 的 hungOpen 清掉
      expect(gate.onLate(first.seq, true)).assertFalse();
      expect(gate.isHung()).assertTrue();
      expect(gate.pendingCount()).assertEqual(1);

      // second 回来才清掉 hungOpen
      expect(gate.onLate(second.seq, true)).assertTrue();
      expect(gate.isHung()).assertFalse();
      expect(gate.pendingCount()).assertEqual(0);
    });
  });
}
