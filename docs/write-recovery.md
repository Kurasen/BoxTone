# 写入卡死：1.3.1 自愈设计与待办

> **状态（2026-12-07 更新）**：原三批治理中，**第一批**（`DeviceTimeline` 持久化、`applyOnly` 六步修复、HFP/长时任务观测）已于 `f9cf3a5` 合入，**第二批**（`SppConnectGate` 进程级闸门）已于 `b2b7957`（合入 `main` `9244825`）随 **1.3.0** 上线，且 12-01 真机已排除「HFP 残留导致挂起」的猜想。
> **12-07 实机日志补充**：在 FreeClip 2（`BTFT0027`）1.3.0 非 debug 构建上，出现 5 次**无任何 `CONNECT_HUNG`**（`open=[] pending=0`）却连续 4 次 `<150ms` 返回 `2900099` 并在 `3.94s` 早退判 `WEDGED` 的现场，且其中 2 次在 23~25 秒后同进程自行恢复（`LINK_UNWEDGED`）。现已在分支中落地 `FastRejectPolicy`（干净链路预算内 2.5s 退避重探、首次干净快拒归为可重试 `STALLED`、仅二次或伴随挂起/句柄残留才升 `WEDGED`）与 release 首枪诊断摘要（`rel=... attempts=[...]`，不含 MAC）。
> 本文保留 **1.3.1 待实施的方案 A（`WriteJournal` 自愈）**、**写后间隔摸底方案** 与 **待办清单**。

---

## 1. 1.3.1 待办清单

1. **第三批自愈 `WriteJournal`（方案 A，第 2 节）**：点「重启应用」后恢复到确认弹窗（不自动重启、不自动开写）；按折中策略仅对 `WEDGED` 及**同进程内连续 2 次 `STALLED`** 生效。
2. **线上首枪诊断日志（已实现待并线）**：`LinkConnector` + `AudioLink.releaseSummary()` 已在 `CONNECTED` / `LINK_WEDGED` / `LINK_FAST_REJECT` / `LINK_FAILED` 附上释放耗时/认领标识与各枪 `(S|I)=code/ms` 摘要（不含 MAC）。
3. **25 秒写后等待摸底（第 3 节）**：同一副耳机按 `20s → 15s → 10s` 连续写入摸底，遇卡死即停（12-07 观察到 `93520B` `confirm=silent` 后第 25.0s 偶发踩在短暂 `2900099` 窗口边沿）。
4. **`STALLED → GATE_PROBE` 真机顺手补验**：1.3.0 复验期间未碰到无回调挂起（当前由 `WriteEngine.test.ets` 单测覆盖），后续碰到时确认日志链路：`CONNECT_HUNG → CONNECT_HUNG_WAIT → LINK_STALLED → 重试 GATE_PROBE → CONNECTED`。

---

## 2. 方案 A：卡死自愈规格（用户触发 + 阅后即焚）

```
写入失败，判 WEDGED（或同进程连续第 2 次 STALLED）
 └─ 弹窗复用现有「重启应用」按钮（不新增按钮）
     └─ 用户点下那一刻：
          ├─ 落盘 WriteJournal（entry 在 WriteTask.lastRun 闭包里）
          ├─ LogService.flush()
          └─ AppRestart.restart（进入 3 秒 restarting 态）
               └─ 重启失败 → 立刻删记录，退回失败弹窗
 └─ 冷启动（Index 挂载点）
     └─ take() 读后即删 → 注入持久化时间线 → 恢复到该音效的确认弹窗（用户点「开始写入」）
```

### 2.1 记录格式与落盘原则

```ts
export interface WriteJournal {
  v: number;          // 结构版本，读不懂就丢弃
  address: string;    // 目标耳机
  kind: string;       // tone / restore / builtin
  entryId: string;    // ToneEntry.id（不能用槽位号 100 代替）
  builtinId: number;  // kind=builtin 时有效
  name: string;       // 弹窗标题
  createdAt: number;  // TTL 过期判断（建议 180 秒）
}
```

- **不存沉降/冷却**：时间线由 `DeviceTimeline` 独立持久化（`SettingsService.put` 使用 `flushSync()`）；注入时 `clamp(until, now, cap)` 防时间回拨，并同步调 `BluetoothService.markCaseSettling(address, timeline.settleLeft())`，否则设备页显示「已连接」而弹窗仍在倒计时。
- **只在点击「重启应用」那一刻写一次**：不在建链前或阶段变化时写；`take()` 读取后立即删除（阅后即焚），无需 `attempts` 计数；`restartApp` 抛错立刻删除。

### 2.2 冷启动挂载点（`pages/Index.ets`）

不能挂在 `AppBootstrap.init`（蓝牙快照尚未 refresh）或 `EntryAbility.onForeground`（无 await 且 `launchVeil` 未淡出）。必须在 `Index` 上做成幂等入口，由 `onPageShow` 与 `PrivacyConsentService.settle().then` 两处共同触发（均需等 `launchVeil` 淡出后）：

1. 首帧已出且启动遮罩已结束；
2. `PrivacyConsentService.isCleared()` 为真；
3. `await BluetoothService.refresh()` 已返回；
4. 目标耳机在快照里、`entryId` 仍存在（`kind=tone` 时）且 `CaseWriteService.check()` 通过。

任一条不满足即**静默丢弃**（记录已删），绝不在冷启动弹失败框。

### 2.3 改动清单与验收

| 文件 | 改动 |
|:--|:--|
| `services/write/WriteJournal.ets` | 新增：一次写、`take()` 阅后即焚、过期判断 |
| `services/write/WriteSpec.ets` | 新增 `JOURNAL_TTL_MS`（180 秒） |
| `services/write/DeviceTimeline.ets` | 支持重启注入 |
| `services/write/WriteTask.ets` | 新增 `restart()`：落盘 → flush → `AppRestart`；失败则删记录 |
| `services/CaseWriteService.ets` | 按 `entryId` 取回 `ToneEntry` 重建动作 |
| `pages/Index.ets` | 四条件幂等挂载点，恢复确认弹窗 |
| `components/WritePanel.ets` | 复用现有「重启应用」按钮 + `restarting` 阶段 |
| `common/i18n/StringsZh/En.ets` | 新增 3 条文案 |

验收要点：点「重启应用」3 秒内回到同音效确认弹窗；点「关闭」杀进程重进不再弹；`restartApp` 失败不留脏记录；`FLASH_SETTLE wait=` 与设备页「保存中」同步；`WriteEngine.ets` 本身无需改动。

---

## 3. 写后间隔摸底方案（25 秒能否缩短）

**依据**：已知 13.8 秒会卡死、25 秒及以上稳定，10~25 秒之间缺少系统样本。

- **入口**（仅 debug 包）：「我的」→ 连点版本号 3 次 → 调试菜单 → 选「写后间隔 **20 → 15 → 10 秒**」（从保守到激进，改回 25 秒即恢复）。
- **步骤**：必须使用**同一副耳机**；每档冷启动后用 2.8 秒长音效连续写 5 条，等弹窗倒计时走完就点下一条，**全程不切后台**；**只要出现 1 次 `CONNECT_HUNG` / `LINK_WEDGED` 就停止该档测试**，不必凑满 5 次。
- **判定**：取 5/5 全部通过的最短间隔再加 5 秒作为新默认值（日志看 `GAP_TEST gap=… sinceFlash=…` 与 `DEVICE_MATRIX … result=`）。
