---
project: boxtone
updated: 2026-12-08
updated_by: antigravity
branch: main
status: active
---

# 项目交接状态 (boxtone)

> 跨模型共享状态单一事实源。切换 Antigravity / Claude Code / Codex / Cursor 时优先读本文件。

## 仓库与环境
- 路径：`D:/Technology/Code/Harmony/BoxTone`
- 分支：`main` | 最新提交：`b33e7fa merge: 合入 1.4.0 协议加固、评分漏斗、FAQ 及蓝牙防误判卡死`
- 最近交接：`antigravity` (2026-12-08)

## 当前目标
锁定 v1.4.0 线上基线并同步推送远端，建立 API 26 核查审计文档与防过期机制，为 1.4.1+ 蓝牙稳定性实验提供可靠基准

## 已完成
- 提交 feat/hardening-invariants-pbt（d00eba9）并合并回 main（b33e7fa），打标 v1.4.0，并已推送至 origin/main、origin/feat/hardening-invariants-pbt 与 v1.4.0
- 对照 API 26.0.0 SDK .d.ts 与华为官网最新文档完成蓝牙稳定性和硬限制审计：新建 docs/bt-api26-stability-audit.md，更正 docs/harmonyos-api-notes.md 与 .ai-memory/DECISIONS.md（supersede dec-20261206-oom）
- 建立文档保鲜与失效规则：更新 docs/README.md（verified_at/verified_sdk/expires_when）与 AGENTS.md（SDK .d.ts 优先于 docs/，版本更新为 1.4.0）

## 进行中 / 未完成
- 文档更新待在 main 提交（或按需切 1.4.1 分支推进），之后从 main @ v1.4.0 切新分支开展 1.4.1 蓝牙稳定性改造

## 下一步（接手即做）
- 提交当前文档与记忆更新至 main 并推送 origin（可选）
- 从 main 切新分支（如 feat/bt-stability-1.4.1）开始实验：onAclStateChange 观测、7.8KB BULK_WRITE vs 小包对比、scheduleAudioRestore 避让、WriteJournal 自愈与星闪 SSAP 实测

## 阻塞与风险
- 物理与系统限制：API 26.0.0 sppConnect 仍无取消/内置超时接口，childProcessManager 手机端仍不支持
- 1.4.0 线上新版（含 FastRejectPolicy 与 attempts=[]）真机/用户日志待采集，以实测退避挽回率及 :adopt 触发率

## 关键文件与已验证命令
- docs/bt-api26-stability-audit.md
- docs/harmonyos-api-notes.md
- docs/README.md
- AGENTS.md
- .ai-memory/DECISIONS.md
- .ai-memory/LESSONS.md
- git push origin main feat/hardening-invariants-pbt v1.4.0 → 成功（b33e7fa 已同步远端）
- node tools/verify-logic.mjs → 通过（10/10）
- node tools/verify-invariants.mjs → 通过
- ./tools/dev.sh test → 通过（56/56）
