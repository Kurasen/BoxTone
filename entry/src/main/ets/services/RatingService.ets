import { common } from '@kit.AbilityKit';
import { commentManager } from '@kit.AppGalleryKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from '../common/utils/Logger';
import { RatingState, SettingsService } from './SettingsService';

const MODULE: string = 'Rating';

const HOUR_MS: number = 60 * 60 * 1000;
const DAY_MS: number = 24 * HOUR_MS;
/** 至少成功自定义/切换几次：盒音工坊属低频工具，多数满意用户只写 1 次，不能强等第 2 次或 72 小时 */
const MIN_WRITES: number = 1;
/** 串口卡死后多久内不打扰：刚被折腾过，当天别弹，隔天情绪就淡了（见 docs/rating.md 2.2） */
const FAIL_QUIET_MS: number = 24 * HOUR_MS;
/** 回访辅助入口（生成/导出音效、切页签）需距首次成功使用至少 1 小时，避免刚写完又在辅助动作上打扰 */
const ENGAGE_MIN_AGE_MS: number = 1 * HOUR_MS;
/**
 * 弹窗成功展示后的阶梯冷却（华为 showCommentDialog 无论用户提交还是取消都会正常 resolve）：
 * - 首次弹出 → 3 天后再可问（用户刚写完可能还没合盖试听就先点了取消，后续回访给一次补问机会；
 *   若用户当时已提交评分，下次调用会由市场静默返回 1021500007 / 1021500009，用户无感知）
 * - 第 2 次及以上 → 30 天后再问（尊重多次忽略的选择，同时避免触及系统配额 1021500008）
 */
const RETRY_AFTER_FIRST_SHOW_MS: number = 3 * DAY_MS;
const RETRY_AFTER_REPEAT_SHOW_MS: number = 30 * DAY_MS;
const RETRY_AFTER_QUOTA_MS: number = 30 * DAY_MS;
const RETRY_AFTER_YEAR_MS: number = 365 * DAY_MS;
/** 临时故障（系统内部错误 / 服务请求失败 / 连不上应用市场）：网络抖动次日即可再试 */
const RETRY_AFTER_TRANSIENT_MS: number = 1 * DAY_MS;
/** 未登录华为账号（1021500006）：新机或临时退登可能几天内重登，7 天后再试 */
const RETRY_AFTER_NO_ACCOUNT_MS: number = 7 * DAY_MS;
const RETRY_AFTER_OTHER_MS: number = 14 * DAY_MS;
const TRANSIENT_CODES: number[] = [1021500001, 1021500002, 1021500003];

export interface CooldownPolicy {
  ms: number;
  tag: string;
}

/**
 * 应用评分。
 *
 * 只用系统弹窗（commentManager.showCommentDialog），不自绘「喜欢就给个好评」这类二段式引导框：
 * 一是华为审核会把自绘分流引导判定为诱导评价，二是系统弹窗自带频次控制
 * （同版本已评、配额用完、一年内评过都会直接拒绝，见 1021500007/8/9）。
 *
 * 面向低频工具应用的触发策略：
 * 1. 写入/切换内置音效成功关闭弹窗时即可触发（1 次成功即可，不设 72 小时安装/使用天数门槛）；
 * 2. 若已是成功写入过的老用户/回访用户，在生成、导出或切换主标签页时也会补触发一次（不冷启动硬弹）；
 * 3. 个人中心「我的」提供直接可见的评分入口，优先拉起原生弹窗，失败时兜底跳转应用市场详情页。
 */
export class RatingService {
  /** 进程内去重：同一次会话里即使多次触发也只自动尝试一次 */
  private static asking: boolean = false;

  /**
   * 写入/切换音效成功弹窗关闭后调用。
   * 仅在未收到盒端确认（unconfirmed）且为首次写入时跳过本次即刻弹窗，等二次写入或后续回访再问。
   */
  public static async maybeAskAfterWrite(context: common.UIAbilityContext,
    confirmed: boolean = true): Promise<void> {
    if (RatingService.asking) {
      Logger.dev(MODULE, '跳过：本次会话已经尝试过');
      return;
    }
    if (!SettingsService.isReady()) {
      Logger.dev(MODULE, '跳过：设置尚未加载完成');
      return;
    }
    const now: number = Date.now();
    const state: RatingState = SettingsService.snapshotRating();
    const skip: string | null = RatingService.skipReason(state, now);
    if (skip !== null) {
      Logger.dev(MODULE, skip);
      return;
    }
    if (!confirmed && state.writeCount < 2) {
      Logger.dev(MODULE, '跳过：首次写入未收到盒端明确回执，留待复写或回访时再请求');
      return;
    }
    RatingService.asking = true;
    Logger.dev(MODULE, `条件满足（写入 ${state.writeCount} 次 / 历史弹出 ${state.askCount} 次），拉起系统评分弹窗`);
    await RatingService.presentDialog(context, state, now);
  }

  /**
   * 写入弹窗被点「完成」或侧滑返回关闭时的统一入口，避免 WritePanel 与 Index 各自判断遗漏。
   */
  public static maybeAskOnPanelClose(context: common.UIAbilityContext, phase: string, kind: string,
    confirmed: boolean): void {
    if (phase !== 'done' || (kind !== 'tone' && kind !== 'builtin')) {
      return;
    }
    RatingService.maybeAskAfterWrite(context, confirmed).catch((error: BusinessError) => {
      Logger.exception(MODULE, '触发应用评分异常', error);
    });
  }

  /**
   * 回访与非写入高价值时刻（生成/导出音效、切换主标签页）触发：
   * 覆盖升级到新版的老用户、以及首次写完立即退出未再发起蓝牙写入的低频用户。
   */
  public static async maybeAskOnEngage(context: common.UIAbilityContext): Promise<void> {
    if (RatingService.asking || !SettingsService.isReady()) {
      return;
    }
    const now: number = Date.now();
    const state: RatingState = SettingsService.snapshotRating();
    const skip: string | null = RatingService.engageSkipReason(state, now);
    if (skip !== null) {
      Logger.dev(MODULE, skip);
      return;
    }
    RatingService.asking = true;
    Logger.dev(MODULE, `回访/交互条件满足（写入 ${state.writeCount} 次 / 已使用 ` +
      `${RatingService.hoursOf(now - state.firstUseAt)} 小时），拉起系统评分弹窗`);
    await RatingService.presentDialog(context, state, now);
  }

  /**
   * 用户主动点击「给我们评分」：不受前置条件与会话去重限制，
   * 优先拉起原生应用内评分弹窗，不可用/已评过时返回 false 由调用方跳转应用市场。
   */
  public static async requestManual(context: common.UIAbilityContext): Promise<boolean> {
    RatingService.asking = true;
    const now: number = Date.now();
    const state: RatingState = SettingsService.snapshotRating();
    return RatingService.presentDialog(context, state, now);
  }

  private static async presentDialog(context: common.UIAbilityContext, state: RatingState,
    now: number): Promise<boolean> {
    try {
      await commentManager.showCommentDialog(context);
      const cooldownMs: number = RatingService.shownCooldownMs(state.askCount);
      SettingsService.recordRatingShown(now + cooldownMs);
      Logger.dev(MODULE, `已拉起系统评分弹窗（第 ${state.askCount + 1} 次），延后 ${cooldownMs / DAY_MS} 天`);
      return true;
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      const code: number = err !== undefined && err !== null && err.code !== undefined ? err.code : 0;
      const message: string = err !== undefined && err !== null && err.message !== undefined ? err.message : '';
      const policy: CooldownPolicy = RatingService.cooldownPolicy(code);
      SettingsService.setNextRatingAskAt(now + policy.ms);
      Logger.dev(MODULE, `评分弹窗未展示 code=${code}（${policy.tag}）${message}，延后 ${policy.ms / DAY_MS} 天`);
      return false;
    }
  }

  /** 弹窗正常展示后的阶梯冷却：首次展示后给 3 天补问窗口，第 2 次及以上退回 30 天 */
  public static shownCooldownMs(prevAskCount: number): number {
    return prevAskCount <= 0 ? RETRY_AFTER_FIRST_SHOW_MS : RETRY_AFTER_REPEAT_SHOW_MS;
  }

  /** 冷却时长与日志标签共用同一张错误码映射（生产与单测共用同一入口） */
  public static cooldownPolicy(code: number): CooldownPolicy {
    if (code === 1021500009) {
      return { ms: RETRY_AFTER_YEAR_MS, tag: '一年内已评' };
    }
    if (code === 1021500007 || code === 1021500008) {
      return { ms: RETRY_AFTER_QUOTA_MS, tag: '本版本已评或次数上限' };
    }
    if (TRANSIENT_CODES.indexOf(code) >= 0) {
      return { ms: RETRY_AFTER_TRANSIENT_MS, tag: '临时故障' };
    }
    if (code === 1021500006) {
      return { ms: RETRY_AFTER_NO_ACCOUNT_MS, tag: '未登录华为账号' };
    }
    return { ms: RETRY_AFTER_OTHER_MS, tag: '其他错误' };
  }

  /** 校验核心前置条件（写入后触发）：全部满足返回 null，否则返回首个未通过原因 */
  public static skipReason(state: RatingState, now: number): string | null {
    // 1) 还没到下次可问时间
    if (state.nextAskAt > 0 && now < state.nextAskAt) {
      return `跳过：距下次可问还有 ${RatingService.daysOf(state.nextAskAt - now)} 天`;
    }
    // 2) 尚未有成功写入/切换音效的体验
    if (state.writeCount < MIN_WRITES) {
      return `跳过：成功写入 ${state.writeCount}/${MIN_WRITES} 次`;
    }
    // 3) 最近一次串口卡死（要重启才能恢复的那种）
    if (state.lastFailAt > 0 && now - state.lastFailAt < FAIL_QUIET_MS) {
      return `跳过：${RatingService.hoursOf(now - state.lastFailAt)} 小时前串口卡死过，` +
        `需静默 ${FAIL_QUIET_MS / HOUR_MS} 小时`;
    }
    return null;
  }

  /** 回访/非写入辅助入口校验：在核心条件之外，要求距首次成功使用至少 1 小时 */
  public static engageSkipReason(state: RatingState, now: number): string | null {
    const base: string | null = RatingService.skipReason(state, now);
    if (base !== null) {
      return base;
    }
    if (state.firstUseAt <= 0 || now - state.firstUseAt < ENGAGE_MIN_AGE_MS) {
      const usedHours: string = state.firstUseAt <= 0 ? '0.0' : RatingService.hoursOf(now - state.firstUseAt);
      return `跳过：距首次成功使用仅 ${usedHours} 小时，需满 ${ENGAGE_MIN_AGE_MS / HOUR_MS} 小时后再由辅助入口提示`;
    }
    return null;
  }

  /** 毫秒差换成天数，日志里可读一些（保留一位小数） */
  private static daysOf(ms: number): string {
    return (ms / DAY_MS).toFixed(1);
  }

  /** 毫秒差换成小时，静默窗口和回访延迟按小时展示更直观 */
  private static hoursOf(ms: number): string {
    return (ms / HOUR_MS).toFixed(1);
  }

  /**
   * 仅供本地验证：把前置条件模拟成「刚好满足」，完整走一遍正式判断流程，
   * 结束后把真实计数原样恢复——测多少次都不会污染用户的真实数据。
   *
   * 入口藏在「我的」页连点版本号 3 次，且只在 debug 构建响应。
   */
  public static async simulateSatisfied(context: common.UIAbilityContext): Promise<void> {
    const backup: RatingState = SettingsService.snapshotRating();
    SettingsService.seedRatingSatisfied();
    RatingService.asking = false;
    Logger.dev(MODULE, '测试：已模拟为「写入 1 次 / 2 小时前开始使用 / 无失败 / 从未请求」');
    try {
      await RatingService.maybeAskAfterWrite(context, true);
    } finally {
      SettingsService.restoreRating(backup);
      RatingService.asking = false;
      Logger.dev(MODULE, '测试：真实计数已恢复');
    }
  }
}
