# 稳定性：1.2.1 上架测试 OOM（JS Crash + 内存泄漏）

> **状态**：根因已定位并修复，已随 1.3.0 合入 `main` 并完成真机与 release 验证；待 1.3.0 上架确认。
> 本文保留结论、诊断工具与发版验证清单；早期排查过程流水见 `git log -p -- docs/stability-oom.md`。

---

## 1. 现象

- 11-26 华为上架稳定性测试（Pura 80 Pro+ / Ultra，HarmonyOS 6.1.1.120，包 1.2.1 `1000201`，构建自 `main@4a46b638`）。
- JS 堆 53 分钟线性涨到 386MB（上限），回前台 `OnShow → setActiveInternal → propagateToChildren` 遍历组件树时 `OutOfMemoryError`（崩溃栈 `TonePage.ets:917`）；进程 RSS 4.9GB，报 JS_LEAK、PSS_MEMORY 与 JS Crash。

---

## 2. 根因

**「附近设备」列表无上限增长，不是传统意义的泄漏**——这些 `DeviceRow` 一直挂在设备页上，属于活对象（Full GC 后存活率 97%）。

1. 设备页订阅 `connection.on('bluetoothDeviceFind')`，回调不区分扫描来源，收到即加入 `nearbyDevices`；
2. 测试反复进出「系统设置 → 蓝牙」，**系统页的扫描结果同样推给本应用**（实测本应用未扫描时 30 轮收到 45 条）；
3. 无 `GET_BLUETOOTH_PEERS_MAC` 权限时回调给虚拟地址，测试机房每次扫描都换新地址，按 `deviceId` 去重失效；
4. 列表无上限，`Scroll + ForEach` 一次性全量建行，后台冻结后回前台补建，50 分钟累计约 1.2 万行（每行约 30KB JS 堆、约 399KB RSS）。

---

## 3. 修复

| 位置 | 改动 | 针对 |
|:--|:--|:--|
| `BluetoothService.onDeviceFound` | 只收本应用 `startScan → stopScan` 期间的结果，其余计数后丢弃 | **根因** |
| 同上 | `NEARBY_MAX = 50`；400ms 合批通知；改快照前 `cloneSnapshot`；保存并清理扫描定时器 | 兜底；减少重建 |
| `DevicePage` | 拿到真实蓝牙状态前不画权限卡 | 冷启动闪烁 |
| `TonePage` | 隐私放行监听触发后真正 `EventBus.off` | 页面被 EventBus 永久持有 |
| `AudioPlayService` | `playFile` 核对播放代号，被取代/失败时释放 AVPlayer 与句柄；并发共用 `rendererPending` | 原生资源泄漏 |
| `Index` | `tabsController.preloadItems()` 挂 `.catch` | 未处理的 rejection |

---

## 4. 验证摘要

| 项 | 结果 |
|:--|:--|
| 真机反复进出系统蓝牙页 30 轮 | 45 条非本应用扫描结果全部丢弃，JS 堆 10~11MB 平稳 |
| 模拟①：非本应用扫描 500 台（随机地址） | 全部丢弃，设备行不变（`SIM_FOREIGN`） |
| 模拟②：本应用扫描中涌入 500 台 | 停在 50 行上限（`SIM_OWN`） |
| 前后台 100 轮 / 切页签 200 次 / 切内置音效 100 次 | 无持续增长，32 个延迟销毁实例在 1~3 分钟内全部回收 |
| 1.3.0 release 包真机 8 连写 | 8/8 成功，201 条全 `[I]` 零 `[D]` 零错误 |

---

## 5. 留在代码里的诊断与工具

| 名称 | 生效 | 说明 |
|:--|:--|:--|
| `MemProbe` 页面级计数 | 都有 | `Index`、四个页签页、浮层；超预期记 `MEM_DUP` |
| `DeviceRow` 哨兵 | 都有 | 同时存活超 100 行记 `MEM_DUP`（正常最多已配对 + 50） |
| `MEM_SAMPLE` | debug 30s / release 按阈值 | release 仅在堆涨 16MB 或超上限一半时记录 |
| `MEM_AUDIT / MEM_RETAINED / MEM_LEAK_CONFIRMED` | debug | 卸载留 `WeakRef`，GC 后复查（5 分钟未收记 `MEM_RETAINED`） |
| `DEVICE_FOUND_IGNORED` / `SCAN_SUMMARY` | 都有 | 记录被丢弃的外部扫描与本应用扫描统计 |
| 调试菜单「模拟机房①②」「立即采样并检查泄漏」 | debug | 入口：「我的」连点版本号 3 次 |
| `tools/mem-repro.sh [轮数] [前台秒] [后台秒] [home\|settings]` | — | hdc 驱动前后台 / 系统蓝牙页循环测试 |

---

## 6. 遗留（1.3.1 非阻塞优化项）

- `DevicePage` 的 `ForEach` 键含连接状态，写入期间 A2DP 切换会触发单行重建（每次约 6 次，总量极小）。
- `TonePage` 的 `@State source` 带整段 PCM，V1 会套代理；建议移到普通字段。

---

## 7. 关键证据摘要（原附录 A7 / A8 / A9 / A10 结论）

- **根因证据链（A7）**：现场 885MB hilog 中 `ImageLoadSuccess ic_tab_device` 达 12,280 次，每次进出系统蓝牙页（`OnScanModeChanged mode:4 → mode:1` 共 212 对）回前台后新增 37~85 行 `DeviceRow`，而应用仅主动扫描 2 次、已配对为 0。
- **延迟回收并非泄漏（A8）**：`GlassCard`、`DeviceRow` 等卸载实例在老生代 GC 后 1~3 分钟全部回收，故 `RETAINED_AFTER_MS` 由 60 秒调整为 5 分钟。
- **本地模拟 500 台随机地址（A9）**：`SIM_FOREIGN` 全丢弃、`SIM_OWN` 封顶 50 行；旧逻辑对照 1,200 行线性涨至每行 ~33KB JS / ~408–430KB RSS（与现场 30KB / 399KB 在 10% 内吻合），清空后全部回收。
- **行原生内存拆分（A10）**：单行约 378KB 原生内存均匀分布在普通 ArkUI 布局（文字排版占 62%、按钮 19%、SVG 图标 11%）；有 50 行上限后峰值约 19MB，不做界面重构。

---

## A5. 发版验证清单（含 1.3.0 实测记录）

1. **构建**：`./tools/dev.sh test` 全绿后，分别验证 debug 与 release 构建。
2. **debug 包自测**：进出系统蓝牙设置、切页签、扫描、切音效，确认 `MEM_DUP` / `MEM_LEAK` 为零且堆平稳。
3. **OOM 快照**：若测试平台报 OOM，从「日志文件」页签下载 `heapsnapshot` 用 DevEco Profiler 查引用链。
4. **sourcemap**：上架包对应的 `sourceMaps.map` 必须留档并上传 AGC 崩溃服务，否则崩溃栈报 `Cannot get SourceMap info`。
5. **release 包真机验证（送测前必做）**：当前 `entry/build-profile.json5` 中 `release` 的 `obfuscation.ruleOptions.enable` 为 `false`（若后续开启混淆必须重测）。用 `release` 编译 + `debug` 签名侧载（发布证书无法侧载 `9568322`）：
   ```bash
   ./tools/dev.sh build release debug
   ./tools/dev.sh install && ./tools/dev.sh run && ./tools/dev.sh log
   ```
   注意：`applicationInfo.debug` 由 `buildMode` 决定而非签名决定（`bm dump` 实测 `appProvisionType: "debug"` 时 `"debug": false`），因此 `release debug` 下 `AppEnv.isDebug()` 为 `false`，用于验证：
   - **完整写入与日志导出**：确认 release 编译下协议常量、`AppStorageKey`、i18n 文案正常；
   - **生产隔离验证**：确认「我的」连点版本号 3 次**毫无反应**，且日志 `[D]` 条数为 `0`（调试菜单与 `[D]` 日志需切回 `./tools/dev.sh build` 测试）。

   **1.3.0 实测与留档（2026-12-01）**：
   - 真发布签名包实测 8 连写 8/8 成功、201 条全 `[I]` 零 `[D]`；`release debug` 包重装启动后 `bm dump` 确认为 `appProvisionType: "debug"` / `"debug": false`，`hilog` 零 `[D]` 行。
   - 冻结产物：`boxtone-release-release.hap`（2,362,859 字节，SHA256 `8D12C3DE…`）与 `boxtone-1.3.0-release-sourceMaps.map`（859,669 字节，SHA256 `DD326DB7…`）。**以仓库外留档为准，并同步上传 AGC**（`dist/` 会被后续构建覆盖）。
