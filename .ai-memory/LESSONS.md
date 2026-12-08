# Project Lessons (boxtone)

> 记录本项目构建、调试、环境坑点与可复用解法。

<!-- entry:start id=les-20261208-api-26-0-0-1-4-1 key=bt-api26-stability-audit -->
## [2026-12-08] `les-20261208-api-26-0-0-1-4-1` | API 26.0.0 蓝牙稳定性审计、硬限制与 1.4.1+ 优化方向
- **status**: `active` | **ttl**: `90` | **verified**: `2026-12-08` | **tags**: `bluetooth, api26, stability, docs` | **by**: `antigravity`
- **核验基准**：`verified_at=2026-12-08`，`verified_sdk=HarmonyOS API 26.0.0`（`D:\App\DevEco Studio\sdk\default`）+ 华为开发者官网，`baseline=v1.4.0`（`main @ b33e7fa`）。
- **已确认硬限制**：`@ohos.bluetooth.socket.d.ts` 至今仍无 `sppConnect` 取消或内置超时参数；`childProcessManager` 手机端仍不支持（仅 PC/2in1 与平板，API 26 新增 `isArkChildProcessSupported` 探测）。
- **值得纳入 `1.4.1+` 的新突破口**：
  1. `connection.onAclStateChange`（@since 26.0.0）：观察/等待物理 ACL 真正断开，取代释放音频后盲等 `1000ms`（`AUDIO_SETTLE_MS`）；
  2. `BULK_WRITE`（~7.8KB 整窗写）vs 小包节流写对照实验：华为官方指南警示无间隔大块写入易挤占 RFCOMM/ACL 并牵连其他 Profile；
  3. `disconnectAllowedProfiles`（@since 26.0.0）官方明确规定非系统应用必须配合 `connectAllowedProfiles` 使用否则必报 `2900099`；
  4. 落实 `WriteJournal` 自愈、避免 `scheduleAudioRestore` 16s 震荡撞车，以及用 `@hms.nearlink.ssap` 实测耳机星闪端口开放情况。
- **文档保鲜约定**：`docs/README.md` 与 `AGENTS.md` 已建立 `verified_at` / `verified_sdk` / `expires_when` 规则与 SDK `.d.ts` 最高事实优先级；本条设 `ttl_days: 90`。
<!-- entry:end id=les-20261208-api-26-0-0-1-4-1 -->

<!-- entry:start id=les-20261207-2900099-release key=fast-reject-transient-and-release-diag -->
## [2026-12-07] `les-20261207-2900099-release` | 无挂起 2900099 快拒退避与 release 首枪诊断摘要
- **status**: `active` | **ttl**: `180` | **verified**: `2026-12-07` | **tags**: `write-engine, bluetooth, spp` | **by**: `antigravity`
- **现象（2026-12-07 FreeClip 2 `BTFT0027` 1.3.0 非 debug 真机日志）**：5 次 `LINK_WEDGED fast_reject=4` 全部发生在 `open=[] pending=0 busy_timeout=false`、无任何 `CONNECT_HUNG` 的现场，且均于最后一个 `A2DP state=0` 后 `3936~3944ms` 早退；其中 2 次在 23~25 秒后未重启应用即 `LINK_UNWEDGED` 自行恢复（`sinceFlash` 51~52s），证明 `<150ms` `2900099` 并非总是不可逆进程级卡死。
- **治理（`FastRejectPolicy` + P0 诊断摘要）**：
  - 干净链路（`!hung && pending===0 && openCount===0 && !sawBusyTimeout && !wedgedPreviously`）突发 4 次 `<150ms` `2900099` 且剩余预算 >= `5000ms` 时，先可打断退避 `2500ms`（期间音频连回则重释放）再探一轮，避免 `3.94s` 早退；
  - 首次干净快拒失败落入 `ToneErrorReason.STALLED`（`code=3006`，弹窗保留重试+重启），仅非干净链路或连续第 2 次仍快拒才升级 `WEDGED`（`code=3005`）；
  - `AudioLink.releaseSummary()` 与 `LinkConnector` 在 `CONNECTED` / `LINK_WEDGED` / `LINK_FAST_REJECT` / `LINK_FAILED` 输出释放耗时/认领与 `(S|I)=code/ms`（不含 MAC），供 release 包直接定界 `tries=2` 与秒拒耗时。
<!-- entry:end id=les-20261207-2900099-release -->

<!-- entry:start id=les-20261207-note-70320b77 key=lesson:invariants-pbt-counterexamples -->
## [2026-12-07] `les-20261207-note-70320b77` | 模型检测与属性测试发现的协议/编解码/状态机反例与修复
- **status**: `active` | **ttl**: `180` | **verified**: `2026-12-07` | **tags**: `invariants, model-checking, pbt, codecs` | **by**: `antigravity`
在 `feat/hardening-invariants-pbt` 分支通过模型检测与属性测试定位并修复以下真实隐患：
1. `SppConnectGate.onSettled` 未校验 `inFlightSeq === seq`，乱序陈旧回调会误清 `hungOpen` 或撤掉新请求的 `probeArmed`（BFS 检出 1820 条反例，加守卫后归零）。
2. `WavCodec`：`audioFormat===1` 未校验 `bitsPerSample`，传入 `0` 导致 `decodeWavSamples` 除零 `new Float32Array(Infinity)` 抛 `RangeError`；`data` 先于 `fmt ` 会提前 `break` 失败；Float32 `NaN/Inf` 未清洗。
3. `ByteUtils.utf8` 将 4 字节代理对编成 6 字节 CESU-8，且 `MbbProtocol.tonePackage` 32B 截断会在多字节 UTF-8 中间切断。
4. `PacketAssembler` 对伪 `0x5A` 前缀在未校验 CRC 前直接 `slice(size)` 吞掉内嵌真帧，且分片重组为 `O(K^2)` 拼接；现改为索引扫描、CRC 失败仅步进 1 字节、分片数组单次 `concat`。
5. `ToneUploader` 遇到异常固件上报 `09 05` `total < packageBytes` 时可能令 `flushFull && !receivedAll`；现要求 `receivedAll` 成立后才进入 `flushFull`。
6. 本地 `hvigor test` 桩环境里 `Sha256Utils.digest` 返回空数组，单测校验 `tonePackage` 名称槽位需相对 `pkg.length - 36 - pcm.length` 定位而非固定偏移 52。
<!-- entry:end id=les-20261207-note-70320b77 -->
