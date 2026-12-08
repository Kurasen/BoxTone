# 蓝牙卡死与链路中断：HarmonyOS API 26.0.0 & 官网核查审计

```yaml
verified_at: 2026-12-08
verified_sdk: HarmonyOS API 26.0.0 (D:/App/DevEco Studio/sdk/default) & developer.huawei.com
baseline: v1.4.0 (main @ b33e7fa)
expires_when:
  - targetSdkVersion / compatibleSdkVersion 或 DevEco SDK 升级
  - entry/src/main/ets/services/write/ 或 NearLinkService.ets 重构
  - 新真机日志推翻本文关于固件行为或 API 限制的结论
```

> 本文对照 `v1.4.0`（原 `feat/hardening-invariants-pbt` 合入 `main` 后的线上基线）源码、本机 DevEco SDK `.d.ts` 声明及华为开发者官网最新文档核验，**用于替代既有文档中过时的能力假设，并指导 `1.4.1+` 稳定性实验**。

---

## 1. 对既有文档的勘误（SDK 26.0.0 & 官网实核）

| 项目 | 既有文档旧描述 | 实核结果（SDK `.d.ts` + 华为官网） | 实际工程边界 |
|:--|:--|:--|:--|
| **星闪数据通道** | 「星闪没有对三方开放的串口通道」（`harmonyos-api-notes.md`） | **`@hms.nearlink.dataTransfer` 自 5.1.0(18) 起已开放**（`createPort(uuid)`、`connect`、`writeData`、`on('readData')`，支持 `TransferMode.RELIABLE`、MTU 最高 65535）；`ssap` 自 5.0.1(13) 起已开放 | 限制不在鸿蒙 SDK 没开放 API，而在**耳机固件是否公开对应服务 UUID**；在真机通过 `ssap.getServices()` 探明并验证前仍只能走经典蓝牙 SPP |
| **星闪连接回调** | 「星闪连接变化没有系统回调」（`harmonyos-api-notes.md`） | **`@hms.nearlink.manager` 已有回调**：`on('connectionStateChange')`（@since 13）与 `on('acbStateChange')`（@since 18） | `NearLinkService.ets` 目前只订阅了 `onStateChange`（开关），配对连接态靠切页/回前台轮询，可改为事件驱动 |
| **`disconnectAllowedProfiles`** | 认为是「偶发连接不是本应用发起才报 `2900099`，需先认领」（`AudioLink.ets` / `harmonyos-api-notes.md`） | 官方最新文档明确：**该接口 @since 26.0.0，非系统应用必须与 `connectAllowedProfiles` 配合使用**，否则必报 `2900099`，且仅允许断开 A2DP 与 HFP | 可通过 `v1.4.0` 新增 `rel=...:adopt` 日志观察是否每次必触发认领，决定是否跳过必失败的首调 |
| **子进程隔离 SPP** | 「手机端 `childProcessManager` 报 `16000061`」（`write-engine.md`） | **仍然成立**：SDK 26.0.0 中 `startChildProcess` / `startArkChildProcess` / `startNativeChildProcess` 仍仅支持 PC/2in1 和平板；API 26 新增了 `isArkChildProcessSupported()` / `isNativeChildProcessSupported()` 预检 | 手机端依旧无法把 `sppConnect` 放进可独立强杀重拉的子进程 |

---

## 2. 仍不可在应用层 100% 根除的系统硬边界

核对本机最新 `@ohos.bluetooth.socket.d.ts`（覆盖至 `@since 26.0.0`）：

1. **`socket.sppConnect` 仍无超时参数，也无取消接口（无 `cancelConnect`）**：
   - 应用层只能加计时器拒绝上层 `Promise`，但**无法取消系统协议栈内部仍在挂起的连接请求**；这也是 `SppConnectGate` 必须禁绝并发叠发、`STALLED` 之后允许有限探测、真挂死只能靠重启应用进程或开关蓝牙复位的根本原因。
2. **经典蓝牙共享链并发竞争不可控**：
   - RFCOMM 与 A2DP/HFP 共用控制器与 ACL 链路，音乐焦点/系统自动回连/智慧生活等仍可能在写中触发 `2901054` 或 `AUDIO_RELINK`。

---

## 3. API 26.0.0 & 官网指出的高价值下一步（`1.4.1+` 排查与改造方向）

1. **`connection.onAclStateChange`（`@since 26.0.0`，代替盲等 `1000ms` 观察真断链）**
   - 文件：`@ohos.bluetooth.connection.d.ts`。`AudioLink.release()` 目前仅轮询 `a2dp.getConnectedDevices()` 掉线后硬睡 `MbbSpec.AUDIO_SETTLE_MS`（`1000ms`），无法得知底层 ACL 是否真的拆完。
   - 在 `targetSdkVersion: 26.0.0` 环境下（带 `canIUse` / 版本保护）接入 `onAclStateChange` 日志观测或辅助等待，可直接定界「发第一枪 `sppConnect` 时 ACL 是否仍活着」引起的挂起与 `2900099`。
2. **对照复测 `BULK_WRITE`（~7.8KB 整窗写）vs 小包节流写**
   - 华为官方最新并发指南明确提示：向 SPP Socket 一次性写入过大数据块或高频无间隔连写，极易塞满底层 RFCOMM 发送缓冲并挤占 ACL/音频带宽，诱发链路超时断开甚至牵连同设备其它 Profile。
   - `SppChannel.sendFrames()` 默认开启 `batchWrite = true`（把 8 帧合并成约 7.8KB 一次 `sppWriteAsync`）；需在真机做一组开关对照（整块写 vs 逐帧/小包节流），实测是否会明显降低 `2901054` 和写后第 25 秒的 `2900099` 秒拒率。
3. **追踪 12-07 日志暴露的两条业务时序冲突**
   - **`scheduleAudioRestore` 16s 撞车**：12-07 日志 `08:27:55` 出现「A2DP 曾自行连回后刚因 `cause=5` 掉线，第 16 秒恢复定时器又立刻调 `connect()`，引发 13 秒震荡并在 2 秒后触发 `fast_reject=4`」。
   - **大包 `93520B` + `confirm=silent` 后 `25s` 沉降压线**：12-07 中 3 次 `fast_reject=4` 踩在 `25.0s` 边界，而同日志两次 `LINK_UNWEDGED` 自愈落在 `sinceFlash = 51~52s`。先采集已上架 `1.4.0`（含 `FastRejectPolicy` 与 `attempts=[]`）的线上日志分布，再决定是否针对大包/`confirm=silent` 拉高沉降或扩展退避窗口。
4. **落地 `WriteJournal` 自愈 & 探明 FreeClip 2 星闪 SSAP 能力**
   - 对无法避免重启的真 `WEDGED`（与连续 2 次 `STALLED`），按 [write-recovery.md](write-recovery.md) 实现 `WriteJournal` 阅后即焚接续，把「卡死退回首页重来」缩成「点重启 3 秒回到同一音效确认框」。
   - 实机对星闪连接下的耳机调一次 `@hms.nearlink.ssap` `getServices()`，确认耳机固件是否开放除蓝牙以外的星闪控制/数传端口。
