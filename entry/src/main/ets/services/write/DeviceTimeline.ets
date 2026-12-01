import { MbbSpec } from '../../common/constants/AppConstants';
import { Logger } from '../../common/utils/Logger';
import { SettingsService, TimelineSnapshot } from '../SettingsService';
import { WriteSpec } from './WriteSpec';

const MODULE: string = 'DeviceTimeline';

/**
 * 每台耳机的「时间线」。
 *
 * 旧实现把这些状态分散在 ToneClient 的十来个静态字段里（冷却、沉降、协议缓存、
 * 断音频是否成功过……），读写点遍布建链、上传、保活和收尾，很难看出谁会改到谁。
 * 现在按设备地址收拢成一个对象，只由写入引擎串行访问。
 *
 * 沉降期与冷却另外落盘一份：进程重启（含用户手动点「重启应用」）后内存全丢，
 * 若不恢复，用户一回来就建链，正好踩在耳机擦闪存的那二十几秒上——19:05 那次卡死就是这个形态。
 */
export class DeviceTimeline {
  private static timelines: Map<string, DeviceTimeline> = new Map<string, DeviceTimeline>();

  readonly address: string;
  /** 耳机收掉 SPP 后一段时间内会拒绝连接 */
  cooldownUntil: number = 0;
  /** 写完音效后耳机在擦闪存：这段时间不能开始新的传输 */
  settleUntil: number = 0;
  /** 上一条写入收完整包（耳机开始收尾）的时刻：间隔测试用 */
  lastFlashedAt: number = 0;
  /** 上一条活着的串口被主动关掉的时刻 */
  lastCloseAt: number = 0;
  /** 上一次主动断开音频是否成功：成功过才在建链前抢先断开 */
  releaseHint: boolean = true;
  /** 协议版本缓存：0 = 未探测 */
  protocol: number = 0;

  private constructor(address: string) {
    this.address = address;
  }

  static of(address: string): DeviceTimeline {
    const key: string = address.toUpperCase();
    const known: DeviceTimeline | undefined = DeviceTimeline.timelines.get(key);
    if (known !== undefined) {
      return known;
    }
    const created: DeviceTimeline = new DeviceTimeline(address);
    created.restore();
    DeviceTimeline.timelines.set(key, created);
    return created;
  }

  cooldownLeft(): number {
    const left: number = this.cooldownUntil - Date.now();
    return left > 0 ? left : 0;
  }

  settleLeft(): number {
    const left: number = this.settleUntil - Date.now();
    return left > 0 ? left : 0;
  }

  /** 传输中掉线：耳机要收尾十几秒，期间拒绝连接 */
  noteLinkDown(): void {
    this.cooldownUntil = Date.now() + MbbSpec.LINK_COOLDOWN_MS;
    this.persist();
  }

  /** 一段写入结束：开始沉降期 */
  noteFlashed(): void {
    this.lastFlashedAt = Date.now();
    this.settleUntil = this.lastFlashedAt + WriteSpec.postFlashGapMs();
    this.persist();
  }

  noteSocketClosed(): void {
    this.lastCloseAt = Date.now();
  }

  /**
   * 从磁盘恢复还没到期的沉降/冷却。
   *
   * 存的是绝对时间戳，但恢复时仍按上限夹一次：系统时间被回拨后，绝对差值可能是个天文数字，
   * 不夹住会让用户卡在一个永远走不完的倒计时上。
   */
  private restore(): void {
    const snap: TimelineSnapshot | null = SettingsService.loadTimeline(this.address);
    if (snap === null) {
      return;
    }
    const now: number = Date.now();
    const settleLeft: number = snap.settleUntil > now ?
      Math.min(snap.settleUntil - now, WriteSpec.postFlashGapMs()) : 0;
    const cooldownLeft: number = snap.cooldownUntil > now ?
      Math.min(snap.cooldownUntil - now, MbbSpec.LINK_COOLDOWN_MS) : 0;
    if (settleLeft <= 0 && cooldownLeft <= 0) {
      return;
    }
    this.settleUntil = settleLeft > 0 ? now + settleLeft : 0;
    this.cooldownUntil = cooldownLeft > 0 ? now + cooldownLeft : 0;
    // 只有真的擦过闪存才恢复「上次擦写时刻」：断链冷却（noteLinkDown）也会落盘，
    // 若一并赋值，GAP_TEST 的 sinceFlash 会把断链时刻当成擦写时刻，读间隔时会误判。
    if (settleLeft > 0) {
      this.lastFlashedAt = snap.savedAt;
    }
    Logger.info(MODULE, `TIMELINE_RESTORED settle=${settleLeft}ms cooldown=${cooldownLeft}ms ` +
      `savedAgo=${now - snap.savedAt}ms`);
  }

  private persist(): void {
    SettingsService.saveTimeline(this.address, this.settleUntil, this.cooldownUntil);
  }
}
