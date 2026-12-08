# 应用评分（commentManager）

> 代码：`services/RatingService.ets`、`services/SettingsService.ets`（`recordWriteSuccess` /
> `recordWriteFailure` / `recordRatingShown` / `setNextRatingAskAt`）、`components/WritePanel.ets`、
> `pages/Index.ets`、`pages/main/TonePage.ets`、`pages/settings/ProfilePage.ets`
> 接口：`@kit.AppGalleryKit` 的 `commentManager.showCommentDialog(context)`，`@since 6.0.0(20)`

---

## 1. 设计背景：低频工具应用不能套用高留存留存门槛

盒音工坊属于「配置型低频工具」：绝大多数满意用户在安装当天写好 1 条喜欢的开盒音后，很长时间都不会再打开应用。

2026-12-07 之前的规则同时要求「成功写入 ≥ 2 次 + 首次写入满 72 小时 + 仅在自定义写入点击完成时触发 + 弹出一次后冷却 30 天」，导致：
- 仅写 1 次就满意离开的用户永远被拦截；
- 当天连续尝试多次的用户卡在 72 小时门槛，之后不再写入就再无机会；
- 升级新版的老用户或只切换内置音效、生成/导出音效、切换标签页的回访用户完全触达不到。

现行策略保持**只用系统弹窗、不自绘二段式诱导框**的审核红线，同时把前置规则与触发路径对齐低频工具的真实使用节奏。

---

## 2. 触发时机（3 类）

| 入口 | 代码位置 | 说明 |
|:--|:--|:--|
| 写入/切换内置音效完成 | `WritePanel.finishDone()` / `Index.onBackPress()` → `RatingService.maybeAskOnPanelClose()` | 涵盖自定义写入（`TONE`）与内置音效切换（`BUILTIN`），不含「恢复默认（`RESTORE`）」。首次写入若未收到盒端明确回执（`write.successUnconfirmed`）跳过当次即刻弹窗，留待二次写入或后续回访再问 |
| 回访/非写入高价值交互 | `TonePage.generateAndSave()` / `generateAndExport()`、`Index` 标签页切换 → `RatingService.maybeAskOnEngage()` | 不在冷启动时硬弹；当已有成功写入记录（`writeCount >= 1`）且距首次成功满 1 小时后，在保存、导出或切页签时补触发一次（覆盖升级新版的老用户与首次写完即离开的用户） |
| 主动评分入口 | `ProfilePage`「关于」卡片首行 & 「关于盒音工坊」半模态 → `RatingService.requestManual()` | 不受前置条件与会话去重限制，优先直接拉起原生 `commentManager.showCommentDialog`，若被系统配额/未登录/侧载等原因拒绝，自动兜底打开应用市场详情页 |

进程内通过 `RatingService.asking` 去重：同一会话内自动弹窗最多尝试一次。

---

## 3. 前置条件

### 3.1 写入后触发（`skipReason`：三条均满足）

| # | 条件 | 常量 | 依据字段 |
|--:|:--|:--|:--|
| 1 | 已到下次可问时间 | 由上次结果决定，见第 4 节 | `rating_asked_at` |
| 2 | 成功写入/切换内置音效 ≥ 1 次 | `MIN_WRITES = 1` | `write_success_count` |
| 3 | 距最近一次**串口卡死** ≥ 24 小时 | `FAIL_QUIET_MS = 24h` | `last_write_fail_at` |

### 3.2 回访辅助触发（`engageSkipReason`）

在满足 `skipReason` 的基础上，额外要求 `first_use_at` 距今 ≥ **1 小时**（`ENGAGE_MIN_AGE_MS = 1h`），防止首次遇到未确认写入的用户几分钟内切标签页就误弹。

任一条不满足都会打一条 `Logger.dev`，release 包不输出。

### 3.3 为什么只对「串口卡死」静默 24 小时

只有 `ToneErrorReason.WEDGED` / `STALLED`（需要重启或重试的串口卡死，且排除 `RESTORE` 与前置拦截 `BLOCKED`）才写 `last_write_fail_at`，窗口为 24 小时：防的是「刚被卡死折腾完立刻弹评分」，避免即时情绪影响评分质量；合盖（109017）、耳机未连等操作问题不再误伤活跃用户。

---

## 4. 冷却与系统配额

`commentManager.showCommentDialog` 无论用户提交评价还是直接取消，Promise 都会正常 resolve；提交过的账号在后续调用时会由市场静默拒绝（`1021500007` / `1021500009`），**不会对用户产生可见打扰**。

| 结果 | 下次可问 | 说明 |
|:--|:--|:--|
| 第 1 次成功弹出（`askCount === 0`） | 3 天后 | 若用户还没来得及合盖试听就先点了取消，后续回访给一次补问机会 |
| 第 2 次及以上成功弹出（`askCount >= 1`） | 30 天后 | `RETRY_AFTER_REPEAT_SHOW_MS`，避免反复打扰并保护系统配额 `1021500008` |
| `1021500007` 本版本已评 | 30 天后 | 换版本后市场侧重新有配额（仍受一年限制约束） |
| `1021500008` 次数上限 | 30 天后 | 系统按周期重置 |
| `1021500009` 一年内已评 | 365 天后 | 官方硬限制 |
| `1021500001/2/3` 系统错误、服务失败、连不上市场 | 1 天后 | 多为网络或服务抖动，次日即可再试 |
| `1021500006` 未登录华为账号 | 7 天后 | 避免新机未登录期间长期锁死 |
| 其余错误 | 14 天后 | 保守兜底 |

配额按**华为账号**算，不按设备：同一账号在别的机器上评过，这台也会被拒。

---

## 5. 上架与审核说明

- **不自绘二段式引导框**（「喜欢→五星 / 不喜欢→反馈」会被华为应用市场判为诱导评价）；只直接调用系统 `commentManager.showCommentDialog`。「我的」页入口文案也使用中性的「给我们评分」，避免「五星好评」等强引导措辞触发审核风险。
- 侧载包 / 云调试设备上弹窗可能不出现，属于预期；手动入口在失败时自动回退打开 `APP_GALLERY_URL`。

---

## 6. 调试

正式包完全不响应，测试入口不会漏到线上（`ProfilePage.ets` 判断 `AppEnv.isDebug()`）。

```
debug 包 → 我的 → 连点版本号 3 次 → 调试菜单 → 测试应用评分
```

`RatingService.simulateSatisfied()` 会把条件临时置成「写入 1 次 / 2 小时前开始使用 / 无卡死 / 从未请求 / 弹出 0 次」，走完整正式判断，结束后用 `snapshotRating()` / `restoreRating()` 原样恢复，不污染真实数据。

---

## 7. 本地字段

| Preferences key | 写入时机 | 用途 |
|:--|:--|:--|
| `write_success_count` | 写入或切换内置音效成功 +1 | 条件 2 |
| `first_use_at` | 第一次写入/切换成功（仅一次） | 辅助触发 1 小时起算点 |
| `last_write_fail_at` | 串口卡死时（WEDGED/STALLED） | 条件 3（24h 静默） |
| `rating_asked_at` | 每次请求后（含失败），写入下次可问时间戳 | 条件 1（历史键名） |
| `rating_ask_count` | 每次成功拉起系统弹窗 +1 | 阶梯冷却（首次 3 天 / 后续 30 天） |

**不进备份**：`.boxtone` 只备份音效与清单，这五个字段不包含。
