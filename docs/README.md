# BoxTone 技术文档索引

> 本目录仅保留**稳定规范**与**当前版本计划**，避免过时过程稿误导判断；历史排查流水可通过 `git log -p -- docs/<文件名>` 随时检索。

## 文档保鲜与失效规则

1. **顶部核验标记**：凡涉及系统 API 能力、错误码或参数边界的文档，顶部应写明 `verified_at`、`verified_sdk` 与 `expires_when`（触发重查条件）。
2. **禁止盲信旧文档做方案**：当出现以下任一情况时，对应文档结论自动视为**过期（待重核）**：
   - `build-profile.json5` 中的 `compatibleSdkVersion` / `targetSdkVersion` 或 DevEco SDK 升级；
   - 对应源码模块重构或出现与文档矛盾的新真机日志。
3. **冲突现场即改**：一旦对照本地 SDK `.d.ts`（`D:\App\DevEco Studio\sdk\default`）或源码发现旧文档不准确，**当场修订或删除过时段落**，并同步用 `ai-memory` 的 `supersede` 标记旧记忆条目。

## 目录

| 文档 | 定位 | 最近核验 |
|:--|:--|:--|
| [bt-api26-stability-audit.md](bt-api26-stability-audit.md) | 对照 API 26.0.0 SDK 与官网的蓝牙卡死/断链审计、旧文档勘误与 `1.4.1+` 排查项 | `2026-12-08` (API 26) |
| [harmonyos-api-notes.md](harmonyos-api-notes.md) | 鸿蒙 SDK 接口速查、盒端协议常量、签名与隐私托管实测 | `2026-12-08` (API 26) |
| [write-engine.md](write-engine.md) | 写入引擎架构、机制结论、卡死分级（`WEDGED`/`STALLED`）与已排除假设 | 随 `1.4.0` 增量复核 |
| [write-duration-gap.md](write-duration-gap.md) | 2.8 秒音效上限与擦写等待的真机实验依据 | 稳定硬件/空口实测 |
| [write-recovery.md](write-recovery.md) | 1.3.1/1.4.1 自愈规格（`WriteJournal`）、写后间隔摸底方案与待办清单 | `2026-12-07` |
| [stability-oom.md](stability-oom.md) | 1.2.1 上架 OOM 根因修复、验证清单（A5）与关键证据摘要 | `1.2.1` 留档 |
| [rating.md](rating.md) | 应用评分策略、冷却配额、本地字段与调试入口 | 随 `1.4.0` 同步 |
