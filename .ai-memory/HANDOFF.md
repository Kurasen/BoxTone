---
project: boxtone
updated: 2026-12-07
updated_by: antigravity
branch: feat/hardening-invariants-pbt
status: active
---

# 项目交接状态 (boxtone)

> 跨模型共享状态单一事实源。切换 Antigravity / Claude Code / Codex / Cursor 时优先读本文件。

## 仓库与环境
- 路径：`D:/Technology/Code/Harmony/BoxTone`
- 分支：`feat/hardening-invariants-pbt` | 最新提交：`bd21e0c Update`
- 最近交接：`antigravity` (2026-12-07)

## 当前目标
在真实工程边界内完成状态机/协议不变量验证、热路径与评分漏斗优化，并基于 2026-12-07 真机日志修复无挂起 2900099 早退判 WEDGED 与 release 诊断盲区

## 已完成
- 新建分支 feat/hardening-invariants-pbt 并保持 main 原始提交不动
- 完成状态机反例修复：SppConnectGate.onSettled 陈旧 seq 守卫、ToneUploader 异常 09 05 早满守卫、audiodec.cpp 按单调 taskId 隔离取消与进度归属
- 完成编解码与 UI 热路径优化及全量 PBT / BFS 不变量证明与应用评分漏斗/FAQ 页完善
- 分析 2026-12-07 3 份真机诊断日志并落地 P0+P1：新增 FastRejectPolicy（干净链路 2.5s 可打断退避 + 首次归为可重试 STALLED、二次或脏链路才升 WEDGED）、SppChannel.pendingCount/openCount、AudioLink.releaseSummary() 与 LinkConnector release 级 (S|I)=code/ms 摘要（不含 MAC）
- 补充 FastRejectPolicy 闭环 BFS（verify-invariants.mjs：377 检查/14 状态 0 违例）、WriteEngine.test.ets 3 条单测/属性测试及 docs/write-recovery.md 状态同步

## 进行中 / 未完成
- 分支 feat/hardening-invariants-pbt 待真机验证（hdc install dist/boxtone-release-debug.hap）并决定是否合入 main

## 下一步（接手即做）
- 真机侧载 dist/boxtone-release-debug.hap 复测 FreeClip 2 连续写入：确认 release 日志出现 rel=... 与 attempts=[(S|I)=code/ms,...]，以及无挂起 2900099 突发时不再在 3.94s 误报不可恢复 WEDGED
- 审阅 git diff 后决定是否将 feat/hardening-invariants-pbt 合入 main

## 阻塞与风险
- 物理与系统限制不可突破 100x：HarmonyOS 蓝牙 SPP 固定 480B/20ms 且写后擦写沉降需等 POST_FLASH_GAP_MS=25000ms
- 删除一半代码不可行：当前在不裁撤功能的前提下已完成可控精简与热路径加速
- FastRejectPolicy 与 release 首枪诊断摘要尚未做实机回归（可用 dist/boxtone-release-debug.hap 侧载复测，以实机 logs 检验 backoff 与 attempts=[] 输出）

## 关键文件与已验证命令
- entry/src/main/ets/services/write/FastRejectPolicy.ets
- entry/src/main/ets/services/write/LinkConnector.ets
- entry/src/main/ets/services/write/AudioLink.ets
- entry/src/main/ets/services/write/SppChannel.ets
- entry/src/main/ets/services/write/WriteSpec.ets
- entry/src/main/ets/common/i18n/StringsZh.ets
- entry/src/main/ets/common/i18n/StringsEn.ets
- docs/write-recovery.md
- tools/verify-invariants.mjs
- entry/src/test/WriteEngine.test.ets
- node tools/verify-logic.mjs → 通过（10/10）
- node tools/verify-invariants.mjs → 通过（SppConnectGate strict=286/ooo=286 0 违例，LinkConnector 闭环 885 转移/117 状态 0 违例，FastRejectPolicy 闭环 377 检查/14 状态 0 违例）
- C:\Program Files\Git\bin\bash.exe -lc './tools/check-release.sh static' → 通过
- C:\Program Files\Git\bin\bash.exe -lc './tools/dev.sh test' → 通过（Tests run: 56, Failure: 0, Error: 0, Pass: 56, Ignore: 0）
- C:\Program Files\Git\bin\bash.exe -lc './tools/dev.sh build' → 通过（dist/boxtone-debug-debug.hap, 4.4M）
- C:\Program Files\Git\bin\bash.exe -lc './tools/dev.sh build release debug' → 通过（dist/boxtone-release-debug.hap, 2.4M）
