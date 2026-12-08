# Project Decisions (boxtone)

> 记录本项目关键架构与技术决策。新决策推翻旧决策时必须立即 `supersede` 或标记 `superseded`。

<!-- entry:start id=dec-20261208-api-26-oom key=arch:bt-nearlink-oom-guard-v2 -->
## [2026-12-08] `dec-20261208-api-26-oom` | 蓝牙/星闪能力边界（API 26 实核）与附近设备 OOM 防护机制
- **status**: `active` | **ttl**: `90` | **verified**: `2026-12-08` | **tags**: `bluetooth, nearlink, stability, oom, api26` | **by**: `antigravity` | **supersedes**: `dec-20261206-oom`
- **星闪与经典蓝牙分工（已对照 SDK 26.0.0 更新）**：`@hms.nearlink.dataTransfer`（5.1.0(18) 起）与 `@hms.nearlink.ssap`（5.0.1(13) 起）已在 SDK 开放数传端口与类 GATT API，且 `@hms.nearlink.manager` 已有 `connectionStateChange`（@since 13）与 `acbStateChange`（@since 18）回调；但当前耳机固件是否开放星闪服务 UUID 尚未实测确认，因此 `NearLinkService` 现仍只识别星闪音频连接（目前仅订阅开关变更、靠刷新同步，待改事件驱动），写入仍走经典蓝牙 SPP。
- **附近设备扫描隔离（1.2.1 OOM 根因修复）**：`BluetoothService.onDeviceFound` 只接收本应用主动 `startScan → stopScan` 窗口期内的发现结果（上限 `NEARBY_MAX = 50`、`400ms` 合批通知、`cloneSnapshot` 刷新），丢弃系统蓝牙设置页等外部扫描广播（防止虚拟 MAC 失效导致 `DeviceRow` 无限累积至 386MB JS Heap OOM）。
- **运行时内存监测**：`MemProbe` 驻留全版本（组件挂载计数 `MEM_DUP` 哨兵、`MEM_SAMPLE` 在 debug 每 30s / release 仅在突增 16MB 或超限 50% 时落盘、debug 额外运行 `WeakRef` 5 分钟延迟回收审计）。
- **依据**：`docs/bt-api26-stability-audit.md`、`docs/harmonyos-api-notes.md`、`docs/stability-oom.md`、`BluetoothService.ets`、`NearLinkService.ets`、`MemProbe.ets`。
<!-- entry:end id=dec-20261208-api-26-oom -->

<!-- entry:start id=dec-20261206-note-a8f20087 key=arch:rating-and-feedback-boundary -->
## [2026-12-06] `dec-20261206-note-a8f20087` | 应用评分策略边界与反馈上报降级方案（已部分被 `dec-20261207-rating-funnel` 替代）
- **status**: `superseded` | **ttl**: `0` | **verified**: `2026-12-06` | **tags**: `rating, feedback, product-policy` | **by**: `antigravity`
- **系统评分弹窗（`RatingService`）**：原策略要求 4 条件（30 天冷却 + `write_success_count >= 2` + `first_use_at` 满 72 小时 + 24 小时无串口卡死）且仅在自定义写入弹窗点完成时触发；因低频工具应用用户极少在第 3 天后再次写入，已被 `dec-20261207-rating-funnel` 替代。
- **反馈通道边界**：参见 `dec-20261207-rating-funnel` 保留结论。
- **依据**：`docs/rating.md`、`services/RatingService.ets`、`services/FeedbackApiService.ets`、`server/feedback-server.mjs`。
<!-- entry:end id=dec-20261206-note-a8f20087 -->

<!-- entry:start id=dec-20261207-rating-funnel key=arch:rating-and-feedback-boundary-v2 -->
## [2026-12-07] `dec-20261207-rating-funnel` | 低频工具向应用评分漏斗策略与反馈通道边界
- **status**: `active` | **ttl**: `0` | **verified**: `2026-12-07` | **tags**: `rating, feedback, product-policy` | **by**: `antigravity`
- **系统评分弹窗（`RatingService`）**：仍坚持只使用 `@kit.AppGalleryKit` 的 `commentManager.showCommentDialog`、不自绘二段式诱导框；针对低频使用特征调整为 `MIN_WRITES = 1`、移除 72 小时等待门槛、保留 `WEDGED`/`STALLED` 24 小时静默防差评窗口，并在自定义写入（含侧滑关闭 `DONE`）/内置切换完成（跳过首次未确认 `unconfirmed`）、回访生成/导出/切页签（距首次使用满 1 小时）、个人中心直显入口（原生弹窗优先、失败兜底市场链接）三个层面触达。展示后阶梯冷却：首次 3 天（`rating_ask_count`）、后续 30 天；临时错误 1 天、未登录账号 7 天、已评/配额 30 天、一年内已评 365 天。评分 5 个字段均不进 `.boxtone` 备份。
- **反馈通道边界**：`FeedbackApiConfig.ENDPOINT` 当前置空停用，客户端 `FeedbackService` 自动退回系统分享；`server/feedback-server.mjs` 作为独立腾讯云 SCF 邮件中继保留在仓库中。
- **依据**：`docs/rating.md`、`services/RatingService.ets`、`services/SettingsService.ets`、`components/WritePanel.ets`、`pages/Index.ets`、`pages/main/TonePage.ets`、`pages/settings/ProfilePage.ets`。
<!-- entry:end id=dec-20261207-rating-funnel -->

<!-- entry:start id=dec-20261206-ui-743c6e84 key=arch:privacy-ui-signing-boundary -->
## [2026-12-06] `dec-20261206-ui-743c6e84` | 隐私合规两阶段初始化、UI 材质与签名混淆边界
- **status**: `active` | **ttl**: `0` | **verified**: `2026-12-06` | **tags**: `privacy, ui, signing, obfuscation` | **by**: `antigravity`
- **隐私冷启动两阶段闸门**：`EntryAbility.onCreate` 仅初始化本地基础能力（`AppEnv`、`LogService`、`MemProbe`、`WriteGuard.attach`、`LanguageService`、`SettingsService`、`ThemeService`），严禁读取设备与库数据；`Index.onPageShow` 由 `PrivacyConsentService` 拉起 AGC 全模式托管弹窗（不自绘同意按钮、不设超时、不可用时不放行市场包），放行后经 `AppBootstrap.init` 逐个容错初始化 `ToneRepositoryService`、`BluetoothService`、`FeedbackService` 与 `SelfCheckService.runIfDebug`。
- **UI 材质与深浅色边界**：底栏使用闭源 `@kit.UIDesignKit` 的 `HdsTabs` + `hdsMaterial` 能力分级（故不可用开源 OpenHarmony SDK 构建）；卡片/按钮因 `systemMaterial` 不生效而采用 `GlassCard` 半透明背景 + 光斑模拟；冷启动外观不一致时由 `Index` 的 `animateTo` 遮罩衔接（不用 `.transition`），且 `onConfigurationUpdate` 内严禁再调 `setColorMode`。
- **签名与混淆边界**：`hvigorfile.ts`（`boxtoneSigning` 插件）从 `signing/` 读取本机密码文件并用同级 `material/` 做 AES-128-GCM 加密后内存注入，支持 `BOX_SIGN` 与 `buildMode` 解耦（`release debug` 包 `AppEnv.isDebug()` 为 `false` 且可侧载验证）；`entry/build-profile.json5` 当前关闭 release 混淆（`obfuscation.enable = false`），但 `entry/obfuscation-rules.txt` 必须保留 `libaudiodec.so` 导出符号与外部 JSON 键名，由 `tools/check-release.sh static` 在 CI 守护。
- **依据**：`docs/harmonyos-api-notes.md`、`EntryAbility.ets`、`AppBootstrap.ets`、`PrivacyConsentService.ets`、`hvigorfile.ts`、`entry/obfuscation-rules.txt`。
<!-- entry:end id=dec-20261206-ui-743c6e84 -->

<!-- entry:start id=dec-20261206-oom key=arch:bt-nearlink-oom-guard -->
## [2026-12-08] `dec-20261206-oom` | 蓝牙/星闪状态边界与附近设备 OOM 防护机制
- **status**: `superseded` | **ttl**: `0` | **verified**: `2026-12-06` | **tags**: `bluetooth, nearlink, stability, oom` | **by**: `antigravity` | **superseded_by**: `dec-20261208-api-26-oom` | **reason**: 修正「星闪无开放数据通道/无系统回调」的过时描述，与 SDK 26.0.0 `.d.ts` 及 docs/harmonyos-api-notes.md 对齐
- **星闪与经典蓝牙分工**：`NearLinkService`（`@hms.nearlink.manager`，API 23+）仅用于补充识别星闪音频连接状态并在 `CaseWriteService.checkLink` 提前拦截提示切换经典蓝牙；星闪无三方开放串口通道，所有写入走经典蓝牙 SPP。因星闪连接变化无系统回调，必须在 `onForeground` 与切到设备页时主动刷新。
- **附近设备扫描隔离（1.2.1 OOM 根因修复）**：`BluetoothService.onDeviceFound` 只接收本应用主动 `startScan → stopScan` 窗口期内的发现结果（上限 `NEARBY_MAX = 50`、`400ms` 合批通知、`cloneSnapshot` 刷新），丢弃系统蓝牙设置页等外部扫描广播（防止虚拟 MAC 失效导致 `DeviceRow` 无限累积至 386MB JS Heap OOM）。
- **运行时内存监测**：`MemProbe` 驻留全版本（组件挂载计数 `MEM_DUP` 哨兵、`MEM_SAMPLE` 在 debug 每 30s / release 仅在突增 16MB 或超限 50% 时落盘、debug 额外运行 `WeakRef` 5 分钟延迟回收审计）。
- **依据**：`docs/stability-oom.md`、`docs/harmonyos-api-notes.md`、`BluetoothService.ets`、`NearLinkService.ets`、`MemProbe.ets`。
<!-- entry:end id=dec-20261206-oom -->

<!-- entry:start id=dec-20261206-16700hz-2-8s key=arch:audio-spec-and-codec -->
## [2026-12-06] `dec-20261206-16700hz-2-8s` | 音频格式规格（16700Hz / 2.8s）与双路径编解码边界
- **status**: `active` | **ttl**: `0` | **verified**: `2026-12-06` | **tags**: `audio, ndk, protocol` | **by**: `antigravity`
- **盒端音频规格与上限**：Signed 16-bit LE 单声道无头 RAW PCM，标定采样率 **16700Hz**（16000Hz 会导致音高偏高约一个半音），写入自定义槽位 `100`（`TONE_CUSTOM_ID`，100–179 区间；43 号预置槽位容量更小）。写入上限锁定 **2.8s / 93520B**（`ToneSpec.MAX_SECONDS` / `MAX_BYTES`；导入/备份兼容 `MAX_IMPORT_BYTES = 192000B`）。
- **上限依据与已否决提速路线**：鸿蒙 SPP 协议栈实测固定 `480B / 20ms ≈ 23KB/s`（无应用层修改 L2CAP MTU/间隔接口），单条 >106KB（3.2s）时耳机擦写第二阶段会失去响应；盲发预写、分包协商、`applyChunkSizeHint` 放大、BLE GATT、L2CAP PSM 直连均已真机证伪。
- **双路径解码与试听边界**：`AudioSourceService` 分流——WAV 由 ArkTS `WavCodec`/`WavDecodeTask` 解析，其余格式（MP3/M4A/AAC/FLAC/OGG/AMR）通过 NDK `libaudiodec.so`（`audiodec.cpp`：`AVSource + AVDemuxer + AudioCodec`，强制 `OH_MD_KEY_ENABLE_SYNC_MODE = 1`，`napi_create_async_work` 异步解码，静态链接 `OHOS_STL=c++_static`）；`AudioConvertService` 用查表 Blackman 窗 sinc 重采样；`AudioPlayService` 原声走 `AVPlayer`，盒音走 `AudioRenderer`（48kHz 升采样并短时复用实例）。
- **依据**：`README.md`、`docs/write-duration-gap.md`、`docs/harmonyos-api-notes.md`、`AppConstants.ets`、`AudioSourceService.ets`、`AudioPlayService.ets`。
<!-- entry:end id=dec-20261206-16700hz-2-8s -->

<!-- entry:start id=dec-20261206-spp key=arch:spp-connect-gate-policy -->
## [2026-12-06] `dec-20261206-spp` | SPP 建链闸门、音频协调与卡死分级策略
- **status**: `active` | **ttl**: `0` | **verified**: `2026-12-06` | **tags**: `bluetooth, spp, state-machine` | **by**: `antigravity`
- **进程级建链闸门（`SppConnectGate`）**：鸿蒙无取消在飞 `socket.sppConnect` 的接口。闸门用单调请求号绑定 `inFlightSeq` 与 `hungSeq`（防陈年迟到回调误清状态）：飞行中抛 `GATE_BUSY`（同参数退避 200ms 重试一次），挂起等满 `HUNG_CONNECT_WAIT_MS`（10s）后通过 `armProbe()` 放行**一轮探测**；探测遇 `FAST_REJECT_MS`（150ms）内 `2900099` 秒拒或再次挂起立即关闸。
- **链路协商与沉降时钟（`LinkConnector` / `AudioLink` / `DeviceTimeline`）**：写后强制等满 `POST_FLASH_GAP_MS`（25s，不因 A2DP 重连提前放行）且跨进程重启持久化，并与设备页 `BluetoothService.markCaseSettling` 共用时钟；`AudioLink` 对非本应用建立的 A2DP 连接先 `connectAllowedProfiles` 认领等 250ms 再 `disconnectAllowedProfiles`（绕开 `2900099`）；串口以 `secure: false` 优先、以 `rxCount`/`probeAlive` 判活（不用 `socket.isConnected`），建链耗时超过 `STALE_LINK_MS`（10s）主动关闭重建。
- **卡死分级**：`WEDGED`（3005，本机秒拒）引导重启应用；`STALLED`（3006，挂起无回调）允许重试或重启应用。
- **已排除路线（Negative Results）**：`secure: true` 优先、`disconnect` 后等 2 秒再连、`childProcessManager` 子进程隔离串口（手机端报 `16000061`）、HFP 残留导致挂起假设、`socket.isConnected` 预检半死链路。
- **依据**：`docs/write-engine.md`、`services/write/SppConnectGate.ets`、`services/write/LinkConnector.ets`、`services/write/WriteSpec.ets`、`git b2b7957`。
<!-- entry:end id=dec-20261206-spp -->

<!-- entry:start id=dec-20261206-note-a0f31c88 key=arch:write-engine-boundary -->
## [2026-12-06] `dec-20261206-note-a0f31c88` | 写入引擎单向分层与串行队列边界
- **status**: `active` | **ttl**: `0` | **verified**: `2026-12-06` | **tags**: `architecture, write-engine, module-boundary` | **by**: `antigravity`
- **门面与单向依赖链**：页面只调 `CaseWriteService`（前置检查、读 PCM、把 `ToneError` 翻译为 `WriteResult`/`WriteCode`）；写入引擎内部严格单向依赖：`CaseWriteService → WriteEngine → (LinkConnector, MbbSession, ToneUploader) → SppChannel → PacketInbox`。
- **进程级串行队列**：`WriteEngine` 内 `SerialQueue` 串行化所有串口操作（写入、恢复默认、切换内置、后台失败回滚），从结构上消除「回滚抢串口 / 保活帧插队」交错；用户发起新操作时立即放弃待执行的后台回滚。
- **可测试纯逻辑剥离**：`ToneUploader`（依赖 `UploadPort` 接口）与 `SppConnectGate` 不直接耦合蓝牙 Kit，可在 `WriteEngine.test.ets` 中脱离真机运行。
- **系统级后台保活与限频**：`WriteGuard` 申请蓝牙长时任务（`BackgroundMode.BLUETOOTH_INTERACTION`，失败时兜底短时任务 `requestSuspendDelay`）+ 屏幕常亮（`setWindowKeepScreenOn`），防止退后台超过 ~5 秒后系统管控蓝牙栈引发下一次 `2900099`；`ProgressGate` 按 `120ms` 限频进度回调以免主线程重绘阻塞 `sppRead`。
- **依据**：`docs/write-engine.md`、`services/CaseWriteService.ets`、`services/write/WriteEngine.ets`、`services/write/WriteGuard.ets`。
<!-- entry:end id=dec-20261206-note-a0f31c88 -->
