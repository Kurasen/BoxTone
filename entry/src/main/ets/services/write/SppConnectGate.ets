import { I18n } from '../../common/i18n/I18n';
import { ToneError, ToneErrorReason } from '../bluetooth/ToneTypes';

/** Gate 拒绝错误前缀：供 LinkConnector 区分闸门拦截与蓝牙栈真实错误 */
export const GATE_BUSY_TAG: string = 'GATE_BUSY';
export const GATE_HUNG_TAG: string = 'GATE_HUNG';

/** 一次建链准入结果 */
export interface ConnectTicket {
  seq: number;
  probing: boolean;
}

/**
 * 进程级 SPP 建链闸门（不依赖蓝牙 Kit，可脱离真机单测）。
 *
 * 解决的问题（docs/write-engine.md 第 8.1 节）：
 * 1. 鸿蒙没有取消已发出 sppConnect 的接口：有一条请求正在飞（inFlightSeq !== 0）时，
 *    绝不并发叠发第二条。
 * 2. 请求超时无回调（hungOpen）且还没走完等待窗时，不发新请求；但等满窗口判 STALLED 后，
 *    必须通过 armProbe() 允许下一轮探测——且是一轮探测而不是「一枪」，因为断开音频后的
 *    第一枪在 46/47 次中会被耳机拒（-1），第二枪才会连上（17 节样本 1）。
 * 3. 若探测枪在 FAST_REJECT_MS 内被 2900099 秒拒，说明协议栈在拒一切，立刻关闸；
 *    若再次超时，更新 hungSeq/hungSecure 并关闸。
 * 4. inFlightSeq 与 hungSeq 均绑定请求序号：陈年挂起请求的迟到回调不会误清当前飞行
 *    或最新挂起的状态。
 */
export class SppConnectGate {
  private requestSeq: number = 0;
  private inFlightSeq: number = 0;
  private hungSeq: number = 0;
  private hungOpen: boolean = false;
  private hungSecureMode: boolean = false;
  private probeArmed: boolean = false;
  private fastRejected: boolean = false;
  private pendingTimeouts: number = 0;

  isInFlight(): boolean {
    return this.inFlightSeq !== 0;
  }

  isHung(): boolean {
    return this.hungOpen;
  }

  isProbeArmed(): boolean {
    return this.probeArmed;
  }

  wasFastRejected(): boolean {
    return this.fastRejected;
  }

  hungSecure(): boolean {
    return this.hungSecureMode;
  }

  pendingCount(): number {
    return this.pendingTimeouts;
  }

  /** 允许下一轮重试放行探测（在 LinkConnector 等满 HUNG_CONNECT_WAIT_MS 判 STALLED 时调用） */
  armProbe(): void {
    if (this.hungOpen) {
      this.probeArmed = true;
      this.fastRejected = false;
    }
  }

  /**
   * 遇到 GATE_HUNG 时是否应升级为 WEDGED（纯查询，不修改闸门状态）。
   * 只有本轮已观测到 10ms 秒拒（或探针刚被秒拒关闸）且此前曾判过挂起/卡死才升级；
   * 返回 false 时由调用方显式调用 armProbe() 放行下一轮探测。
   */
  shouldEscalateHung(fastRejectsSeen: number, wedgedPreviously: boolean): boolean {
    return (fastRejectsSeen > 0 || this.fastRejected) && wedgedPreviously;
  }

  /**
   * 申请发起一次 sppConnect。
   * 不允许时抛带明确 diagnostic 前缀（GATE_BUSY / GATE_HUNG）的 ToneError（code=0，避免被算成 2900099 秒拒）。
   */
  acquire(): ConnectTicket {
    if (this.inFlightSeq !== 0) {
      const busy: ToneError = new ToneError(I18n.t('toneErr.serialFailed'), 0);
      busy.reason = ToneErrorReason.LINK;
      busy.diagnostic = `${GATE_BUSY_TAG} inFlight=${this.inFlightSeq} pending=${this.pendingTimeouts}`;
      throw busy;
    }
    if (this.hungOpen && !this.probeArmed) {
      const hung: ToneError = new ToneError(I18n.t('toneErr.linkStalled'), 0);
      hung.reason = ToneErrorReason.STALLED;
      hung.diagnostic = `${GATE_HUNG_TAG} hungSeq=${this.hungSeq} pending=${this.pendingTimeouts}`;
      throw hung;
    }
    const probing: boolean = this.hungOpen && this.probeArmed;
    this.requestSeq++;
    this.inFlightSeq = this.requestSeq;
    const ticket: ConnectTicket = { seq: this.requestSeq, probing: probing };
    return ticket;
  }

  /** 超时窗口内正常回调 */
  onSettled(seq: number, ok: boolean, fastReject: boolean): void {
    // 非当前飞行请求的陈旧回调不得修改闸门状态（如清除 hungOpen 或撤掉新请求的探针）
    if (this.inFlightSeq !== seq) {
      return;
    }
    this.inFlightSeq = 0;
    if (ok) {
      this.hungOpen = false;
      this.probeArmed = false;
      this.fastRejected = false;
      return;
    }
    if (fastReject) {
      // 10ms 级 2900099 秒拒：协议栈在拒一切，立刻关闸
      this.probeArmed = false;
      this.fastRejected = true;
    }
  }

  /** 超时无回调：记录最新挂起请求并关闸 */
  onTimeout(seq: number, secure: boolean): void {
    if (this.inFlightSeq === seq) {
      this.inFlightSeq = 0;
    }
    this.pendingTimeouts++;
    this.hungSeq = seq;
    this.hungSecureMode = secure;
    this.hungOpen = true;
    this.probeArmed = false;
    this.fastRejected = false;
  }

  /**
   * 迟到回调到达；返回它是否就是最近一次挂起的请求（只有最新那条才会交给 lateWaiter）。
   * 无论成功失败，只要是 hungSeq 回来，就解除 hungOpen。
   */
  onLate(seq: number, ok: boolean): boolean {
    this.pendingTimeouts = Math.max(0, this.pendingTimeouts - 1);
    const latest: boolean = seq === this.hungSeq;
    if (latest) {
      this.hungOpen = false;
      this.probeArmed = false;
      this.fastRejected = false;
    }
    return latest;
  }
}
