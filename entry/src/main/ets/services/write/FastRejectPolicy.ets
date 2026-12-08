/** 突发快速拒绝时的处理动作 */
export class BurstAction {
  static readonly CONTINUE: string = 'continue';
  static readonly BACKOFF: string = 'backoff';
  static readonly FAIL: string = 'fail';
}

/** 连续快拒失败的归因结局 */
export class FastRejectOutcome {
  static readonly TRANSIENT: string = 'transient';
  static readonly WEDGED: string = 'wedged';
}

/** 协议栈洁净度快照：无蓝牙 Kit 依赖，便于脱离真机做模型检测与单测 */
export class FastRejectContext {
  readonly hung: boolean;
  readonly pending: number;
  readonly openCount: number;
  readonly sawBusyTimeout: boolean;
  readonly wedgedPreviously: boolean;

  constructor(hung: boolean, pending: number, openCount: number, sawBusyTimeout: boolean, wedgedPreviously: boolean) {
    this.hung = hung;
    this.pending = pending;
    this.openCount = openCount;
    this.sawBusyTimeout = sawBusyTimeout;
    this.wedgedPreviously = wedgedPreviously;
  }
}

/**
 * 2900099 快拒退避与升级策略。
 *
 * 2026-12-07 实机多轮日志证实：在无 CONNECT_HUNG 挂起（open=[] pending=0）的情况下，
 * 连续 4 次 <150ms 返回 2900099 并不一定意味进程级永久卡死——有两轮在约 23~25 秒后
 * 不重启应用即自行恢复（LINK_UNWEDGED）。因此：
 * 1. 协议栈干净且剩余预算充足时，先在当前预算内退避等待一次再探测，避免 3.9 秒就早退。
 * 2. 首次干净快拒失败归为可重试的 TRANSIENT（对应 STALLED：给重试也保留重启）；
 *    只有存在挂起/遗留句柄/慢超时/既往卡死、或连续第 2 次仍快拒时才升级为 WEDGED。
 */
export class FastRejectPolicy {
  private cleanStreak: number = 0;
  private firstTransientAt: number = 0;

  streakCount(): number {
    return this.cleanStreak;
  }

  transientSince(): number {
    return this.firstTransientAt;
  }

  isCleanStack(ctx: FastRejectContext): boolean {
    return !ctx.hung && ctx.pending === 0 && ctx.openCount === 0 &&
      !ctx.sawBusyTimeout && !ctx.wedgedPreviously;
  }

  evaluateBurst(fastRejects: number, limit: number, backoffUsed: boolean, remainingBudgetMs: number,
    minBackoffBudgetMs: number, ctx: FastRejectContext): string {
    if (fastRejects < limit) {
      return BurstAction.CONTINUE;
    }
    if (!backoffUsed && remainingBudgetMs >= minBackoffBudgetMs && this.isCleanStack(ctx)) {
      return BurstAction.BACKOFF;
    }
    return BurstAction.FAIL;
  }

  recordFailure(ctx: FastRejectContext, now: number = Date.now()): string {
    if (!this.isCleanStack(ctx) || this.cleanStreak > 0) {
      return FastRejectOutcome.WEDGED;
    }
    this.cleanStreak = 1;
    if (this.firstTransientAt === 0) {
      this.firstTransientAt = now;
    }
    return FastRejectOutcome.TRANSIENT;
  }

  /** 建链成功：清零连续快拒计数；若此前有过暂时拒收则返回持续毫秒数（否则 -1） */
  recordSuccess(now: number = Date.now()): number {
    const elapsed: number = this.firstTransientAt > 0 ? Math.max(0, now - this.firstTransientAt) : -1;
    this.cleanStreak = 0;
    this.firstTransientAt = 0;
    return elapsed;
  }
}
