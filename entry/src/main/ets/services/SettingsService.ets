import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppStorageKey } from '../common/constants/AppConstants';
import { Logger } from '../common/utils/Logger';
import { ToneErrorReason } from './bluetooth/ToneTypes';

const MODULE: string = 'Settings';

/**
 * 外观模式默认值：2 = 跟随系统。
 * 与 ThemeService.ThemeMode.SYSTEM 对应，这里写数字是为了避免 ThemeService ↔ SettingsService 循环依赖。
 */
const THEME_MODE_DEFAULT: number = 2;

export interface AppSettings {
  /** 新建音效的默认时长（毫秒） */
  defaultDurationMs: number;
  /** 默认增益 dB */
  defaultGainDb: number;
  /** 是否默认归一化 */
  autoNormalize: boolean;
}

/** 评分相关计数的快照：测试入口改完这些值之后要原样还回去 */
export interface RatingState {
  writeCount: number;
  firstUseAt: number;
  lastFailAt: number;
  nextAskAt: number;
  askCount: number;
}

/** 一台耳机的沉降/冷却快照：绝对时间戳，`savedAt` 只用于日志与诊断 */
export interface TimelineSnapshot {
  settleUntil: number;
  cooldownUntil: number;
  savedAt: number;
}

/**
 * 轻量设置存储（Preferences）
 */
export class SettingsService {
  private static store: preferences.Preferences | undefined = undefined;
  private static current: AppSettings = { defaultDurationMs: 2000, defaultGainDb: 0, autoNormalize: true };

  /** 在 EntryAbility.onCreate 最早调用（早于 ThemeService）；本地 Preferences，不涉及个人信息，可在隐私同意前加载 */
  public static init(context: common.UIAbilityContext): void {
    if (SettingsService.store !== undefined) {
      return;
    }
    const options: preferences.Options = { name: AppStorageKey.PREFS_NAME };
    try {
      SettingsService.store = preferences.getPreferencesSync(context, options);
      SettingsService.current = SettingsService.read();
      Logger.info(MODULE, `设置已加载 时长=${SettingsService.current.defaultDurationMs}ms`);
    } catch (error) {
      Logger.exception(MODULE, '读取设置失败', error as BusinessError);
    }
  }

  private static read(): AppSettings {
    const store: preferences.Preferences | undefined = SettingsService.store;
    const settings: AppSettings = { defaultDurationMs: 2000, defaultGainDb: 0, autoNormalize: true };
    if (store === undefined) {
      return settings;
    }
    settings.defaultDurationMs = store.getSync(AppStorageKey.KEY_DEFAULT_DURATION, 2000) as number;
    settings.defaultGainDb = store.getSync(AppStorageKey.KEY_DEFAULT_GAIN, 0) as number;
    settings.autoNormalize = store.getSync(AppStorageKey.KEY_AUTO_NORMALIZE, true) as boolean;
    return settings;
  }

  public static get(): AppSettings {
    return SettingsService.current;
  }

  public static setDefaultDuration(ms: number): void {
    SettingsService.current.defaultDurationMs = ms;
    SettingsService.put(AppStorageKey.KEY_DEFAULT_DURATION, ms);
  }

  public static setDefaultGain(db: number): void {
    SettingsService.current.defaultGainDb = db;
    SettingsService.put(AppStorageKey.KEY_DEFAULT_GAIN, db);
  }

  public static setAutoNormalize(enabled: boolean): void {
    SettingsService.current.autoNormalize = enabled;
    SettingsService.put(AppStorageKey.KEY_AUTO_NORMALIZE, enabled);
  }

  /**
   * 外观模式：0 深色 / 1 浅色 / 2 跟随系统。
   * 默认跟随系统：首次打开时按用户设备的深浅色显示，不做强制深色。
   */
  public static getThemeMode(): number {
    const store: preferences.Preferences | undefined = SettingsService.store;
    if (store === undefined) {
      return THEME_MODE_DEFAULT;
    }
    return store.getSync(AppStorageKey.KEY_THEME_MODE, THEME_MODE_DEFAULT) as number;
  }

  public static setThemeMode(mode: number): void {
    SettingsService.put(AppStorageKey.KEY_THEME_MODE, mode);
  }

  /**
   * 盒内当前音效。
   *
   * 协议没有读取「槽位里是哪条音效」的接口，只能记住本应用最近一次确认写入成功的那条。
   * 恢复默认、切换内置音效、写入失败时都会清空，避免界面标着一条其实已经不在盒里的音效。
   */
  public static getLastWrittenTone(): string {
    const store: preferences.Preferences | undefined = SettingsService.store;
    if (store === undefined) {
      return '';
    }
    const value: string = store.getSync(AppStorageKey.KEY_LAST_WRITTEN_TONE, '') as string;
    return value !== undefined && value !== null ? value : '';
  }

  public static setLastWrittenTone(toneId: string): void {
    SettingsService.put(AppStorageKey.KEY_LAST_WRITTEN_TONE, toneId);
  }

  /** 调试：写后间隔覆盖（毫秒），0 = 默认 */
  public static getDebugFlashGapMs(): number {
    return SettingsService.getNumber(AppStorageKey.KEY_DEBUG_FLASH_GAP, 0);
  }

  public static setDebugFlashGapMs(ms: number): void {
    SettingsService.put(AppStorageKey.KEY_DEBUG_FLASH_GAP, ms);
  }

  /** 设置存储是否已就绪：依赖「只做一次」判断的功能（如评分）必须等它 */
  public static isReady(): boolean {
    return SettingsService.store !== undefined;
  }

  // ---- 每台耳机的沉降/冷却（重启后仍要生效）----

  /**
   * 落盘一台耳机的沉降/冷却。
   *
   * 存绝对时间戳而不是剩余毫秒：剩余量必须配一个采样时刻，否则恢复时用哪个时间点去扣很容易搞错，
   * 一扣多就会提前放行、正好撞上耳机擦闪存。
   * 用 `|` 拼字符串而不是 JSON：只有一个固定形状，解析失败也不会抛。
   */
  public static saveTimeline(address: string, settleUntil: number, cooldownUntil: number): void {
    if (address.length === 0) {
      return;
    }
    SettingsService.put(`${AppStorageKey.KEY_TIMELINE_PREFIX}${address.toUpperCase()}`,
      `${Math.floor(settleUntil)}|${Math.floor(cooldownUntil)}|${Date.now()}`);
  }

  /** 读回快照；没有、或格式不对时返回 null（不抛错，恢复失败就当没写过） */
  public static loadTimeline(address: string): TimelineSnapshot | null {
    if (address.length === 0) {
      return null;
    }
    const raw: string = SettingsService.getString(
      `${AppStorageKey.KEY_TIMELINE_PREFIX}${address.toUpperCase()}`, '');
    if (raw.length === 0) {
      return null;
    }
    const parts: string[] = raw.split('|');
    if (parts.length !== 3) {
      return null;
    }
    const settleUntil: number = Number.parseInt(parts[0], 10);
    const cooldownUntil: number = Number.parseInt(parts[1], 10);
    const savedAt: number = Number.parseInt(parts[2], 10);
    if (Number.isNaN(settleUntil) || Number.isNaN(cooldownUntil) || Number.isNaN(savedAt)) {
      return null;
    }
    const snapshot: TimelineSnapshot = { settleUntil: settleUntil, cooldownUntil: cooldownUntil, savedAt: savedAt };
    return snapshot;
  }

  // ---- 应用评分的判断依据 ----
  /** 成功写入一次：累加计数，首次成功时记下「开始使用」的时间 */
  public static recordWriteSuccess(): void {
    const count: number = SettingsService.getNumber(AppStorageKey.KEY_WRITE_SUCCESS_COUNT, 0) + 1;
    SettingsService.put(AppStorageKey.KEY_WRITE_SUCCESS_COUNT, count);
    if (SettingsService.getNumber(AppStorageKey.KEY_FIRST_USE_AT, 0) === 0) {
      SettingsService.put(AppStorageKey.KEY_FIRST_USE_AT, Date.now());
    }
  }

  /**
   * 写入失败：只有「串口卡死」这类要用户重启应用才能恢复的失败才记时间。
   *
   * 不对所有失败统一静默：合盖（109017）、耳机没连、回执超时多数是环境或操作问题，
   * 用户自己知道原因，不会因此给差评；而「每次失败都重置窗口」会让用得最勤的用户永远弹不出来
   * （原因见 docs/rating.md 第 2.2 节）。
   */
  public static recordWriteFailure(reason: string): void {
    if (reason !== ToneErrorReason.WEDGED && reason !== ToneErrorReason.STALLED) {
      return;
    }
    SettingsService.put(AppStorageKey.KEY_LAST_WRITE_FAIL_AT, Date.now());
  }

  public static getWriteSuccessCount(): number {
    return SettingsService.getNumber(AppStorageKey.KEY_WRITE_SUCCESS_COUNT, 0);
  }

  public static getFirstUseAt(): number {
    return SettingsService.getNumber(AppStorageKey.KEY_FIRST_USE_AT, 0);
  }

  public static getLastWriteFailureAt(): number {
    return SettingsService.getNumber(AppStorageKey.KEY_LAST_WRITE_FAIL_AT, 0);
  }

  /** 「下次最早可再问」的时间戳：0 表示从未请求过 */
  public static getNextRatingAskAt(): number {
    return SettingsService.getNumber(AppStorageKey.KEY_RATING_NEXT_ASK_AT, 0);
  }

  /**
   * 记下「下次最早可再问」的时间戳（由上次弹窗结果决定冷却时长）。
   */
  public static setNextRatingAskAt(nextAskAt: number): void {
    SettingsService.put(AppStorageKey.KEY_RATING_NEXT_ASK_AT, nextAskAt);
  }

  /** 历史成功拉起系统评分弹窗的次数 */
  public static getRatingAskCount(): number {
    return SettingsService.getNumber(AppStorageKey.KEY_RATING_ASK_COUNT, 0);
  }

  /** 弹窗成功展示后同时更新冷却时间与累计展示次数 */
  public static recordRatingShown(nextAskAt: number): void {
    const count: number = SettingsService.getRatingAskCount() + 1;
    SettingsService.put(AppStorageKey.KEY_RATING_ASK_COUNT, count);
    SettingsService.put(AppStorageKey.KEY_RATING_NEXT_ASK_AT, nextAskAt);
  }

  public static snapshotRating(): RatingState {
    const state: RatingState = {
      writeCount: SettingsService.getWriteSuccessCount(),
      firstUseAt: SettingsService.getFirstUseAt(),
      lastFailAt: SettingsService.getLastWriteFailureAt(),
      nextAskAt: SettingsService.getNextRatingAskAt(),
      askCount: SettingsService.getRatingAskCount()
    };
    return state;
  }

  public static restoreRating(state: RatingState): void {
    SettingsService.put(AppStorageKey.KEY_WRITE_SUCCESS_COUNT, state.writeCount);
    SettingsService.put(AppStorageKey.KEY_FIRST_USE_AT, state.firstUseAt);
    SettingsService.put(AppStorageKey.KEY_LAST_WRITE_FAIL_AT, state.lastFailAt);
    SettingsService.put(AppStorageKey.KEY_RATING_NEXT_ASK_AT, state.nextAskAt);
    SettingsService.put(AppStorageKey.KEY_RATING_ASK_COUNT, state.askCount);
  }

  /**
   * 仅供测试：把评分的前置条件一次性置为「刚好满足」。
   * 成功写入 1 次、2 小时前首次使用、没有失败记录、从未请求过。
   */
  public static seedRatingSatisfied(): void {
    const twoHoursAgo: number = Date.now() - 2 * 60 * 60 * 1000;
    SettingsService.put(AppStorageKey.KEY_WRITE_SUCCESS_COUNT, 1);
    SettingsService.put(AppStorageKey.KEY_FIRST_USE_AT, twoHoursAgo);
    SettingsService.put(AppStorageKey.KEY_LAST_WRITE_FAIL_AT, 0);
    SettingsService.put(AppStorageKey.KEY_RATING_NEXT_ASK_AT, 0);
    SettingsService.put(AppStorageKey.KEY_RATING_ASK_COUNT, 0);
  }

  private static getNumber(key: string, fallback: number): number {
    const store: preferences.Preferences | undefined = SettingsService.store;
    if (store === undefined) {
      return fallback;
    }
    return store.getSync(key, fallback) as number;
  }

  private static getString(key: string, fallback: string): string {
    const store: preferences.Preferences | undefined = SettingsService.store;
    if (store === undefined) {
      return fallback;
    }
    return store.getSync(key, fallback) as string;
  }

  private static put(key: string, value: number | boolean | string): void {
    const store: preferences.Preferences | undefined = SettingsService.store;
    if (store === undefined) {
      return;
    }
    try {
      store.putSync(key, value);
      // 同步刷盘：flush() 返回 Promise，原来既没 await 也没 catch，等于挂着一个未处理的 rejection；
      // 而第三批的「点击→落盘→restartApp」是紧接着执行的（不走 onDestroy），异步刷盘可能来不及。
      // flushSync 从 API 14 起提供，本工程兼容 23，可以直接用。
      store.flushSync();
    } catch (error) {
      Logger.exception(MODULE, `写入设置 ${key} 失败`, error as BusinessError);
    }
  }
}
