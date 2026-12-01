import { BusinessError } from '@kit.BasicServicesKit';
import { MbbSpec } from '../../common/constants/AppConstants';
import { I18n } from '../../common/i18n/I18n';
import { FormatUtils } from '../../common/utils/FormatUtils';
import { Logger } from '../../common/utils/Logger';
import { BluetoothService } from '../BluetoothService';
import { SettingsService } from '../SettingsService';
import { ToneStatus } from '../bluetooth/MbbProtocol';
import { CancelledError, isToneError, ToneError, ToneErrorReason } from '../bluetooth/ToneTypes';
import { AudioGateState, AudioLink } from './AudioLink';
import { DeviceTimeline } from './DeviceTimeline';
import { LinkConnector } from './LinkConnector';
import { MbbSession } from './MbbSession';
import { SppChannel } from './SppChannel';
import { SppErrors } from './SppErrors';
import { ToneUploader } from './ToneUploader';
import { WriteGuard } from './WriteGuard';
import { WriteSpec } from './WriteSpec';
import {
  CommandOutcome,
  StepProgress,
  WriteStep,
  TraceSink,
  UploadReport,
  UploadState,
  UploadTiming,
  WriteOutcome
} from './WriteTypes';

const MODULE: string = 'WriteEngine';
const TRACE_MODULE: string = 'WriteTrace';

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => {
      resolve();
    }, ms);
  });
}

/** 报文级诊断：Logger.debug 只在 debug 包落盘，正式包不留设备地址与通信内容 */
const trace: TraceSink = (line: string): void => {
  Logger.debug(TRACE_MODULE, line);
};

/**
 * 串行队列：同一时刻只有一个设备操作在跑。
 *
 * 旧实现里写入、恢复默认音、失败后的后台回滚、写完后的音频恢复各自用定时器触发，
 * 靠 writing / recovering 两个布尔量互相避让，仍会出现「回滚任务和新写入抢同一条串口」的交错。
 * 所有会碰串口的操作都排进这条队列后，交错从结构上就不存在了。
 */
class SerialQueue {
  private tail: Promise<void> = Promise.resolve();
  private depth: number = 0;

  run<T>(task: () => Promise<T>): Promise<T> {
    this.depth++;
    const result: Promise<T> = this.tail.then((): Promise<T> => task());
    this.tail = result.then((): void => {
      this.depth--;
    }, (): void => {
      this.depth--;
    });
    return result;
  }

  busy(): boolean {
    return this.depth > 0;
  }
}

/**
 * 进度闸门：单调、限频。
 * 擦写进度约 80ms 一包，全推给界面会让主线程忙于重绘，而串口回调也排在主线程上。
 * 阶段文案变化与 97% 之后的收尾进度不限频，保证界面不会停在旧阶段上。
 */
class ProgressGate {
  private readonly sink: StepProgress | undefined;
  private shown: number = 0;
  private lastAt: number = 0;
  private lastStage: string = '';
  private lastStep: string = '';

  constructor(sink: StepProgress | undefined) {
    this.sink = sink;
  }

  /** step 为空时按进度区间推出；只有「等耳机收尾」需要显式传 WriteStep.WAIT */
  emit(ratio: number, stage: string, step: string = ''): void {
    const sink: StepProgress | undefined = this.sink;
    if (sink === undefined) {
      return;
    }
    let bounded: number = ratio > 1 ? 1 : (ratio < 0 ? 0 : ratio);
    const resolved: string = step.length > 0 ? step : WriteStep.of(bounded);
    const stageChanged: boolean = stage !== this.lastStage || resolved !== this.lastStep;
    if (bounded <= this.shown) {
      if (!stageChanged) {
        return;
      }
      bounded = this.shown;
    }
    const now: number = Date.now();
    if (!stageChanged && bounded < 0.97 && now - this.lastAt < WriteSpec.PROGRESS_MIN_INTERVAL_MS) {
      return;
    }
    this.shown = bounded;
    this.lastAt = now;
    this.lastStage = stage;
    this.lastStep = resolved;
    sink(bounded, stage, resolved);
  }

  /** 整包重来：进度如实回到起点 */
  reset(): void {
    this.shown = 0;
    this.lastStage = '';
    this.lastStep = '';
    this.lastAt = 0;
  }
}

/** 一次回滚尝试的结果 */
class RollbackResult {
  static readonly DONE: number = 0;
  static readonly RETRY: number = 1;
  static readonly GIVE_UP: number = 2;
}

/** 回滚目标：失败前耳机在用的音效 */
class RollbackPlan {
  deviceId: string;
  neutral: boolean;
  /** 0 = 出厂默认；其他为内置音效 id */
  targetId: number;
  /** 真正发起过建链的次数（盒盖合着时只检查、不计数） */
  connectTries: number = 0;

  constructor(deviceId: string, neutral: boolean, targetId: number) {
    this.deviceId = deviceId;
    this.neutral = neutral;
    this.targetId = targetId;
  }
}

/**
 * 盒音写入引擎。
 *
 * 一次写入的状态机：
 *
 *   等设备就绪（冷却/沉降）→ 建链 → 握手（读状态、型号、协议）→ 松开音频
 *   → 上传（声明 → 选中目标槽位 → 分窗传输 → 擦写）→ 收尾确认
 *
 * 失败处置按「数据走到了哪一步」决定，而不是按错误码猜：
 * - 数据还没收完就断链：整包重来一轮（最多 MAX_UPLOAD_ROUNDS 轮），耳机侧没有任何东西落盘；
 * - 数据收完、只差选中：换一条新链路只补一条选中命令；
 * - 已预选目标槽位但数据没写完：槽位是空的，后台回滚到写入前在用的音效，避免开盖没声音。
 *
 * 系统层面：整个过程持有 WriteGuard（短时任务 + 屏幕常亮），退到后台不会被挂起。
 */
export class WriteEngine {
  private static readonly queue: SerialQueue = new SerialQueue();
  private static pooled: MbbSession | null = null;
  private static poolTimer: number = -1;
  private static active: MbbSession | null = null;
  private static cancelRequested: boolean = false;
  private static writing: boolean = false;
  private static writingToneId: string = '';
  private static rollbackPending: boolean = false;
  /** 回滚正在建链/发命令：用户发起新操作时据此打断它 */
  private static rollbackRunning: boolean = false;
  /** 用户发起的写入/恢复默认/切内置音正在进行或排队 */
  private static userOps: number = 0;
  private static rollbackTimer: number = -1;
  private static audioRestoreTimer: number = -1;

  // ---------------------------------------------------------------- 状态查询

  /** 是否有写入正在进行 */
  static isWriting(): boolean {
    return WriteEngine.writing;
  }

  /** 用户发起的操作是否在进行：只有它会挡住新的写入，后台回滚不会 */
  static isUserBusy(): boolean {
    return WriteEngine.userOps > 0;
  }

  /**
   * 用户发起了新的写入/恢复默认/切内置音：后台回滚就没有意义了（新操作会重新设定槽位），直接放弃。
   * 2026-11-26 20:22 真机：回滚连不上耳机，前后五轮占了一分多钟，期间用户点写入一直被拦在「正在恢复默认开盒音」。
   */
  private static abandonRollback(): void {
    if (!WriteEngine.rollbackPending && !WriteEngine.rollbackRunning) {
      return;
    }
    WriteEngine.cancelRollbackTimer();
    WriteEngine.rollbackPending = false;
    if (WriteEngine.rollbackRunning) {
      WriteEngine.cancelActive();
    }
    Logger.info(MODULE, '用户发起新操作，放弃后台回滚');
  }

  /** 任何设备操作在跑或排队 */
  static isBusy(): boolean {
    return WriteEngine.writing || WriteEngine.rollbackPending || WriteEngine.queue.busy();
  }

  static activeToneId(): string {
    return WriteEngine.writingToneId;
  }

  /** 用户取消当前操作：等待中的回执与挂起等待立刻以取消结束 */
  static cancelActive(): void {
    WriteEngine.cancelRequested = true;
    SppChannel.wakeLateWaiter();
    const session: MbbSession | null = WriteEngine.active;
    if (session !== null) {
      session.cancel();
    }
  }

  /** 失败归类：链路级失败（而非耳机拒绝）值得自动重来 */
  static isLinkFailure(error: Object): boolean {
    if (!isToneError(error)) {
      return false;
    }
    const toneError: ToneError = error as ToneError;
    const reason: string = toneError.reason;
    if (reason === ToneErrorReason.FLUSH_TIMEOUT || reason === ToneErrorReason.DATA_WRITTEN ||
      reason === ToneErrorReason.CANCELLED || reason === ToneErrorReason.AUDIO_HELD ||
      reason === ToneErrorReason.WEDGED || reason === ToneErrorReason.STALLED) {
      return false;
    }
    if (reason === ToneErrorReason.LINK || reason === ToneErrorReason.ACK_TIMEOUT) {
      return true;
    }
    const code: number = toneError.code;
    return code === SppErrors.IO_ERROR || code === SppErrors.NOT_ACCEPTED ||
      code === SppErrors.SERVICE_NOT_READY || code === SppErrors.BT_OFF;
  }

  // ---------------------------------------------------------------- 写入

  /** 写入一条自定义音效；失败抛 ToneError */
  static async write(deviceId: string, toneId: string, pcm: Uint8Array, neutral: boolean,
    onProgress?: StepProgress): Promise<WriteOutcome> {
    WriteEngine.abandonRollback();
    WriteEngine.writing = true;
    WriteEngine.writingToneId = toneId;
    WriteEngine.userOps++;
    try {
      return await WriteEngine.queue.run<WriteOutcome>((): Promise<WriteOutcome> => {
        return WriteEngine.runWrite(deviceId, pcm, neutral, new ProgressGate(onProgress));
      });
    } finally {
      WriteEngine.userOps--;
      WriteEngine.writing = false;
      WriteEngine.writingToneId = '';
    }
  }

  private static async runWrite(deviceId: string, pcm: Uint8Array, neutral: boolean,
    gate: ProgressGate): Promise<WriteOutcome> {
    WriteEngine.cancelAudioRestore();
    WriteEngine.cancelRequested = false;
    await WriteGuard.acquire();
    const startedAt: number = Date.now();
    let settleWait: number = 0;
    // 间隔测试：上一条写完到这一条点下去隔了多久、这次按多少秒等，和本条结局对照看
    const lastFlash: number = DeviceTimeline.of(deviceId).lastFlashedAt;
    const gapNote: string = `gap=${WriteSpec.postFlashGapMs()}ms sinceFlash=${lastFlash > 0 ? startedAt - lastFlash : -1}ms`;
    Logger.info(MODULE, `GAP_TEST ${gapNote}`);
    try {
      for (let round = 1; round <= WriteSpec.MAX_UPLOAD_ROUNDS; round++) {
        if (round > 1) {
          gate.reset();
        }
        const session: MbbSession = await WriteEngine.openSession(deviceId, neutral, gate, round,
          MbbSpec.CONNECT_TOTAL_BUDGET_MS, (waitedMs: number): void => {
            settleWait += waitedMs;
          });
        WriteEngine.active = session;
        const linkedAt: number = Date.now();
        let before: ToneStatus | null = null;
        let uploadState: UploadState | null = null;
        /**
         * 本轮会话收尾：记沉降期、交还会话。
         *
         * 为什么要单独抽出来：DATA_WRITTEN 分支是 `return await applyOnly(...)`，applyOnly 连同它自己的
         * finally 会先于本轮 finally 执行。那时 endUpload 还没跑，timeline.settleUntil 还是 0——
         * applyOnly 会不等沉降就建链（耳机正在擦闪存），结束后 releaseSession 还会把会话当「可留热连接」收进池子。
         * 所以补发之前先显式收尾一次，finally 靠这个标志跳过。
         */
        let roundFinalized: boolean = false;
        const finalizeRound = (): void => {
          if (roundFinalized) {
            return;
          }
          roundFinalized = true;
          WriteEngine.active = null;
          // 耳机收完整包才会去擦闪存：这时记沉降期，下一次连接要等它。
          // 传到一半断开不记——那种情况由串口掉线时记下的冷却负责，和旧实现一致
          const flashed: boolean = uploadState !== null && uploadState.receivedAll;
          session.endUpload(flashed);
          if (flashed) {
            // 设备页「保存中」与沉降期用同一个时钟：设备页、写入弹窗倒计时、前置提示的秒数一致，
            // 设备页一变回已连接，下一条写入就不再等待（docs/write-engine.md 第 8.2 节）。
            // 放在 endUpload 之后：成功路径上 try 里的 return 先于这里执行，那时沉降期还没记
            BluetoothService.markCaseSettling(deviceId, DeviceTimeline.of(deviceId).settleLeft());
          }
          WriteEngine.releaseSession(session);
        };
        try {
          gate.emit(0.04, I18n.t('stage.readStatus'));
          before = await session.query();
          gate.emit(0.06, I18n.t('stage.readTone'));
          await session.readDeviceModel();
          const protocol: number = await session.protocolVersion();
          // 诊断：握手花了多久、此刻音频是否已被连回。21:47:02 那次在握手结束后 100ms 内被连回，
          // 随后 09 09 没有任何窗口；先攒样本，不据此改时序（docs/write-engine.md 第 8.2 节）
          trace(`HANDSHAKE_DONE ms=${Date.now() - linkedAt} audio=${session.audio.isLinked() ? 'linked' : 'down'} ` +
            `sinceRelease=${WriteEngine.sinceRelease(session.audio)}ms`);
          // 传输前音频又被系统连回：数据还没开始发，可以完整走「认领 + 断开 + 等它真正掉下去」
          if (session.audio.isLinked()) {
            trace('AUDIO_PRE_SUPPRESS 传输前音频已连回，先断开');
            await session.audio.release();
          }
          session.beginUpload(protocol, before.volume);
          const uploader: ToneUploader = new ToneUploader(session, WriteEngine.uploadTiming(), trace,
            (ratio: number, stage: string): void => {
              gate.emit(ratio, stage);
            });
          uploadState = uploader.state;
          const report: UploadReport = await uploader.run(pcm, protocol);
          gate.emit(0.97, I18n.t('stage.apply'));
          let status: ToneStatus = new ToneStatus(true, true, before.volume, MbbSpec.TONE_CUSTOM_ID, true);
          if (!report.preselected) {
            // 传输前没能确认选中：在同一条链路上补发；链路已断会抛 DATA_WRITTEN，由下面换链路补
            status = await session.confirmCustom(before.volume);
          } else {
            // 已预选：耳机写完后很快会收掉串口，再发命令只会撞 2901054 并白记一次冷却
            trace('TONE_ALREADY_SELECTED 传输前已选中，跳过收尾补发');
          }
          gate.emit(1, I18n.t('stage.applied'));
          const outcome: WriteOutcome = new WriteOutcome(status);
          outcome.flushConfirmed = report.flushConfirmed;
          outcome.attempts = round;
          WriteEngine.fillOutcome(outcome, session, deviceId, startedAt, settleWait);
          WriteEngine.logMatrix(deviceId, session, 'ok', `bytes=${pcm.length} rounds=${round} ` +
            `transfer=${report.transferMs}ms confirm=${report.flushConfirmed ? '09 06' : 'silent'} ${gapNote}`);
          // 保存窗口在下面 finally 里按沉降期设置，这里只排音频恢复
          WriteEngine.scheduleAudioRestore(deviceId, 0);
          return outcome;
        } catch (error) {
          // 失败过的会话不再进热会话池：链路可能已被耳机收回（合盖），复用只会对着死 socket 写
          session.close();
          const failure: ToneError = SppErrors.describe(error, neutral);
          const receivedAll: boolean = uploadState !== null && uploadState.receivedAll;
          const preselected: boolean = uploadState !== null && uploadState.preselected;
          WriteEngine.logMatrix(deviceId, session, 'fail', `code=${failure.code} reason=${failure.reason} ` +
            `round=${round} received=${receivedAll} preselected=${preselected} ${gapNote}`);
          if (failure instanceof CancelledError || WriteEngine.cancelRequested) {
            if (preselected && !receivedAll) {
              WriteEngine.scheduleRollback(deviceId, neutral, before);
            }
            // 取消时串口被我们自己关掉，底层报的可能是「链路断开」：统一按取消上报
            throw WriteEngine.cancelRequested ? new CancelledError() : failure;
          }
          // 数据已经完整写进耳机、只差选中：换一条链路补一条命令，不重传整包
          if (failure.reason === ToneErrorReason.DATA_WRITTEN) {
            Logger.warn(MODULE, '音效数据已写入，改为换链路只补发选中命令');
            gate.emit(0.97, I18n.t('write.stageApplyOnly'));
            // 顺序不能换：先把沉降期落到旧会话上，applyOnly 建链时才会等
            finalizeRound();
            return await WriteEngine.applyOnly(deviceId, neutral, gate, startedAt, settleWait, failure);
          }
          // 数据还没收完就断链：耳机侧没有落盘，整包重来一轮
          if (round < WriteSpec.MAX_UPLOAD_ROUNDS && !receivedAll && WriteEngine.isLinkFailure(failure)) {
            // 回执超时（-98）时串口其实还开着，日志按 reason 区分，免得误读成断链
            Logger.warn(MODULE, `传输未完成，整包重来 reason=${failure.reason} code=${failure.code} round=${round}`);
            gate.emit(0.02, I18n.t('write.stageLinkRetry'));
            await sleep(WriteSpec.ROUND_GAP_MS);
            continue;
          }
          if (preselected) {
            WriteEngine.scheduleRollback(deviceId, neutral, before);
          }
          throw failure;
        } finally {
          finalizeRound();
        }
      }
      throw new ToneError(I18n.f('write.failedWith', [`${3003}`]));
    } finally {
      await WriteGuard.release();
    }
  }

  /**
   * 数据已在耳机里：换一条新链路只补「选中自定义槽位」。
   *
   * 调用前 runWrite 已经 `finalizeRound()`，所以这里的建链会老老实实等满沉降期（最长约 25 秒）。
   * 这段时间弹窗停在 APPLY（97%），不能把 gate 直接丢给 openSession——那样会退回 WAIT，
   * 进度条消失、步骤条倒退两步、标题也变回「正在连接耳机」。所以传入 onWait 自己发文案。
   */
  private static async applyOnly(deviceId: string, neutral: boolean, gate: ProgressGate | null, startedAt: number,
    settleWait: number, original: ToneError): Promise<WriteOutcome> {
    let session: MbbSession | null = null;
    // runWrite 在 `return await` 之后不再读 settleWait，本段等待就地累加即可
    let totalWait: number = settleWait;
    const notifyWait = (kind: string, leftMs: number): void => {
      if (gate === null) {
        return;
      }
      if (leftMs <= 0) {
        // 等待结束：立刻切回「重新连接以应用音效」，别让副标题停在「约 1 秒」进建链
        gate.emit(0.97, I18n.t('write.stageApplyOnly'), WriteStep.APPLY);
        return;
      }
      const seconds: string = `${Math.max(1, Math.ceil(leftMs / 1000))}`;
      const text: string = kind === LinkConnector.WAIT_SETTLE ?
        I18n.f('write.stageWaitFlashForApply', [seconds]) : I18n.t('write.stageWaitReady');
      gate.emit(0.97, text, WriteStep.APPLY);
    };
    try {
      session = await WriteEngine.openSession(deviceId, neutral, null, 2, MbbSpec.CONNECT_TOTAL_BUDGET_MS,
        (ms: number): void => {
          totalWait += ms;
        }, notifyWait);
      WriteEngine.active = session;
      const current: ToneStatus = await session.query();
      const status: ToneStatus = await session.confirmCustom(current.volume);
      Logger.info(MODULE, `补发选中成功 槽位=${status.toneId} 音量=${status.volume} wait=${totalWait - settleWait}ms`);
      const outcome: WriteOutcome = new WriteOutcome(status);
      outcome.via = 'apply-only';
      outcome.attempts = 2;
      WriteEngine.fillOutcome(outcome, session, deviceId, startedAt, totalWait);
      WriteEngine.logMatrix(deviceId, session, 'ok', 'via=apply-only');
      // 数据是上一轮写进去的：保存窗口由那一轮的 finally 按沉降期设置
      WriteEngine.scheduleAudioRestore(deviceId, 0);
      return outcome;
    } catch (error) {
      Logger.warn(MODULE, `补发选中失败：${SppErrors.messageOf(error)}`);
      /**
       * 这一段最长要等 25 秒沉降再重连，期间合盖、卡死、耳机够不着都可能发生。
       * 这些结局各有各的引导（合盖 → 开盖重试；卡死 → 重启应用），直接 throw original
       * 会把它们全吞成 DATA_WRITTEN 的原始错误码，用户就看不到该做什么了。
       */
      if (isToneError(error)) {
        const tone: ToneError = error as ToneError;
        if (tone.reason === ToneErrorReason.WEDGED || tone.reason === ToneErrorReason.STALLED ||
          tone.reason === ToneErrorReason.UNREACHABLE) {
          Logger.warn(MODULE, `补发选中失败按新错误上报 reason=${tone.reason} code=${tone.code}`);
          throw tone;
        }
      }
      throw original;
    } finally {
      WriteEngine.active = null;
      if (session !== null) {
        // 一律关掉、不进热池：走到这里说明耳机刚写完闪存，随后会自己收掉串口；
        // 而且超时那条路径 socket 往往还是 isOpen()，交给 releaseSession 会被当成「可留热连接」
        session.close();
      }
    }
  }

  // ---------------------------------------------------------------- 命令类操作

  /** 恢复出厂开盒音 */
  static restoreDefault(deviceId: string, neutral: boolean): Promise<CommandOutcome> {
    return WriteEngine.userCommand((): Promise<CommandOutcome> => {
      return WriteEngine.runCommand(deviceId, neutral, 'restore', (session: MbbSession): Promise<ToneStatus> => {
        return session.restoreDefault();
      });
    });
  }

  private static async userCommand(task: () => Promise<CommandOutcome>): Promise<CommandOutcome> {
    WriteEngine.abandonRollback();
    WriteEngine.userOps++;
    try {
      return await WriteEngine.queue.run<CommandOutcome>(task);
    } finally {
      WriteEngine.userOps--;
    }
  }

  /** 切换到盒端内置音效：只发选中命令，不写闪存 */
  static selectBuiltIn(deviceId: string, neutral: boolean, id: number): Promise<CommandOutcome> {
    return WriteEngine.userCommand((): Promise<CommandOutcome> => {
      return WriteEngine.runCommand(deviceId, neutral, `tone id=${id}`, (session: MbbSession): Promise<ToneStatus> => {
        return session.selectBuiltIn(id);
      });
    });
  }

  private static async runCommand(deviceId: string, neutral: boolean, action: string,
    body: (session: MbbSession) => Promise<ToneStatus>): Promise<CommandOutcome> {
    WriteEngine.cancelAudioRestore();
    WriteEngine.cancelRequested = false;
    await WriteGuard.acquire();
    try {
      for (let round = 1; round <= 2; round++) {
        const session: MbbSession = await WriteEngine.openSession(deviceId, neutral, null, round,
          MbbSpec.CONNECT_TOTAL_BUDGET_MS, (): void => {
          });
        WriteEngine.active = session;
        try {
          const status: ToneStatus = await body(session);
          const outcome: CommandOutcome = new CommandOutcome(status);
          outcome.hwModel = WriteEngine.rememberModel(deviceId, session);
          outcome.protocol = session.protocolUsed;
          outcome.audioGate = session.audio.state;
          WriteEngine.logMatrix(deviceId, session, 'ok', `action=${action} tone=${status.toneId}`);
          WriteEngine.scheduleAudioRestore(deviceId, WriteSpec.AUDIO_RESTORE_DELAY_MS);
          return outcome;
        } catch (error) {
          session.close();
          const failure: ToneError = SppErrors.describe(error, neutral);
          WriteEngine.logMatrix(deviceId, session, 'fail', `action=${action} code=${failure.code} ` +
            `reason=${failure.reason}`);
          if (round < 2 && !(failure instanceof CancelledError) && WriteEngine.isLinkFailure(failure)) {
            Logger.warn(MODULE, `${action} 链路中断，重试一次 code=${failure.code}`);
            await sleep(WriteSpec.ROUND_GAP_MS);
            continue;
          }
          throw failure;
        } finally {
          WriteEngine.active = null;
          WriteEngine.releaseSession(session);
        }
      }
      throw new ToneError(I18n.t('write.restoreFailed'));
    } finally {
      await WriteGuard.release();
    }
  }

  // ---------------------------------------------------------------- 会话

  /**
   * 取一条可用会话：同一台耳机的热会话还活着就复用（省掉约 3 秒建链），否则重新建链。
   * gate 为 null 时不显示阶段文案（后台回滚、命令类操作）。
   */
  private static async openSession(deviceId: string, neutral: boolean, gate: ProgressGate | null, round: number,
    budgetMs: number, onWaited: (ms: number) => void,
    onWait?: (kind: string, leftMs: number) => void): Promise<MbbSession> {
    const timeline: DeviceTimeline = DeviceTimeline.of(deviceId);
    const cancelled: () => boolean = (): boolean => WriteEngine.cancelRequested;
    const pooled: MbbSession | null = WriteEngine.takePooled(deviceId);
    const audio: AudioLink = pooled !== null ? pooled.audio : new AudioLink(deviceId, timeline, trace, cancelled);
    const connector: LinkConnector = new LinkConnector(deviceId, neutral, timeline, audio, trace, cancelled);

    if (gate !== null) {
      gate.emit(0.02, round > 1 ? I18n.t('write.stageReconnect') : I18n.t('write.stageKeepCase'));
    }
    let logged: boolean = false;
    const waited: number = await connector.waitDeviceReady((kind: string, leftMs: number): void => {
      if (onWait !== undefined) {
        // 补发选中阶段：调用方要保持「正在应用 97%」，只换细节文案（见 applyOnly）
        onWait(kind, leftMs);
        return;
      }
      if (gate === null) {
        return;
      }
      if (kind === LinkConnector.WAIT_SETTLE) {
        // 刚写完上一条时耳机要收尾，这段静默常有 10 秒以上：把剩余秒数告诉用户
        gate.emit(0.02, I18n.f('write.stageWaitFlash', [`${Math.max(1, Math.ceil(leftMs / 1000))}`]),
          WriteStep.WAIT);
      } else {
        gate.emit(0.02, I18n.t('write.stageWaitReady'), WriteStep.WAIT);
      }
      if (!logged) {
        logged = true;
        Logger.info(MODULE, `等待耳机就绪 kind=${kind} left=${leftMs}ms`);
      }
    });
    onWaited(waited);
    if (onWait !== undefined) {
      // 等待结束的通知：不补这一下，等完沉降进建链的那几秒里副标题会停在「约 1 秒」
      if (waited > 0) {
        onWait(LinkConnector.WAIT_SETTLE, 0);
      }
    } else if (waited > 0 && gate !== null) {
      // 标题已是「正在连接耳机」：细节行不再重复，改为提醒保持入盒开盖
      gate.emit(0.02, I18n.t('write.stageKeepCase'));
    }

    if (pooled !== null) {
      if (await pooled.probeAlive()) {
        pooled.audio.state = AudioGateState.REUSED;
        Logger.info(MODULE, `SESSION_REUSE 复用热会话 idle=${Date.now() - pooled.channel.lastIoAt}ms`);
        return pooled;
      }
      Logger.info(MODULE, 'SESSION_DEAD 热会话探测无响应，改为重新建链');
      pooled.close();
    }
    const fresh: AudioLink = pooled !== null ? new AudioLink(deviceId, timeline, trace, cancelled) : audio;
    const freshConnector: LinkConnector = pooled !== null ?
      new LinkConnector(deviceId, neutral, timeline, fresh, trace, cancelled) : connector;
    // 走到这里时热会话要么已复用返回、要么已关掉：本进程里还开着的串口都是遗留的
    Logger.info(MODULE, `SOCKET_LEDGER before_connect ${SppChannel.ledger()}`);
    SppChannel.sweepOrphans();
    const startedAt: number = Date.now();
    let channel: SppChannel = await freshConnector.open(budgetMs);
    const lateMs: number = WriteEngine.sinceRelease(fresh);
    if (lateMs > WriteSpec.STALE_LINK_MS) {
      // 这时系统多半正把音频连回来：用这条串口要么收不到窗口，要么断音频时被一起带走（WriteSpec.STALE_LINK_MS）。
      // 自己关掉是「主动关闭活链路」，只记收尾间隔、不记冷却，也不算一轮；重建只做一次，再晚也照用
      Logger.warn(MODULE, `LINK_STALE sinceRelease=${lateMs}ms audio=${fresh.isLinked() ? 'linked' : 'down'} ` +
        `secure=${channel.secure}，关掉按标准顺序重建一次`);
      channel.close();
      channel = await freshConnector.open(budgetMs);
    }
    const session: MbbSession = new MbbSession(channel, fresh, timeline, trace);
    session.startKeepAlive();
    Logger.info(MODULE, `LINK_OPEN ms=${Date.now() - startedAt} secure=${channel.secure} audio=${fresh.state} ` +
      `sinceRelease=${WriteEngine.sinceRelease(fresh)}ms`);
    // 加密通道曾被认为传大包会断（旧注释），但 2026-11-26 的 31 次加密写入全部正常，不再告警
    return session;
  }

  /** 距最近一次确认音频断开多久；没断开过（复用热会话 / 音频本来就没连）记 -1 */
  private static sinceRelease(audio: AudioLink): number {
    return audio.releasedAt > 0 ? Date.now() - audio.releasedAt : -1;
  }

  private static takePooled(deviceId: string): MbbSession | null {
    const pooled: MbbSession | null = WriteEngine.pooled;
    WriteEngine.pooled = null;
    WriteEngine.cancelPoolTimer();
    if (pooled === null) {
      return null;
    }
    if (pooled.address.toUpperCase() === deviceId.toUpperCase() && pooled.channel.isFresh(45000)) {
      return pooled;
    }
    Logger.info(MODULE, 'SESSION_STALE 热会话已失效');
    pooled.close();
    return null;
  }

  /** 用完交还：刚写完闪存、已断开或已取消就直接关；否则留一段热连接 */
  private static releaseSession(session: MbbSession): void {
    const timeline: DeviceTimeline = DeviceTimeline.of(session.address);
    if (!session.isOpen() || WriteEngine.cancelRequested || timeline.settleLeft() > 0) {
      // 刚写完闪存：耳机随后会自己收掉 SPP，留着只会让下一次撞在死 socket 上
      session.close();
      return;
    }
    session.resetForReuse();
    const held: MbbSession | null = WriteEngine.pooled;
    if (held !== null && held !== session) {
      held.close();
    }
    WriteEngine.pooled = session;
    WriteEngine.cancelPoolTimer();
    WriteEngine.poolTimer = setTimeout(() => {
      WriteEngine.poolTimer = -1;
      const expired: MbbSession | null = WriteEngine.pooled;
      WriteEngine.pooled = null;
      if (expired !== null) {
        Logger.info(MODULE, `SESSION_EXPIRE 闲置超过 ${MbbSpec.SESSION_TTL_MS}ms，关闭串口`);
        expired.close();
      }
    }, MbbSpec.SESSION_TTL_MS);
  }

  private static cancelPoolTimer(): void {
    if (WriteEngine.poolTimer >= 0) {
      clearTimeout(WriteEngine.poolTimer);
      WriteEngine.poolTimer = -1;
    }
  }

  // ---------------------------------------------------------------- 失败回滚

  /**
   * 预选了目标槽位但数据没写完：槽位是空的，开盖会没声音或回落默认音。
   * 回滚到写入前在用的音效——之前是内置音就切回那条内置音，之前是自定义音（同一槽位已被覆盖）或默认音则恢复出厂。
   * 失败时串口通常刚断，立刻重连只会先吃冷却，所以放到后台、延迟执行。
   */
  private static scheduleRollback(deviceId: string, neutral: boolean, before: ToneStatus | null): void {
    let target: number = 0;
    if (before !== null && before.toneId > 0 && before.toneId !== MbbSpec.TONE_CUSTOM_ID) {
      target = before.toneId;
    }
    Logger.info(MODULE, `写入未完成且已预选自定义槽，安排后台回滚 target=${target}`);
    // 槽位状态不可信：先把「盒内音效」标记清掉
    SettingsService.setLastWrittenTone('');
    WriteEngine.cancelRollbackTimer();
    WriteEngine.rollbackPending = true;
    WriteEngine.rollbackLater(new RollbackPlan(deviceId, neutral, target), 0, WriteSpec.ROLLBACK_FIRST_DELAY_MS);
  }

  private static rollbackLater(plan: RollbackPlan, attempt: number, delayMs: number): void {
    WriteEngine.rollbackTimer = setTimeout(() => {
      WriteEngine.rollbackTimer = -1;
      if (!WriteEngine.rollbackPending) {
        return;
      }
      WriteEngine.queue.run<number>((): Promise<number> => WriteEngine.runRollback(plan, attempt))
        .then((result: number) => {
          // 已完成、或已被用户的新操作放弃
          if (result === RollbackResult.DONE || !WriteEngine.rollbackPending) {
            return;
          }
          if (result === RollbackResult.RETRY && attempt + 1 < WriteSpec.ROLLBACK_ATTEMPTS &&
            plan.connectTries < WriteSpec.ROLLBACK_CONNECT_TRIES) {
            WriteEngine.rollbackLater(plan, attempt + 1, WriteSpec.ROLLBACK_RETRY_DELAY_MS);
            return;
          }
          WriteEngine.rollbackPending = false;
          Logger.warn(MODULE, `回滚已放弃：耳机仍不可达 tries=${plan.connectTries} result=${result}`);
          // 恢复不了也要把音频通道放回来，免得用户连歌都听不了
          WriteEngine.scheduleAudioRestore(plan.deviceId, WriteSpec.AUDIO_RESTORE_DELAY_MS);
        }).catch((error: Error) => {
          WriteEngine.rollbackPending = false;
          Logger.warn(MODULE, `回滚异常：${error.message}`);
        });
    }, delayMs);
  }

  private static async runRollback(plan: RollbackPlan, attempt: number): Promise<number> {
    if (!WriteEngine.rollbackPending) {
      return RollbackResult.GIVE_UP;
    }
    // 盒盖合着（音频没连）时连串口只会被秒拒：先等用户开盖，最多等一轮间隔
    if (!AudioLink.linked(plan.deviceId)) {
      Logger.info(MODULE, `回滚等待开盖（第 ${attempt + 1} 次）：音频未连接，暂不建链`);
      return RollbackResult.RETRY;
    }
    WriteEngine.cancelRequested = false;
    WriteEngine.rollbackRunning = true;
    plan.connectTries++;
    await WriteGuard.acquire();
    let session: MbbSession | null = null;
    try {
      session = await WriteEngine.openSession(plan.deviceId, plan.neutral, null, 1,
        WriteSpec.ROLLBACK_CONNECT_BUDGET_MS, (): void => {
        });
      const status: ToneStatus = plan.targetId > 0 ? await session.selectBuiltIn(plan.targetId) :
        await session.restoreDefault();
      Logger.info(MODULE, `回滚完成（第 ${attempt + 1} 次）tone=${status.toneId}`);
      WriteEngine.rollbackPending = false;
      WriteEngine.scheduleAudioRestore(plan.deviceId, WriteSpec.AUDIO_RESTORE_DELAY_MS);
      return RollbackResult.DONE;
    } catch (error) {
      const failure: ToneError = SppErrors.describe(error, plan.neutral);
      Logger.warn(MODULE, `回滚失败（第 ${attempt + 1} 次）code=${failure.code} reason=${failure.reason}`);
      // 卡死或被用户打断：再试也没用，交给用户
      if (failure.reason === ToneErrorReason.WEDGED || failure.reason === ToneErrorReason.STALLED ||
        failure instanceof CancelledError) {
        return RollbackResult.GIVE_UP;
      }
      return RollbackResult.RETRY;
    } finally {
      WriteEngine.rollbackRunning = false;
      if (session !== null) {
        WriteEngine.releaseSession(session);
      }
      await WriteGuard.release();
    }
  }

  private static cancelRollbackTimer(): void {
    if (WriteEngine.rollbackTimer >= 0) {
      clearTimeout(WriteEngine.rollbackTimer);
      WriteEngine.rollbackTimer = -1;
    }
  }

  // ---------------------------------------------------------------- 音频恢复

  /**
   * 写入过程中断开了音频通道：结束后延迟重连，尽力恢复听歌状态。
   * 耳机擦闪存期间不接受新连接，所以要等；耳机常在写完后自己把 A2DP 连回来，那就不必再连。
   *
   * @param settleMs 设备页「保存中」窗口的时长；0 = 由调用方按沉降期自己设置（写入路径）。
   *   窗口只由 BluetoothService 自己的定时器结束：这里到点不再 endCaseSettling，
   *   否则写入路径 20~25 秒的窗口会在 16 秒时被提前掐掉，设备页又和写入弹窗对不上
   */
  private static scheduleAudioRestore(deviceId: string, settleMs: number): void {
    WriteEngine.cancelAudioRestore();
    if (settleMs > 0) {
      BluetoothService.markCaseSettling(deviceId, settleMs);
    }
    WriteEngine.audioRestoreTimer = setTimeout(() => {
      WriteEngine.audioRestoreTimer = -1;
      if (WriteEngine.isBusy()) {
        Logger.info(MODULE, '有新的设备操作在进行，跳过音频恢复');
        return;
      }
      if (BluetoothService.isAudioConnected(deviceId)) {
        Logger.info(MODULE, `音频通道已自行恢复，跳过重连 ${FormatUtils.maskAddress(deviceId)}`);
        return;
      }
      BluetoothService.connect(deviceId).then(() => {
        Logger.info(MODULE, `已恢复音频通道 ${FormatUtils.maskAddress(deviceId)}`);
        BluetoothService.refreshDebounced(2500);
      }).catch((error: BusinessError) => {
        Logger.info(MODULE, `恢复音频通道失败（不影响音效）code=${error.code}`);
      });
    }, WriteSpec.AUDIO_RESTORE_DELAY_MS);
  }

  private static cancelAudioRestore(): void {
    if (WriteEngine.audioRestoreTimer >= 0) {
      clearTimeout(WriteEngine.audioRestoreTimer);
      WriteEngine.audioRestoreTimer = -1;
      Logger.info(MODULE, '已取消待执行的音频恢复');
    }
  }

  // ---------------------------------------------------------------- 杂项

  private static uploadTiming(): UploadTiming {
    const timing: UploadTiming = new UploadTiming();
    timing.totalMs = MbbSpec.UPLOAD_TOTAL_TIMEOUT_MS;
    timing.idleMs = MbbSpec.UPLOAD_IDLE_TIMEOUT_MS;
    timing.flushMs = MbbSpec.UPLOAD_FLUSH_TIMEOUT_MS;
    timing.confirmMs = MbbSpec.UPLOAD_FLUSH_CONFIRM_MS;
    return timing;
  }

  private static fillOutcome(outcome: WriteOutcome, session: MbbSession, deviceId: string, startedAt: number,
    settleWait: number): void {
    outcome.hwModel = WriteEngine.rememberModel(deviceId, session);
    outcome.protocol = session.protocolUsed;
    outcome.audioGate = session.audio.state;
    outcome.settleWaitMs = settleWait;
    outcome.elapsedMs = Date.now() - startedAt;
    outcome.backgrounded = WriteGuard.wasBackgrounded();
  }

  /** 把本次会话查到的型号写进缓存，返回可用于日志/诊断的型号 */
  private static rememberModel(deviceId: string, session: MbbSession): string {
    if (session.deviceModel.length > 0) {
      BluetoothService.noteDeviceModel(deviceId, session.deviceModel);
      return session.deviceModel;
    }
    return BluetoothService.deviceModelOf(deviceId);
  }

  /** 机型矩阵：收集未验证机型兼容性的关键一行，成功失败都记 */
  private static logMatrix(deviceId: string, session: MbbSession, result: string, extra: string): void {
    const hwModel: string = WriteEngine.rememberModel(deviceId, session);
    // 写入期间音频被我们断开，activeName 常是空的：退回配对表里同一地址的名字
    const btName: string = BluetoothService.nameOf(deviceId);
    const line: string = `DEVICE_MATRIX hwModel=${hwModel.length > 0 ? hwModel : '未知'} ` +
      `btName=${btName.length > 0 ? btName : '未知'} id=${FormatUtils.maskAddress(deviceId)} ` +
      `protocol=${session.protocolUsed} audio=${session.audio.state} secure=${session.channel.secure} ` +
      `bg=${WriteGuard.wasBackgrounded()} bgMs=${WriteGuard.backgroundMs()} ` +
      `bgTask=${WriteGuard.hasContinuousTask() ? 'bt' : 'transient'} result=${result} ${extra}`;
    if (result === 'ok') {
      Logger.info(MODULE, line);
    } else {
      Logger.warn(MODULE, line);
    }
  }
}
