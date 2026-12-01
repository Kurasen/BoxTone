# 写入卡死：兜底与诱因（设计稿，未实施）

> 关联：`write-engine.md` 第 7~18 节（真机记录）、`harmonyos-api-notes.md` 第 4 节（SPP 接口）、
> `write-duration-gap.md`（时长上限，与本文无关）、`rating.md`（应用评分，与本文无关）。
> 本文回答两个问题：**卡死能不能不发生**、**发生了用户能不能拿到结果**。
>
> **2026-11-30 定稿**：方案 A 改为「用户点按钮触发 + 点击时才落盘 + 阅后即焚」；
> 撤回「自动重启」和「重启后自动续写」。依据是 `write-engine.md` 8.6 的产品决定与
> `AppRestart.ets` 的注释：**不自动重启、不自动开写**。

---

## 1. 结论

- **「永不卡死」在应用层做不到**：卡住的是一条已经发出去、收不回来的 `sppConnect`。
- **「卡死不至于让用户白忙」可以做到**：卡死只发生在建链阶段，那时耳机一个字节都没被改，
  重启进程后回到确认弹窗是安全的。目标是把「重启 → 重新翻找音效 → 再点一次」压成「重启 → 点一次」。
- **真正的收益不在这里**。第 7 节的两处代码诱因（挂起期间叠发请求、`applyOnly` 时序）
  才是把「可恢复」推成「必须重启」的那一步；第 8 节第一批的 A1（冷却时间戳落盘）能单独堵掉一条现网路径。
  自愈只是最后一道兜底。

---

## 2. 现象归位：卡的是建链，不是写入

20 多次失败只有两种形态，位置完全一致——都在 `sppConnect`：

| 形态 | 特征 | 恢复手段 | 出处 |
|:--|:--|:--|:--|
| 本机秒拒 | 10ms 内 `2900099`，`SOCKET_LEDGER open=[] pending=0` | 重启应用（多次验证） | 8、8.5 节 |
| 请求挂起 | 3~4 秒无回调，迟到失败或永不返回 | 重启应用 / 关开蓝牙（均验证过） | 8.4、10 节 |

没有任何一例是「传了一半坏掉」。传输中的失败（`109017` 合盖、擦写停住）属于另一类，
已由 2.8 秒上限和 15.1 的入盒检查规避。

**这是所有方案的前提**：卡死时目标槽位尚未预选、数据尚未下发，所以「重启后重来一次」是幂等的。

---

## 3. 为什么零卡死不可能

本地 SDK `@ohos.bluetooth.socket.d.ts` 的 client 侧接口只有：

| 接口 | 起始版本 | 说明 |
|:--|:--|:--|
| `sppConnect(deviceId, options, cb)` | 10 | 唯一建链入口，**无 abort / cancel** |
| `sppCloseClientSocket(id)` | 10 | 只能关已拿到的 id，拿不到 id 就无从关 |
| `isConnected(id)` | 22 | 只能查已有 id，半死链路照样返回 true |
| `sppWrite` / `sppWriteAsync` | 10 / 18 | — |
| `getMaxTransmitDataSize(id)` | 22 | — |

没有连接状态订阅，没有取消请求。挂起的请求只能等进程退出时由系统回收。

两条叠加因素：

1. 每次写入都必须新建连接——写完闪存耳机自己重启音频，45 秒热会话池必然失效（`WriteEngine.releaseSession`）；
2. 断开音频后的第一枪几乎必被耳机拒（47 次里 46 次，9.2 节），而这一枪正是最可能挂起的那一枪。

**只要还需要新连接，就还有卡死的可能。** 概率能压低，压不到零。

补充一条边界（已核对本地 SDK）：手机端**不能用子进程隔离**蓝牙通道。`childProcessManager`
原文是 *"can be properly called on PCs/2-in-1 devices and tablets…otherwise error code 16000061"*。
所以「卡死只杀子进程」这条路在手机端不存在。

---

## 4. 方案 A：卡死自愈（用户触发 + 阅后即焚）

```
写入失败，判 WEDGED
 └─ 弹窗沿用现有 FAILED 分支，按钮就是那个「重启应用」
     └─ 用户点下那一刻：
          ├─ 落盘 WriteJournal（此刻 entry 还在 WriteTask.lastRun 的闭包里）
          ├─ LogService.flush()
          └─ restartApp
               └─ 重启失败 → 立刻删记录，退回失败弹窗
 └─ 冷启动（挂载点见 4.4）
     └─ 读到记录 → 立刻删除（阅后即焚）→ 注入时间线 → 恢复到该音效的确认弹窗
          └─ 用户点「开始写入」，和平时完全一样
```

三条边界，都不越过 8.6：

| 不做 | 原因 |
|:--|:--|
| 不自动重启 | 用户没点任何东西、窗口自己消失又出现，那才是像闪退的形态；点「重启应用」时窗口同样会消失，但那是用户预期内的，和现网「重启应用」按钮是同一件事 |
| 不自动开写 | 重启期间用户可能已经改主意，替他按下确认是越界 |
| 不在建链前就落盘 | 早期设计要维护 `attempts`、每次阶段更新，容易被后续落盘把计数冲掉；现在只在点击时写一次，见 4.2 |

### 4.1 记录格式

```ts
export interface WriteJournal {
  v: number;                 // 结构版本，读不懂就丢弃
  address: string;           // 目标耳机
  kind: string;              // tone / restore / builtin
  /**
   * 音效 id（ToneEntry.id，形如 t1732...）。
   * 不能用槽位号代替：自定义音效槽位恒为 100（MbbSpec.TONE_CUSTOM_ID），存下来指不回是哪一个；
   * CaseWriteService.write 要的是 ToneEntry，而 ToneEntry 只能按 id 从 ToneRepositoryService 检索。
   */
  entryId: string;
  builtinId: number;         // kind=builtin 时有效
  name: string;              // 弹窗标题
  createdAt: number;         // 过期判断用
}
```

**记录里不存沉降/冷却。** 时间线由 `DeviceTimeline` 自己持久化（4.6 与第 8 节 A1），
一处真相，避免两份时间戳对不上。手动重启（不走恢复流程）也靠它保住冷却。

### 4.2 落盘时机：只在点击那一刻

| 时机 | 写不写 | 原因 |
|:--|:--|:--|
| 建链前 / 各阶段变化 | **不写** | 早期设计。写放大，且要靠 `attempts` 防循环，极易被后续落盘覆盖 |
| 用户点「重启应用」 | **写一次** | 此刻 `entry` 在 `WriteTask.lastRun` 的闭包里、时间线在 `DeviceTimeline` 里，是唯一可靠的信息源 |
| `restartApp` 抛错 | **立即删** | 用户并没有重启，记录不该活到下次冷启动，否则他一开机就莫名看到一个确认框 |
| 冷启动读到 | **读完即删** | 阅后即焚，见 4.5 |

因为是「一次写、一次读、读完即删」，`attempts` 字段没有必要：一条记录只可能被消费一次，
不存在「重启 → 又卡 → 再重启」的自动循环（第二次要不要重启，仍然由用户点）。

### 4.3 触发条件

「重启应用」按钮显示的同时要求（按钮本身已存在，这里定义的是**恢复记录要不要写**）：

| 条件 | 理由 |
|:--|:--|
| 失败归类为 `WEDGED` | `STALLED` 常能自愈，先给重试（18 节） |
| 有可重建的动作 | `kind=tone` 时 `entryId` 必须非空，否则记录也重建不出来 |
| 隐私已同意、蓝牙权限在 | 否则冷启动进不了业务 |

**用户点下按钮那一刻**再校验 `restartApp` 的前置：前台、Ability 在栈顶（否则 `16000053`）、
距上次调用 > 3 秒（否则 `16000064`）。任一不满足就当场降级成提示，不要进入「正在重启」态。

`STALLED` 保持现状（弹窗给重试）。「连续两次 `STALLED` 升格为 `WEDGED`」目前**只是提议，
现网没有实现**（`LinkConnector.stalled` 只置 `wedgedSince`，只有再出现秒拒才转 `WEDGED`），
要做得单独改，不要假设它已经存在。

### 4.4 冷启动挂载点

**不能挂 `AppBootstrap.init`**：`BluetoothService.init` 只 `registerListeners()`，不触发首轮
`refresh()`（源码 95~108 行），此时 `getSnapshot().enabled === false`、`devices` 为空，会立刻以 2001 收场。

**也不能直接挂 `EntryAbility.onForeground`**：那里的 `refresh()` 有两个前提——
`PrivacyConsentService.isCleared()` 为真才调，且是 **fire-and-forget（没有 await）**，没有回调可挂；
冷启动时 `loadContent` 与 `launchVeil` 遮罩也没结束，此时弹确认框会和启动页叠在一起。

挂点放在 `pages/Index.ets`，四个条件依次满足后执行：

1. 首帧已出（`aboutToAppear` 之后的首个 `onPageShow`，或启动遮罩结束）；
2. `PrivacyConsentService.isCleared()` 为真；
3. `await BluetoothService.refresh()` 已返回（Index 自己 await 一次，不依赖 onForeground 那次）；
4. 目标耳机在快照里，且 `CaseWriteService.check()` 通过。

**这个入口要做成幂等的，并且从两处都能触发。** `Index.onPageShow` 里现在是：

```ts
if (PrivacyConsentService.isCleared()) { ... }
PrivacyConsentService.settle().then((ready: boolean) => { ... });   // 异步放行
```

`settle()` 放行后**不会再触发一次 `onPageShow`**，所以只挂在 `onPageShow` 里会漏掉「首次启动由系统
隐私弹窗放行」的情况——那恰好是最常见的一次冷启动。让 `maybeRestore()` 自己带
`restoring/running` 标志，`onPageShow` 与 `settle().then` 两处都调，重复调用直接返回。
弹出时机还要等在 `launchVeil` 淡出之后，否则确认框会被启动遮罩盖住再突然露出来。

任一条不满足 → **静默丢弃**（记录已在读取时删掉），不要刚打开应用就弹失败框。

### 4.5 阅后即焚

读取与删除是同一步：`take()` 读出内容后立刻清除键，之后无论成功失败都不再存在。三个好处：

- 不需要在「用户点取消 / 点关闭」时补删记录——那时记录早就没了；
- TTL 内重复冷启动不会把弹窗反复拉出来；
- 不需要 `attempts` 计数。

唯一要补删的是 4.2 表里那条：**`restartApp` 抛错时立刻删**。

### 4.6 时间线注入（含设备页同步）

记录只负责「写哪条音效」，冷却由持久化的时间线负责。注入时两条都要做：

```ts
timeline.settleUntil   = clamp(persisted.settleUntil,   now, WriteSpec.postFlashGapMs());
timeline.cooldownUntil = clamp(persisted.cooldownUntil, now, MbbSpec.LINK_COOLDOWN_MS);
BluetoothService.markCaseSettling(address, timeline.settleLeft());   // 少了这句设备页会显示「已连接」
```

- **存绝对时间戳，不存剩余毫秒**。存剩余量就必须再存采样时刻，拿写入开始时间去扣会把等待和建链
  耗掉的十几秒重复扣一遍，重启后提前放行、正好撞上擦写期（19:05 那次的形态）。
- `clamp(until, now, cap)` = `until <= now ? 0 : Math.min(until, now + cap)`。上限用来防系统时间被回拨。
- `markCaseSettling` 不能漏：设备页的「保存中」是它自己的定时器，只注入 `DeviceTimeline` 不告诉它，
  设备页会显示「已连接」而弹窗还在倒计时——就是 13.1 刚修掉的那个不一致。

### 4.7 界面

**不要新增按钮，升级现有的那个。** `WritePanel.actions()` 的 `WEDGED` 分支已经有「关闭」+
「重启应用」（`lib.restartApp`，primary）。直接把它从「只调 `AppRestart.restart`」改成
「落盘 journal → flush → restart」，否则弹窗上会出现两个重启按钮。

`WritePanel` 新增阶段 `restarting`（点了按钮之后的 3 秒）：

- 文案：「正在重置蓝牙连接，应用将短暂重启（约 3 秒）」
- 无按钮、不可取消，遮罩不变
- `restartApp` 抛错立刻切回 `FAILED`，不新增文案分支

冷启动恢复出的弹窗：标题取记录里的 `name`，阶段从「等待耳机完成上一次写入（约 N 秒）」或
「连接耳机」开始，按钮仍是「开始写入」——和用户平时点的那一下完全一样。

### 4.8 改动清单

| 文件 | 改动 |
|:--|:--|
| `services/write/WriteJournal.ets` | 新增：一次写、`take()` 阅后即焚、过期判断 |
| `services/write/WriteSpec.ets` | 新增 `JOURNAL_TTL_MS`（建议 180 秒） |
| `services/write/DeviceTimeline.ets` | `settleUntil` / `cooldownUntil` 变化时落盘；支持注入 |
| `services/write/WriteTask.ets` | 新增 `restart()`：落盘 → flush → `AppRestart`；失败则删记录 |
| `services/CaseWriteService.ets` | 按 `entryId` 取回 `ToneEntry`，重建动作 |
| `pages/Index.ets` | 4.4 的四条件挂载点，恢复弹窗 |
| `components/WritePanel.ets` | 复用现有「重启应用」按钮（**不新增**）+ `restarting` 阶段 |
| `common/i18n/StringsZh/En.ets` | 3 条文案 |

`WriteEngine.ets` **不需要为 journal 做任何改动**——落盘挪到点击之后，引擎不再参与。

### 4.9 验收

1. 制造卡死 → 弹窗出现「重启应用」，点下后 3 秒内重启，回来停在同一条音效的确认弹窗（不自动开写）。
2. 在恢复出的弹窗点「关闭」→ 杀进程重进，不应再弹出（阅后即焚）。
3. 点「重启应用」时强制让 `restartApp` 失败 → 记录被删，退回失败弹窗，重进应用不再弹。
4. 写入前把应用划掉再打开 → 记录过期，静默。
5. 记录存在但耳机不在快照里 / `entryId` 已从音效库删除 → 静默丢弃，打开应用不弹任何框。
6. 恢复后观察 `FLASH_SETTLE wait=` 是否等于持久化时间线里 `settleUntil` 的剩余量，且设备页同步显示「保存中」。
7. 只用现网「重启应用」按钮手动重启（不走恢复流程）→ 冷却仍保住：重启后第一次写入前应看到 `FLASH_SETTLE wait≈剩余秒数`。

---

## 5. 方案 B：概率收敛（与 A 独立，可先做）

**2026-11-30 修正：本节原先建议「首枪压到 800ms、预算砍到 4 枪」，已撤回。**

| 项 | 现状 | 结论 | 依据 |
|:--|:--|:--|:--|
| 首枪超时 | `CONNECT_POST_RELEASE_MS=3000` | **不动** | 28 次首枪 `-1` 耗时 0.5~2.1 秒（9 节）。压到 800ms 会把正常响应当成「无回调超时」，`hungOpen` 被置真、正常重连被推进挂起等待——自己制造假卡死 |
| 建链预算 | 40 轮 × 2 通道 / 总预算 15 秒 | **不动** | `LinkConnector.ets:257` 注释记录了「第 6 次请求才开门」的真机样本，砍到 4 枪会把它拦在门外 |
| 失败后继续塞请求 | `round` 循环里仍会重发 | 按 7.1 的退避规格改 | 8.4 节 |
| 后台写入 | 长时任务下仍有 2/7 秒拒 | 在 `LinkConnector` **每次发 `SppChannel.connect` 之前**检测前后台，不在前台就等待 | 8.5 节表 |

**检测点必须放在每一枪之前，不能只放 `open()` 入口。**
`open()` 是先 `waitDeviceReady`（最多 25 秒沉降/冷却）再进建链循环的——只在入口查一次，
「沉降倒计时最后一刻切后台」就漏了：那正是最接近建链、最容易被秒拒的时刻。
等待用 500ms 分片循环，每片查一次取消，上限 90 秒；回到前台自动继续。

后台让路的三条约束：

1. 已发出的 `sppConnect` 撤不回来——让路只在**发请求之前**有效，用户在连接途中切后台，那一枪照样挂在栈里；
2. 系统可能直接在后台 suspend JS 线程，检测代码不会执行，只能在回到前台时补判；
3. 必须有出口：建议 90 秒仍回不到前台就判失败收尾，否则 `WriteGuard` 长时任务一直占着，
   弹窗也一直停在「运行中」。

**不要照搬「把长时任务延后到建链前再申请」**：`WriteGuard.startContinuous()` 第一行就是
`if (!foreground) return`——只有前台能申请。延后到建链前，用户此时切了后台就申请不到，
等于在最需要保护的时刻裸奔。要做也只能拆「串行锁」和「长时任务」，让锁照旧先拿。

---

## 6. 方案 C：根因取证（不改代码）

现有判断全部是应用层推断。要钉死，需要蓝牙服务的现场日志：

```bash
# 复现卡死后立刻导出，按关键字筛
hdc shell hilog > bt_raw.log
grep -iE "Bluetooth|RFCOMM|L2CAP|SPP|2900099" bt_raw.log
```

（hilog 过滤参数随版本有差异，以本机 `hilog -h` 为准；抓不全时用 DevEco「日志」面板按进程过滤。）

判读方向：

| 栈侧现象 | 含义 | 对策 |
|:--|:--|:--|
| `RFCOMM_CreateConnection` 返回 busy / 已有会话 | 上一个 RFCOMM 会话未释放 | 关 socket 后等 ACL 真正断开再建链 |
| 请求根本没到栈（无对应日志） | 卡在 IPC / 应用侧 | 收窄并发请求（7.1） |
| ACL 层反复 `disconnect` 未完成 | 音频断开与建链互相踩 | 等 A2DP **和 HFP** 都稳定断开（7.3） |

若确认是「上一个会话未释放」，值得做一次 A/B：**不主动 `sppCloseClientSocket`，让耳机侧超时收掉**。
风险是 id 泄漏与后续 `sppConnect` 拿到旧状态，需真机验证。

---

## 7. 代码级诱因（优先级高于第 4 节）

第 2 节只说「卡在 `sppConnect`」，没回答**是哪一步把可恢复的挂起推成不可逆的 WEDGED**。有两处。

### 7.1 挂起期间仍可发新连接（高危）

`SppChannel.connect` 入口不检查 `hungOpen`；`LinkConnector.waitHungConnect` 的闸门只在**同一轮**
`open()` 内生效。用户点「重试」走的是新的 `open()`，第一枪直接发出去，而栈里那条还挂着。

对应 8.4 原文：「第一枪 3 秒无回调，随即发下一条，之后每条 150ms 左右被本机拒绝，直到重启应用」。

**但不是永久封锁。** 反例（这两条必须留在实现里）：

```
17 节样本 1：
23:43:30  挂起 4 秒 → 等满 10 秒没回来 → 卡死 3005
23:44:00  16 秒后再写：pending=1 仍在，第二枪连上、成功（LINK_UNWEDGED）

8.5 节：
20:13:50.924  CONNECT_LATE ok=false code=2900099 → CONNECT_HUNG_FAILED
20:13:53.861  CONNECTED，本条写入成功
```

`hungOpen` 在这两次里都没被清掉，新连接却成功了。写成「只要 `hungOpen` 就绝不发请求」，
会把这两次真实成功判成失败——从「能自愈」变成「永远连不上」。

**状态机（`SppChannel` 内的静态 gate）：**

| 字段 | 含义 |
|:--|:--|
| `inFlightSeq` | 正在飞的请求序号；0 表示没有 |
| `hungOpen` | 最近一条请求超时且尚未回调 |
| `probeArmed` | 已等满窗口，**本轮 `open()` 内**允许放行，直到再次超时或被秒拒 |
| `hungSecure` | 挂起那条用的通道（迟到成功时沿用） |

```ts
connect():
  if (inFlightSeq !== 0)        → 拒绝 GATE_BUSY
  if (hungOpen && !probeArmed)  → 拒绝 GATE_HUNG
  seq = ++requestSeq; inFlightSeq = seq
  超时  → inFlightSeq = 0（仅当 == seq）; hungOpen = true; hungSeq = seq;
          probeArmed = false（关闸，等下一轮再开）; hungSecure = secure
  正常回调 → inFlightSeq = 0（仅当 == seq）
          if (code 是 10ms 级 2900099) probeArmed = false   // 栈在拒一切，立刻关闸
          否则保持 probeArmed 不变                          // 耳机在正常回话，允许同轮后续枪次
  迟到回调 → if (seq === hungSeq) hungOpen = false          // 成功失败都算，闸门重新可用
```

**`probeArmed` 必须是「一轮」而不是「一枪」**——这是最容易写错的地方，写错了会把 17 节那种
自愈路径直接拦死：

- 断开音频后的第一枪 46/47 次都会被耳机拒（`-1`，耗时 0.5~2.1 秒）。如果 `probeArmed` 只放一枪，
  这枪消费掉之后 `hungOpen` 仍是 true（那条挂起请求没回来，`seq !== hungSeq`），第二枪立刻撞
  `GATE_HUNG` 被拦——而 23:44:00 那次能连上的恰恰是第二枪。
- 所以判据不是「放过一枪」，而是**「这一枪有没有被判明是栈在拒」**：正常-`1` 说明栈在回话，继续放；
  10ms 级秒拒说明栈在拒一切（8.4 的形态），立刻关闸。这里的阈值复用 `WriteSpec.FAST_REJECT_MS`。
- `inFlightSeq` 必须绑定序号。不绑定的话，一条陈年挂起请求的迟到回调会把**正在飞的下一条**的
  `inFlight` 误清掉，闸门等于不存在。

**谁把 `probeArmed` 置真**：`LinkConnector` 在 `waitHungConnect` 等满 `HUNG_CONNECT_WAIT_MS`
仍无回调时，调一次 `SppChannel.armProbe()` 再抛 `STALLED`——也就是「这一轮我认输了，
下一次用户操作可以试一枪」。用户重试时 `open()` 一进来就是 `probeArmed = true`，
按上面的规则跑完这一轮；中途再次超时或吃到秒拒都会关闸。

**两处必须补的细节：**

1. **取消要能唤醒。** `awaitLate(timeoutMs)` 没有取消参数，用户点「取消」会卡满 10 秒才响应。
   复用 `waitHungConnect` 已有的 500ms 分片等待（每片 `throwIfCancelled`），或给 `awaitLate`
   加 `cancelled: () => boolean`。
2. **通道要对上。** 迟到成功那条串口用的是**当时那次请求**的 `secure`，不是这次的；
   `listen(id, secure)` 必须传 `hungSecure`，否则日志和 `SppChannel.secure` 都对不上。

闸门放 `SppChannel.connect` 入口而不是 `LinkConnector`：绕过它的入口不止一个（用户重试、
回滚 `rollback`、命令类 `userCommand`），放最底层才不会漏。

### 7.2 `applyOnly` 的 finally 时序（真 bug，但命中率低）

影响面先说清：只有「传输前未确认预选、写完补发选中时串口刚好断」才会走到 `applyOnly`
（`DATA_WRITTEN`）。13.3 节记录现网所有写入都是 `TONE_ALREADY_SELECTED`，也就是说**这条路径目前
一例真实样本都没有**——所以它是真 bug，但不是当前卡死的主因，修它主要是避免留下"改一处漏一处"。

```ts
} catch (error) {
  if (failure.reason === ToneErrorReason.DATA_WRITTEN) {
    return await WriteEngine.applyOnly(...);   // ← applyOnly 的 finally 先于外层 finally
  }
```

`return await` 会让 `applyOnly` 连同它的 finally 在外层 finally 之前跑完，于是：

- 外层 `session.endUpload(flashed)` 尚未执行 → `timeline.settleUntil === 0`；
- `applyOnly` 里的 `openSession` → `waitDeviceReady` 看到沉降为 0，**不等**就建链，而此刻耳机正在擦闪存；
- `applyOnly` 的 finally 调 `releaseSession`，`settleLeft()` 仍为 0 → 这条会话被塞进热池。
  注意这里**不是**保活定时器的锅：`MbbSession.startKeepAlive` 有
  `if (this.quiet || Date.now() < this.timeline.settleUntil) return;`（源码 99 行），沉降期本该拦住它。
  问题就在于 `settleUntil` 还是 0——保活和建链一起踩在了擦写期上。
- `applyOnly` 不维护 `WriteEngine.active`，这段期间无法取消（`WriteEngine.ets` 只在 284、452 两处赋值）。

**改法（六步都要）：**

1. 进入 `applyOnly` 前先收尾本轮会话：把 `endUpload` 的沉降记上、`active` 置空、交还会话。
   建议抽 `finalizeRound()` 并在 `finally` 里用标志防重复执行——否则 `return await` 之后 finally 还会再跑一遍。
2. `applyOnly` 里置 `WriteEngine.active = session`，finally 清空（这段最长会等满沉降期，要能取消）。
3. finally **无条件 `session.close()`，不走 `releaseSession`**。原因：`releaseSession` 只在
   `!isOpen() || settleLeft() > 0` 时才关；`query` / `confirmCustom` **超时**时 socket 往往仍
   `isOpen()`、沉降期又是 0，这条半死会话会被当成「可留热连接」塞进池子，下一条写入直接撞上去
   （13 节的 2901054）。catch 路径同样要关。
4. **`catch` 不能无条件 `throw original`。** 这段最长要等 25 秒沉降再重连，期间可能合盖
   （`UNREACHABLE`）、卡死（`WEDGED`/`STALLED`）。这些结局各有各的引导，退化成
   `DATA_WRITTEN` 的原始错误码，用户就看不到该做什么了。对这三种 reason 优先上报新错误，其余回退 `original`。
5. **落盘要用 `flushSync()`。** `preferences.flush()` 返回 Promise，原来既没 await 也没 catch，
   等于挂着一个未处理的 rejection；而第 4 节「点击 → 落盘 → restartApp」是紧接着执行的
   （`restartApp` 不走 onDestroy），异步刷盘可能来不及。`flushSync` 从 API 14 起提供，兼容 23 可用。

6. **界面要给等待文案，但不能直接把 gate 传进去。**
   修好第 1 步之后 `applyOnly` 会等约 25 秒沉降期，而弹窗停在 `WriteStep.APPLY`（97%），
   `WriteTask.isCancellable()` 对 APPLY 返回 false——用户看到一个不动的 97% 且没有取消按钮。
   `applyOnly` 现在给 `openSession` 传的是 `gate = null`，所以一个字都不显示。

   **别想着「把真实 gate 传进去就好」**：`openSession` 里的 `waitDeviceReady` 是按
   `gate.emit(0.02, ..., WriteStep.WAIT)` 上报的，直接传会让界面三处倒退——

   | 位置 | 现象 |
   |:--|:--|
   | `WritePanel.showPercent()` | WAIT 不在 `TRANSFER/FLASH/APPLY` 里 → 97% 进度条整条消失 |
   | `WritePanel.currentStep()` | APPLY 是第 2 步，WAIT 落到 default 第 0 步 → 步骤条倒退 |
   | `WritePanel.headline()` | 「正在应用」退回「正在连接耳机」 |

   而且 `openSession` 在 `waitDeviceReady` **之前**还有一次 `gate.emit(0.02, stageReconnect)`，
   所以「包一层 gate 只改文案」也挡不住那一次——它会在 97% 上先闪一句「重新连接耳机」。

   正确做法：给 `openSession` 加一个可选参数，**回调返回 void，文案由 applyOnly 自己发**：

   ```ts
   onWait?: (kind: string, leftMs: number) => void
   ```

   传了就**不调用 gate**、改为回调；`applyOnly` 传 `gate = null` + 这个回调：

   - `kind === WAIT_SETTLE` → `outerGate.emit(0.97, I18n.f('write.stageWaitFlashForApply', [秒]), APPLY)`
   - `kind === WAIT_COOLDOWN` → `outerGate.emit(0.97, I18n.t('write.stageWaitReady'), APPLY)`
   - **`leftMs <= 0` 当作「等待结束」的通知**：`openSession` 在 `onWaited(waited)` 之后补一次
     `onWait(WAIT_SETTLE, 0)`，applyOnly 收到就切回 `I18n.t('write.stageApplyOnly')`（「重新连接以应用音效」）。
     不补这一下的话，等完 25 秒后进入 `freshConnector.open()` 的那 3 秒里，副标题会停在「约 1 秒」。

   `runWrite` 不传这两个参数，行为完全不变。

   两个实现细节：
   - `ProgressGate.emit` 的单调保护不会吞掉文案更新：`bounded <= shown` 时只要 `stageChanged`
     就放行并把进度按回 `shown`，所以固定 0.97 + 每秒变文案能正常刷出来；`step` 省略时
     `WriteStep.of(0.97)` 正好也回 APPLY。
   - `waitDeviceReady` 的 notice 只在 `settling > 0` 时触发。沉降为 0 时回调不会被调用，
     保持原来的「重新连接以应用音效」即可，不要显示「冷却中 0 秒」。

   **`settleWait` 在 applyOnly 内部累加即可，不用改签名**：`return await applyOnly(...)` 之后
   `runWrite` 不再读取那个变量（唯一的读者是 `fillOutcome`，就在 applyOnly 里）。所以：

   ```ts
   let totalWait: number = settleWait;                      // applyOnly 入参
   // openSession 的 onWaited 指向新闭包
   (ms: number): void => { totalWait += ms; };
   WriteEngine.fillOutcome(outcome, session, deviceId, startedAt, totalWait);
   ```

### 7.3 观测与待验证项（证据偏薄，不急着改）

| 项 | 结论 |
|:--|:--|
| `AudioLink.restore()` 的 500ms 窗口 | 确有 `sleep(500)`，之后 `release()` 还有 `AUDIO_DROP_WAIT_MS` + `AUDIO_SETTLE_MS=1000`。建议 500→1200ms 做 A/B（各 10 次看挂起率），不直接改 |
| **HFP 状态没纳入 `waitDrop`** | `AudioLink` 只查 A2DP（`a2dpStateOf`），而 `disconnectAllowedProfiles` 断的是全部 profile。**12-01 真机验证已排除**：debug 包连续 7 轮写入均记录 `AUDIO_STATE a2dp=1 hfp=2` → `AUDIO_LINK_RELEASED ... a2dp=0 hfp=0`（183–205ms 内同步断开），未出现 A2DP 掉而 HFP 残留，暂不改 `waitDrop` |
| **订阅 `continuousTaskCancel`(@15) / `continuousTaskSuspend`(@20)** | 两个事件在 23 上都能用。订阅**只能给观测**（把 `suspendReason` 记进日志与反馈），不能防御。挂起原因里 `SYSTEM_SUSPEND_BLUETOOTH_NOT_USED = 9` 是 **@since 20**，可以直接引用；`SYSTEM_SUSPEND_BLUETOOTH_DATA_NOT_EXIST = 14` 是 **@since 26.0.0**，而 `compatibleSdkVersion = 6.1.0(23)`——**日志里只记数值，不要引用这个枚举名**，否则低版本设备上会踩版本校验。12-01 后台 7.2s / 3.9s 写入均未触发取消或挂起，继续保持观测 |
| 用 `socket.isConnected` 预检半死 socket | 半死链路（连上不开口）它照样返回 true，现有 `rxCount` / `probeAlive` 才是有效判据，不要替换 |

---

## 8. 实施顺序

分三批，前两批互不依赖，可以并行。

### 第一批：零交互改动，可立即上线

| 项 | 内容 | 风险 |
|:--|:--|:--|
| A1 | `DeviceTimeline` 的 `settleUntil` / `cooldownUntil` 落盘 + 重启注入（4.6） | 低。不改交互，堵掉「手动重启后立刻写入 → 撞擦写期」 |
| A2 | 7.2 `applyOnly`（`finalizeRound` + `active` + 无条件 close + 等待文案） | 低。纯 bug，不改变成功路径 |
| A3 | 7.3 观测（HFP 状态进日志、`suspendReason` 记数值） | 低。只加日志 |

### 第二批：闸门（必须先复验，再合入）

7.1 的状态机（`inFlightSeq` + 一轮 `probeArmed` + 取消唤醒 + `hungSecure`）。

风险中：改错会从「卡死后能自愈」倒退成「永远连不上」。复验方法——真机上制造一次挂起 →
等满 10 秒判 STALLED → 隔十几秒再写，必须能像 17 节那样**第一枪被拒、第二枪连上**；
如果第二枪被闸门挡住，就是 `probeArmed` 写成了「一枪」而不是「一轮」。

### 第三批：自愈（方案 A）

依赖 A1。要先过产品与审核口径（4.7 复用现有「重启应用」按钮，不新增）。

### 为什么这么排

A1/A2/A3 都不改变用户可见行为，出了问题能单独回退；而 7.1 是唯一可能「改坏」的改动，
放在观测之后做，能拿 A3 加的日志当场验证它有没有起作用。
方案 A 排在最后：它消费的正是前两批的成果（冷却能续上、卡死不那么频繁），先做它等于拿兜底盖住根因。

---

## 9. 实施进度与 1.3.1 待办（2026-12-01 更新）

- **1.3.0 已落地**：第一批（`f9cf3a5`）与第二批 `SppConnectGate`（`b2b7957`，合入 `main` `9244825`）；release 真机 8 连写 8/8 通过，debug 后台/秒拒 `LINK_WEDGED` 与近 3 分钟后 `LINK_UNWEDGED` 自恢复均已实测验证（仅 `STALLED → GATE_PROBE` 真机未碰到，由单测覆盖）。
- **1.3.1 待办**：
  1. **第三批自愈 `WriteJournal`（方案 A）**：点「重启应用」后恢复到确认弹窗，按既定折中方案仅对 `WEDGED` 与「同进程连续 2 次 `STALLED`」生效；
  2. **线上首枪诊断日志**：将首枪建链失败（`code + ms`，不含 MAC）升到 `Logger.info` 或附在 `LINK_OPEN`，方便 release 包排查为什么总是 `tries=2`；
  3. **25 秒写后等待摸底**：按 `docs/write-test-report.md` 第 6 节在同副耳机上测 `20s → 15s → 10s`；
  4. **`STALLED → GATE_PROBE` 真机顺手补验**：遇到无回调挂起时确认日志链路。
