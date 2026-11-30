# 写入卡死的兜底：自愈与续写（设计稿，未实施）

> 关联：`write-engine.md` 第 7~18 节（真机记录）、`harmonyos-api-notes.md` 第 4 节（SPP 接口）、
> `write-duration-gap.md`（时长上限，与本文无关）。
> 本文只回答一个问题：**用户点「写入」之后，能不能保证他不遇到「卡住 → 重启 → 重写」？**

---

## 1. 结论

**「永不卡死」在应用层做不到**，因为卡住的是一条已经发出去、收不回来的 `sppConnect`。
**「卡死也不至于让用户白忙」可以做到**：卡死只发生在建链阶段，那时耳机一个字节都没被改，
重启进程后回到确认弹窗是安全的。目标是把「重启 → 重新翻找音效 → 再点一次」压成「重启 → 点一次确认」。

> **不自动开写。** `write-engine.md` 8.6 已按产品决定撤回「重启并继续写入」，
> `AppRestart.ets` 的注释也写明「绝不自动重启；重启后由用户自己重新写入」。
> 本文方案 A 只做到「重启后自动回到确认页」，**不替用户按下确认**——
> 重启期间用户可能已经改主意，自动开写等于替他做决定。

---

## 2. 现象归位：卡的是建链，不是写入

20 多次失败只有两种形态，位置完全一致——都在 `sppConnect`：

| 形态 | 特征 | 恢复手段 | 出处 |
|:--|:--|:--|:--|
| 本机秒拒 | 10ms 内 `2900099`，`SOCKET_LEDGER open=[] pending=0` | 重启应用（多次验证）；关开蓝牙未验证 | 8、8.5 节 |
| 请求挂起 | 3~4 秒无回调，迟到失败或永不返回 | 重启应用 / 关开蓝牙（均验证过） | 8.4、10 节 |

没有任何一例是「传了一半坏掉」。传输中的失败（`109017` 合盖、擦写停住）属于另一类问题，
已由 2.8 秒上限和 15.1 的入盒检查规避。

**这个区分是整个方案的前提**：卡死时目标槽位尚未预选、数据尚未下发，续写等于重新做一次干净的写入。

---

## 3. 为什么零卡死不可能

本地 SDK `@ohos.bluetooth.socket.d.ts` 的 client 侧接口只有：

| 接口 | 起始版本 | 说明 |
|:--|:--|:--|
| `sppConnect(deviceId, options, cb)` | 10 | 唯一建链入口，**无 abort / cancel** |
| `sppCloseClientSocket(id)` | 10 | 只能关已拿到的 id，拿不到 id 就无从关 |
| `isConnected(id)` | 22 | 只能查已有 id |
| `sppWrite` / `sppWriteAsync` | 10 / 18 | — |
| `getMaxTransmitDataSize(id)` | 22 | — |

没有连接状态订阅、没有取消请求。「挂起的请求收不回来，进程退出时才由系统回收」是接口层面的死结。

叠加两个事实：

1. 每次写入都必须新建连接——写完闪存耳机自己重启音频，45 秒热会话池必然失效（`WriteEngine.releaseSession`）；
2. 断开音频后的第一枪几乎必被耳机拒（47 次里 46 次，9.2 节），而这一枪正是最可能挂起的那一枪。

**只要还需要新连接，就还有卡死的可能。** 概率能压低，压不到零。

---

## 4. 方案 A：卡死自愈（推荐；默认恢复到确认页，不自动开写）

```
点写入
 └─ 落盘 WriteJournal（含剩余沉降/冷却）
    └─ 建链
       ├─ 成功 → 正常写入 → 清记录
       └─ 判 WEDGED（且未自动恢复过）
          ├─ 界面切「正在恢复蓝牙连接」→ flush 日志 → restartApp
          └─ 冷启动 → 读记录 → 恢复时间线 → 恢复到确认弹窗（默认）
                                           └─ 可选：自动续写（需产品拍板，见 4.3(5)）
```

默认走「恢复到确认页」而不是自动开写：用户点一次确认，代价是一次点击，
换来的是不替用户做决定（他可能已经改主意），以及审核上不像闪退自愈。

### 4.1 记录格式

```ts
export interface WriteJournal {
  v: number;                 // 结构版本，读不懂就丢弃
  address: string;           // 目标耳机
  kind: string;              // tone / restore / builtin
  toneId: number;            // 目标槽位
  builtinId: number;         // kind=builtin 时有效
  name: string;              // 弹窗标题
  settleLeftMs: number;      // 重启后还要等的沉降（关键，见 4.3）
  cooldownLeftMs: number;
  attempts: number;          // 已自动恢复次数，>=1 不再自动
  startedAt: number;
}
```

存放：`preferences`（项目已在用），键 `write/journal`。写入时机：**建链之前**、以及每次进入新阶段时更新。

### 4.2 触发条件

自动恢复必须同时满足：

| 条件 | 理由 |
|:--|:--|
| 失败归类为 `WEDGED` | `STALLED` 常能自愈，先给重试（18 节） |
| `attempts === 0` | 防止「重启 → 又卡 → 再重启」的循环 |
| 应用在前台、Ability 在栈顶 | `restartApp` 硬约束 |
| 记录已成功落盘 | 否则重启后重建不出那个确认弹窗 |
| 隐私已同意、蓝牙权限在 | 否则冷启动进不了业务 |

`STALLED` 保持现状（弹窗给重试），连续两次 `STALLED` 升格为一次 `WEDGED` 处理。

### 4.3 三个必须处理的细节

**(1) 记录里必须存剩余沉降/冷却。**
`DeviceTimeline` 是纯内存的，重启后 `settleUntil` / `cooldownUntil` 全部归零。
若直接续写，第一枪会立刻撞在耳机擦写期——这正是 19:05 那次卡死的成因（13.8 秒就建链）。
冷启动后必须 `settleUntil = now + max(0, settleLeftMs - 已过时间)`，否则会变成死循环。

**(2) 不能复用 `WriteTask.lastRun`。**
它是闭包，进程一死就没了。续写动作要从记录反序列化重建：
`kind + toneId + name` → 重新走 `CaseWriteService.write` / `restoreDefault` / `selectBuiltIn`。

**(3) `restartApp` 的约束（本地 SDK 已核对）。**
仅主线程；Ability 必须在栈顶（否则 `16000053`）；3 秒内重复调用报 `16000064`；
**不触发 onDestroy**，所以必须先 `LogService.flush()` 再写记录再调。

**(4) 冷启动不能挂在 `AppBootstrap.init` 里续写。**
`BluetoothService.init` 只 `registerListeners()`，**不触发首轮 `refresh()`**（源码 95~108 行）；
真正的快照来自 `EntryAbility.onForeground` 里那次异步 `refresh()`。
在 `AppBootstrap.init` 直接续写时 `getSnapshot().enabled === false`、`devices` 为空，
会立刻以 2001 `BLUETOOTH_OFF` 收场。续写必须挂在首轮 `await BluetoothService.refresh()`
完成之后（`onForeground` 的回调里），并先确认目标耳机仍在快照里。

**(5) 自动重启的审核风险。**
`restartApp` 会让窗口消失、重走启动页与衔接遮罩，在审核眼里很像闪退。
8.6 节当初撤回「重启并继续写入」也是这个原因。折中：重启后**只恢复到确认弹窗、不自动开写**，
用户多点一次确认；文案明确写「正在重置蓝牙连接，应用将短暂重启（约 3 秒）」。

### 4.4 降级路径

| 情况 | 处置 |
|:--|:--|
| 记录落盘失败 | 不自动重启，直接走现在的弹窗 |
| `restartApp` 抛错 | 立刻退出「正在恢复」态，回到失败弹窗（带「重启应用」按钮） |
| 续写再次判 `WEDGED` | `attempts=1`，不再自动；弹窗里保留手动重启 |
| 冷启动时记录已过期（>180 秒） | 丢弃记录，不打扰用户 |
| 冷启动时耳机不在（未配对/未连接） | 丢弃记录，走正常失败提示 |

### 4.5 界面

沿用 `WritePanel` 新增一个阶段 `recovering`：

- 文案：「蓝牙连接出了点问题，正在自动恢复（约 3 秒）」
- 无按钮（不可取消），遮罩不变
- 恢复失败立刻切回现有 `FAILED` 分支，不新增文案分支

冷启动续写时弹窗标题直接取记录里的 `name`，阶段从「冷却中，约 N 秒」或「连接耳机」开始。

### 4.6 改动清单

| 文件 | 改动 |
|:--|:--|
| `services/write/WriteJournal.ets` | 新增：读写、过期判断、`settleLeftMs` 折算 |
| `services/write/WriteSpec.ets` | 新增 `JOURNAL_TTL_MS`、`AUTO_RECOVER_MAX` |
| `services/write/WriteEngine.ets` | 建链前落记录；判 `WEDGED` 时上抛可恢复标记 |
| `services/CaseWriteService.ets` | 从记录重建动作（`resumeFromJournal`） |
| `services/write/WriteTask.ets` | 新增 `recover()`：进入 `recovering` 态并调 `AppRestart` |
| `services/write/DeviceTimeline.ets` | 支持注入初始剩余时间 |
| `services/AppBootstrap.ets` | 冷启动检测记录并触发续写 |
| `components/WritePanel.ets` | 新增 `recovering` 阶段渲染 |
| `common/i18n/StringsZh/En.ets` | 3 条文案 |

### 4.7 验收

1. 人为制造卡死（写入中反复切后台）→ 应自动重启并回到同一条音效的确认弹窗，**不自动开写**。
2. 自动恢复后再卡死一次 → 不再自动，弹窗给「重启应用」。
3. 写入前把应用划掉再打开 → 记录过期，不弹任何东西。
4. 记录存在但耳机已收进盒子合盖 → 恢复出来的弹窗在点确认时走「连不上耳机」提示，不卡 40 秒。
5. 冷启动恢复时观察 `FLASH_SETTLE wait=` 是否≈记录里的剩余值。

---

## 5. 方案 B：概率收敛（与 A 独立，可先做）

**2026-11-30 修正：本节原先建议「首枪压到 800ms、预算砍到 4 枪」，已撤回。**

| 项 | 现状 | 结论 | 依据 |
|:--|:--|:--|:--|
| 首枪超时 | `CONNECT_POST_RELEASE_MS=3000` | **不动** | 28 次首枪 `-1` 耗时 0.5~2.1 秒（9 节）。压到 800ms 会把正常响应当成「无回调超时」，`hungOpen` 被置真，正常重连被推进挂起等待——等于自己制造假卡死 |
| 建链预算 | 40 轮 × 2 通道 / 总预算 15 秒 | **不动** | `LinkConnector.ets:257` 的注释记录了「第 6 次请求才开门」的真机样本；砍到 4 枪会把这个样本拦在门外 |
| 失败后继续塞请求 | `round` 循环里仍会重发 | 按 7.1 的退避规格改 | 8.4 节 |
| 后台写入 | 长时任务下仍有 2/7 秒拒 | 建链前检测前后台，不在前台就不发起连接 | 8.5 节表 |

后台让路的三条约束（容易漏）：

1. 已发出的 `sppConnect` 撤不回来——让路只在**发请求之前**有效，用户在连接途中切后台，那一枪照样挂在栈里；
2. 系统可能在后台直接 suspend JS 线程，检测代码根本不会执行，只能在回到前台时补判；
3. 必须有出口：建议 90 秒仍回不到前台就判失败收尾，否则 `WriteGuard` 长时任务一直占着
   （耗电、可能被判滥用），弹窗也一直停在「运行中」。

---

## 6. 方案 C：根因取证（不改代码）

现有判断全部是应用层推断。要钉死，需要蓝牙服务的现场日志：

```bash
# 复现卡死后立刻导出，按关键字筛
hdc shell hilog > bt_raw.log
grep -iE "Bluetooth|RFCOMM|L2CAP|SPP|2900099" bt_raw.log
```

（hilog 的过滤参数随版本有差异，以本机 `hilog -h` 为准；如果设备上抓不全，用
DevEco 的「日志」面板按进程 ID 过滤再手动触发一次。）

判读方向：

| 栈侧现象 | 含义 | 应用层对策 |
|:--|:--|:--|
| `RFCOMM_CreateConnection` 返回 busy / 已有会话 | 上一个 RFCOMM 会话未释放 | 关 socket 后等 ACL 真正断开再建链 |
| 请求根本没到栈（无对应日志） | 卡在 IPC / 应用侧 | 缩小超时、减少并发请求 |
| ACL 层反复 `disconnect` 未完成 | 音频断开与建链互相踩 | 建链前等 A2DP 稳定 DISCONNECTED 500ms |

若确认是「上一个会话未释放」，值得做一次 A/B：**不主动 `sppCloseClientSocket`，让耳机侧超时收掉**。
风险是 id 泄漏与后续 `sppConnect` 拿到旧状态，需真机验证。

---

## 7. 代码级诱因（2026-11-30 复核，与第 4 节独立、应优先于第 4 节实施）

第 2 节只说「卡在 `sppConnect`」，没回答**是哪一步把可恢复的挂起推成不可逆的 WEDGED**。
逐行复核后有两处，都能改，且都不依赖自愈方案。

### 7.1 挂起期间仍可发新连接（高危，唯一被日志反复印证的升级路径）

`SppChannel.connect` 入口不检查 `hungOpen`；`LinkConnector.waitHungConnect` 的闸门只在**同一轮**
`open()` 内生效。用户点「重试」走的是新的 `open()`，第一枪会直接发出去，而栈里那条挂起请求还在。

对应 8.4 节原文：「第一枪 3 秒无回调，随即发下一条，之后每条 150ms 左右被本机拒绝，直到重启应用」。

改法（四处缺一不可）：

1. 闸门放进 `SppChannel.connect` 入口，**避免任何入口绕过**——绕过它的入口不止一个
   （用户重试、回滚 `rollback`、命令类 `userCommand`），放最底层才不会漏。
2. 判断用 `hungOpen`，**不要用 `pendingTimeouts`**：后者是累加计数，一条陈年挂起会让之后所有
   正常失败都背上它（11-26 20:23 的教训）。
3. **闸门是「每次尝试级退避」，不是进程级永久封锁。** 这一条是本文最容易写错的地方：
   - 有请求在飞时，新请求先 `awaitLate` 等它，不许并发；
   - 它一回来（成功或失败都算）立刻放开，照常重试；
   - 等满 `HUNG_CONNECT_WAIT_MS` 仍无回调 → 本次判 STALLED，
     **但下一次用户操作允许一枪不带闸门的探测**。
4. 那一枪若仍是 10ms 秒拒 → 判 WEDGED 收口。

第 3 条的反例（不要写成永久封锁的依据）：

```
17 节样本 1：
23:43:30  挂起 4 秒 → 等满 10 秒没回来 → 卡死 3005
23:44:00  16 秒后再写：pending=1 仍在，第二枪连上、成功（LINK_UNWEDGED）

8.5 节：
20:13:50.924  CONNECT_LATE ok=false code=2900099 → CONNECT_HUNG_FAILED
20:13:53.861  CONNECTED，本条写入成功
```

`hungOpen` 在这两次里都没有被清掉，但新连接成功了。写成「只要 `hungOpen` 就绝不发请求」，
会把这两次真实成功判成失败——从「卡死后能自愈」变成「永远连不上」，方向正好相反。

### 7.2 `applyOnly` 的 finally 时序（真 bug，影响擦写期）

```ts
} catch (error) {
  if (failure.reason === ToneErrorReason.DATA_WRITTEN) {
    return await WriteEngine.applyOnly(...);   // ← applyOnly 的 finally 先于外层 finally
  }
```

`return await` 会让 `applyOnly` 连同它的 finally 在外层 finally 之前跑完，于是：

- 外层 `session.endUpload(flashed)` 尚未执行 → `timeline.settleLeft() === 0`；
- `applyOnly` 里的 `openSession` → `waitDeviceReady` 看到沉降为 0，**不等**就建链，
  而此刻耳机正在擦闪存；
- `applyOnly` 的 finally 调 `releaseSession`，`settleLeft()` 仍为 0 → 这条会话被塞进热池；
  `resetForReuse()` 只做 `setQuiet(false) + clearQueue`，**不停保活定时器**，后续保活包会继续打到擦写中的耳机；
- `applyOnly` 不维护 `WriteEngine.active`，这段期间无法取消（`WriteEngine.ets` 只在 284、452 两处赋值）。

改法：进入 `applyOnly` 前先把 `endUpload` 的沉降记上；`applyOnly` 结束时**无条件 `session.close()`、不入池**；
补 `active` 的置位与清理。

### 7.3 其余三条（证据偏薄，不急着改）

| 项 | 结论 |
|:--|:--|
| `AudioLink.restore()` 的 500ms 窗口 | 确有 `sleep(500)`，但之后 `release()` 还有 `AUDIO_DROP_WAIT_MS` + `AUDIO_SETTLE_MS=1000`。建议 500→1200ms 做 A/B（各 10 次看挂起率），不直接改 |
| `WriteGuard` 未订阅 `continuousTaskCancel`(@15) / `continuousTaskSuspend`(@20) | 属实，23 可用。订阅只能给观测（把 `suspendReason` 记进日志/反馈），不能防御，优先级低 |
| 用 `socket.isConnected` 预检半死 socket | 半死链路（连上不开口）它照样返回 true，现有 `rxCount` / `probeAlive` 才是有效判据，不要替换 |

### 7.4 实施顺序

1. 7.1 + 7.2（收敛，可单测，不改变用户可见行为）；
2. 第 4 节自愈（兜底；7.1 修好后触发频率极低，但「极低」不等于零）；
3. 7.3 的 A/B 与观测。

---

## 8. 待决策

1. 是否接受「卡死时自动重启应用」——**只重启、不自动开写**，重启后回到同一条音效的确认弹窗。
   8.6 撤回的是「重启并继续写入」（自动开写），这一版没有越过那条线，但仍需确认审核口径。
2. 是否先做方案 C 取证，再动 A/B——取证不影响上线，但能把「猜」变成「知道」。
