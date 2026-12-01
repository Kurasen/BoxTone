import { common } from '@kit.AbilityKit';
import { commentManager } from '@kit.AppGalleryKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from '../common/utils/Logger';
import { RatingState, SettingsService } from './SettingsService';

const MODULE: string = 'Rating';

const DAY_MS: number = 24 * 60 * 60 * 1000;
/** 至少成功写入几次：第一次刚写完，用户还没听到效果，没有说服力 */
const MIN_WRITES: number = 2;
/** 距首次成功写入至少几天（按满 72 小时计，非自然日）：刚装上就弹像在讨要评分 */
const MIN_DAYS: number = 3;
/** 串口卡死后多久内不打扰：刚被折腾过，当天别弹，隔天情绪就淡了（见 docs/rating.md 2.2） */
const FAIL_QUIET_MS: number = 24 * 60 * 60 * 1000;
/**
 * 两次请求的间隔由「上次结果」决定（华为官方博客建议的动态延后）：
 * 成功弹出 / 当前版本已评 / 次数上限 → 一个月后再问；
 * 一年内已评 → 一年后再问（对应官方「新版本 + 满一年」的硬限制）。
 */
const RETRY_AFTER_SUCCESS_MS: number = 30 * DAY_MS;
const RETRY_AFTER_YEAR_MS: number = 365 * DAY_MS;
/**
 * 临时故障（系统内部错误 / 服务请求失败 / 连不上应用市场）：多是网络或服务抖动，3 天后再试。
 * 未登录华为账号（1021500006）不算临时故障：评分记在系统华为账号下，没登录的用户通常长期不登录，仍按 30 天。
 */
const RETRY_AFTER_TRANSIENT_MS: number = 3 * DAY_MS;
const TRANSIENT_CODES: number[] = [1021500001, 1021500002, 1021500003];

interface CooldownPolicy {
  ms: number;
  tag: string;
}

/**
 * 应用评分。
 *
 * 只用系统弹窗（commentManager.showCommentDialog），不自绘「喜欢就给个好评」这类引导框：
 * 一是华为审核会把自绘的二段式评分引导判定为诱导评价，二是系统弹窗自带频次控制
 * （同版本已评、配额用完、一年内评过都会直接拒绝，见 1021500007/8/9）。
 *
 * 时机只放在「写入成功之后」——这是这类工具应用唯一的情绪高点；
 * 打开应用时弹、设置页弹，转化率都远不如刚写完那一下。
 */
export class RatingService {
  /** 进程内去重：同一次会话里即使多次触发也只尝试一次 */
  private static asking: boolean = false;

  /**
   * 写入成功后调用。所有条件都满足才会拉起系统评分弹窗。
   * 无论系统最终弹没弹，都会根据结果记下「下次可问时间」：
   * 成功 / 已评 / 次数上限 → 一个月后；一年内已评 → 一年后。
   *
   * 每个未通过的条件都会打一条日志：本地验证时看日志就知道卡在哪一步，
   * 线上也能据此判断"为什么这个用户从来没被请求过评分"。
   */
  public static async maybeAskAfterWrite(context: common.UIAbilityContext): Promise<void> {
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

    RatingService.asking = true;
    Logger.dev(MODULE, `条件满足（写入 ${state.writeCount} 次 / 使用 ${RatingService.daysOf(now - state.firstUseAt)} 天），拉起系统评分弹窗`);
    try {
      await commentManager.showCommentDialog(context);
      Logger.dev(MODULE, '已拉起系统评分弹窗');
      // 成功弹出：一个月后再问
      SettingsService.setNextRatingAskAt(now + RETRY_AFTER_SUCCESS_MS);
    } catch (error) {
      const err: BusinessError = error as BusinessError;
      const code: number = err !== undefined && err !== null && err.code !== undefined ? err.code : 0;
      const message: string = err !== undefined && err !== null && err.message !== undefined ? err.message : '';
      const policy: CooldownPolicy = RatingService.cooldownPolicy(code);
      SettingsService.setNextRatingAskAt(now + policy.ms);
      Logger.dev(MODULE, `评分弹窗未展示 code=${code}（${policy.tag}）${message}，延后 ${policy.ms / DAY_MS} 天`);
    }
  }

  /** 根据系统评分弹窗返回码决定下次可再问的冷却时长（毫秒） */
  public static cooldownFor(code: number): number {
    return RatingService.cooldownPolicy(code).ms;
  }

  /** 冷却时长与日志标签共用同一张错误码映射，避免后续只改一处导致不一致 */
  private static cooldownPolicy(code: number): CooldownPolicy {
    if (code === 1021500009) {
      // 一年内已评：按官方硬限制一年后再问
      return { ms: RETRY_AFTER_YEAR_MS, tag: '一年内已评' };
    }
    if (code === 1021500007 || code === 1021500008) {
      return { ms: RETRY_AFTER_SUCCESS_MS, tag: '本版本已评或次数上限' };
    }
    if (TRANSIENT_CODES.indexOf(code) >= 0) {
      // 临时故障：3 天后再给一次机会
      return { ms: RETRY_AFTER_TRANSIENT_MS, tag: '临时故障' };
    }
    // 未登录华为账号（006）或其他错误：重试意义不大，按一个月冷却
    return {
      ms: RETRY_AFTER_SUCCESS_MS,
      tag: code === 1021500006 ? '未登录华为账号' : '其他错误'
    };
  }

  /** 校验四个前置条件：全部满足返回 null，否则返回首个未通过原因（生产与单测共用同一入口） */
  public static skipReason(state: RatingState, now: number): string | null {
    // 1) 还没到下次可问时间：冷却时长由上次结果决定（成功/已评→30天，一年内已评→365天）
    if (state.nextAskAt > 0 && now < state.nextAskAt) {
      return `跳过：距下次可问还有 ${RatingService.daysOf(state.nextAskAt - now)} 天`;
    }
    // 2) 成功写入次数不够
    if (state.writeCount < MIN_WRITES) {
      return `跳过：成功写入 ${state.writeCount}/${MIN_WRITES} 次`;
    }
    // 3) 用得太短（满 72 小时）
    if (state.firstUseAt === 0 || now - state.firstUseAt < MIN_DAYS * DAY_MS) {
      const used: string = state.firstUseAt === 0 ? '0' : RatingService.daysOf(now - state.firstUseAt);
      return `跳过：已使用 ${used} 天，需满 ${MIN_DAYS} 天`;
    }
    // 4) 最近一次串口卡死（要重启才能恢复的那种）
    if (state.lastFailAt > 0 && now - state.lastFailAt < FAIL_QUIET_MS) {
      return `跳过：${RatingService.hoursOf(now - state.lastFailAt)} 小时前串口卡死过，` +
        `需静默 ${FAIL_QUIET_MS / (60 * 60 * 1000)} 小时`;
    }
    return null;
  }

  /** 毫秒差换成天数，日志里可读一些（保留一位小数） */
  private static daysOf(ms: number): string {
    return (ms / DAY_MS).toFixed(1);
  }

  /** 毫秒差换成小时，静默窗口只有 24 小时，按天显示会全是 0.x */
  private static hoursOf(ms: number): string {
    return (ms / (60 * 60 * 1000)).toFixed(1);
  }

  /**
   * 仅供本地验证：把四个前置条件模拟成「刚好满足」，完整走一遍正式判断流程，
   * 结束后把真实计数原样恢复——测多少次都不会污染用户的真实数据。
   *
   * 入口藏在「我的」页连点版本号 3 次，且只在 debug 构建响应。
   */
  public static async simulateSatisfied(context: common.UIAbilityContext): Promise<void> {
    const backup: RatingState = SettingsService.snapshotRating();
    SettingsService.seedRatingSatisfied();
    RatingService.asking = false;
    Logger.dev(MODULE, '测试：已模拟为「写入 2 次 / 72 小时前开始使用 / 无失败 / 从未请求」');
    try {
      await RatingService.maybeAskAfterWrite(context);
    } finally {
      SettingsService.restoreRating(backup);
      RatingService.asking = false;
      Logger.dev(MODULE, '测试：真实计数已恢复');
    }
  }
}
