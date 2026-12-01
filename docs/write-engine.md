# 写入引擎（refactor/write-engine）

> 取代旧 `ToneClient`（1947 行）与 `CaseWriteService` 里的编排逻辑；协议字节、核心建链时序与超时沿用真机验证数值（见 `write-duration-gap.md` 与 `harmonyos-api-notes.md` 第 4 节）。

---

## 1. 为什么要重构

| 来源 | 旧实现表现 | 根因 |
|:--|:--|:--|
| 鸿蒙进程调度 | 切后台或熄屏后传输中断 | 应用退后台后 JS 线程被挂起，只开屏幕常亮挡不住切后台与按电源键 |
| 并发交错 | 偶发坏帧、回执错配、回滚抢串口 | 保活、命令、数据窗口各自写串口；写入/回滚/音频恢复靠布尔量互相避让 |
| 状态分散 | 难以判断失败后如何处置 | 冷却、沉降、协议缓存、断音频状态散落在十余个静态字段中 |

---

## 2. 结构

```
services/
├── CaseWriteService.ets      门面：前置检查、读文件、把结果翻译成 WriteResult
└── write/
    ├── WriteEngine.ets       编排：串行队列、热会话池、整包重来 / 只补选中 / 失败回滚、音频恢复
    ├── WriteTask.ets         全局弹窗状态：页面确认后交给它，WritePanel 订阅 writeEpoch
    ├── WriteGuard.ets        系统保护：蓝牙长时任务（BLUETOOTH_INTERACTION）+ 短时任务 + 屏幕常亮
    ├── LinkConnector.ets     建链策略：冷却 → 沉降 → 松开音频 → 双通道交替 → 半死通道判定
    ├── SppConnectGate.ets    进程级建链闸门：单飞防叠发、挂起后一轮探测自愈、秒拒关闸
    ├── AudioLink.ets         A2DP 协调、认领断开、擦写期间压制回连、HFP 诊断观测
    ├── SppChannel.ets        串口：收包拆帧、写入串行化、判死即唤醒
    ├── PacketInbox.ets       回包收件箱：事件驱动，替代 sleep 轮询
    ├── MbbSession.ets        命令层：查询/选中/型号/协议探测/保活，实现 UploadPort
    ├── ToneUploader.ets      上传状态机：只依赖 UploadPort，可脱离真机单测
    ├── DeviceTimeline.ets    每台耳机的绝对时间戳快照（支持 Preferences 持久化恢复）
    ├── SppErrors.ets         系统错误码 → 面向用户的 ToneError
    ├── WriteTypes.ets        阶段、端口接口、上传报告、结果
    └── WriteSpec.ets         引擎参数（支持 debug 覆盖 postFlashGapMs）
```

依赖方向唯一：`CaseWriteService → WriteEngine → (LinkConnector, MbbSession, ToneUploader) → SppChannel → PacketInbox`。

---

## 3. 一次写入与失败处置

```
WriteGuard.acquire()                      长时/短时任务 + 常亮
└─ 串行队列（同一时刻只有一个设备操作）
   └─ 第 1 轮
      ├─ 等设备就绪（冷却 / 沉降，界面显示剩余秒数）
      ├─ 建链（热会话可复用则探活后复用）
      ├─ 握手：读状态 → 读型号 → 探测协议
      ├─ 传输前音频若被系统拉回则再次断开
      ├─ ToneUploader：声明 → 选中目标槽位 → 分窗传输 → 擦写 → 确认
      └─ 收尾：未预选则补发选中
WriteGuard.release()
```

| 失败时的状态 | 处置 | 理由 |
|:--|:--|:--|
| 数据未收完就断链 / 回执超时 | 整包重来第 2 轮 | 耳机侧没有落盘 |
| 数据收完，只差选中（`DATA_WRITTEN`） | 关旧链路后只补一条选中命令（`applyOnly`） | 不必重传 80KB |
| 已预选槽位，数据没写完（含擦写卡死） | 返回失败，后台**回滚到写入前在用的音效** | 槽位已空，开盖会没声音；用户发起新操作时立刻放弃回滚 |
| 格式被拒 / 机型不支持 | 直接失败，不重试 | 重试也不会好 |

---

## 4. 鸿蒙相关的设计取舍

| 问题 | 方案 | 说明 |
|:--|:--|:--|
| 退后台被挂起 | 蓝牙长时任务 + 短时任务 | `BLUETOOTH_INTERACTION` 长时任务兜底连续写入后台，并订阅 `continuousTaskCancel`/`Suspend` 观测 |
| 自动熄屏 | 屏幕常亮 | `window.Window.setWindowKeepScreenOn` |
| 主线程重绘卡顿 | 进度限频 120ms | 擦写进度约 80ms 一包，限频后推给 `WriteTask` |
| 写入交错 | `SppChannel` 内部写队列 | 一个 payload 全部分片写完才轮到下一个；保活与传输互斥 |

---

## 5. 日志速查

| 关键字 | 含义 |
|:--|:--|
| `DEVICE_MATRIX ... result=ok/fail` | 每次操作一行汇总：机型、协议、音频、通道、前后台、间隔 |
| `LINK_OPEN ms=` / `CONNECTED` | 建链耗时与重试次数（`tries`） |
| `SESSION_REUSE` / `SESSION_DEAD` | 热会话复用 / 探活失败 |
| `GATE_PROBE` / `CONNECT_HUNG` / `LINK_STALLED` / `LINK_WEDGED` | 建链闸门放行、挂起、无回应、本机秒拒卡死 |
| `安排后台回滚 target=` | `0` = 出厂默认，其他为内置音效 id |
| `WriteTrace` 模块（仅 debug 包） | 报文级细节：`AUDIO_STATE`、`CONNECT_FAILED`、`UPLOAD_WINDOW`、`UPLOAD_FLUSH_100`… |

---

## 6. 验证清单（真机与单测）

1. 2.5~2.8 秒音效连续写 5 次，每次合盖 3 秒再开盖确认。
2. 写入「正在传输」时切到桌面 5 秒再回来：应继续完成，`bg=true result=ok`。
3. 写入进行中按电源键熄屏 5 秒再亮屏：同上。
4. 写入中途合盖：应在 8 秒内失败（`109017`）并安排回滚；开盖后听到写入前音效。
5. 写完立刻再写一条：界面显示「等待耳机完成上一次写入（约 N 秒）」，随后正常写入。
6. `./tools/dev.sh test` 覆盖 `WriteEngine.test.ets`（含 `SppConnectGate`、确认、静默确认、擦写卡死、断链、格式被拒）。
7. **待真机顺手复核**：生成/写入期间「更换」按钮置灰禁用；卡死弹窗「重启应用」能正常拉起。

---

## 7. 已排除的假设（Negative Results）

> 以下方向均已通过真机日志或本地 SDK 核对证伪，**后续迭代不要重复尝试**：

| 假设 | 结论 | 依据 |
|:--|:--|:--|
| 加密通道优先能省掉首枪失败 | 否：非加密/加密第一枪均被耳机 `-1` 拒（46/47 次），第二枪成功，是时序唤醒而非通道差异 | 11-26 34+4 次对照 |
| 断开音频后等 2 秒再连串口 | 无效：等 2 秒第一枪照样被 `-1` 拒，总建链慢到 3.76 秒（维持 1 秒等待，已撤回） | 11-26 20:52 复测 |
| 手机端用子进程隔离 SPP 串口 | 不可行：`childProcessManager` 仅支持 PC/2-in-1 和平板，手机端调用返回 `16000061` | 本地 SDK 核对 |
| 建链挂起是因 HFP 尚未断开 | 排除：12-01 debug 连续 7 轮均在 183–205ms 内同步变为 `a2dp=0 hfp=0` | 12-01 真机日志 |
| 仅凭 `socket.isConnected` 预检半死链路 | 无效：连上不开口的半死链路仍返回 `true`，必须用 `rxCount` / `probeAlive` | 实测结论 |

---

## 8. 关键机制结论（11-26 ~ 12-01 真机沉淀）

### 8.1 卡死拆成两种：`WEDGED`（3005）与 `STALLED`（3006）

| 类型 | 特征 | 恢复机制 | 弹窗动作 |
|:--|:--|:--|:--|
| `WEDGED` | 本机 10ms 内 `2900099` 秒拒，请求未出手机 | 重启应用约 3 秒确定恢复（偶发等待数分钟+音频重连后 `LINK_UNWEDGED`） | 关闭 / **重启应用**（提示可去控制中心关开蓝牙） |
| `STALLED` | `sppConnect` 挂起无回调且等满 10 秒窗口 | 下一轮 `SppConnectGate` 放行一轮探测（`GATE_PROBE`）常能自愈；关开蓝牙约需 8.6s+重连 20s | 关闭 / 重启应用 / **重试** |

### 8.2 建链、超时与时序要点

- **设备页与沉降期共同时钟**（`DeviceTimeline` + `BluetoothService.markCaseSettling`）：写完入盒沉降期间，设备页「保存中」与弹窗倒计时（`POST_FLASH_GAP_MS` 25 秒）同步结束，并跨重启持久化；点击写入时不以设备页「已连接」作为门槛。
- **建链太晚自动重建**（`WriteSpec.STALE_LINK_MS` = 10 秒）：若首枪挂起导致建链耗时超过 10 秒，系统可能已自动拉回 A2DP 并引发握手后 `09 09` 无窗口超时（`-98`）；超过 10 秒主动关掉重走标准顺序（`LINK_STALE`）。
- **传输中合盖（`109017`）与合盖点写入**：传输中合盖由 `ToneStatusCodec.LID_CLOSED` 精准识别并安排后台回滚；合盖状态下发起写入若音频连回超时直接判 `EARBUD_UNREACHABLE`，不再盲试串口导致误判卡死。
- **仍待观察的偶发现象**：① 退后台较久后偶发下一条秒拒（系统侧蓝牙策略）；② 93KB 擦写阶段偶发停在 98.1%（`flushTimeout` `-98`）；③ 耳机在收尾期间自己断开音频导致后续挂起（关开蓝牙或重启应用可恢复）。
