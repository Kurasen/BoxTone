# BoxTone Engineering Guide

> Unified project guide shared across Codex, Antigravity, Claude Code, and Cursor.

<!-- ai-memory:start -->
## Shared Project Memory (`.ai-memory/`)
- 换模型/恢复上下文先看 `.ai-memory/HANDOFF.md`。
- 关键选型与踩坑按需查/记入 `.ai-memory/DECISIONS.md` 与 `.ai-memory/LESSONS.md`（或用 `ai-memory` MCP）。
- 推翻旧决策时同步标注 `superseded`，保持有效缓存整洁。
<!-- ai-memory:end -->

## Source-of-Truth Priority & `docs/` Sync
- **事实优先级**：**本地 DevEco SDK `.d.ts` + 源码与现行校验/测试（如 `entry/src/`、`tools/verify-invariants.mjs`） > `.ai-memory/HANDOFF.md` > `docs/`**；若 `docs/` 与代码实现或本地 SDK 声明冲突，一律以 SDK/代码为准，不得沿用过时文档做技术决策。
- **防过期约定**：`docs/` 按需查阅、不默认全量注入；引用涉及系统能力或硬限制的文档时先检查顶部 `verified_at` / `verified_sdk` / `expires_when`（见 `docs/README.md`）。修改已文档化模块、升级 SDK 或合入 `main` 时，同步更新/删改对应 `docs/`，并用 `ai-memory` `supersede` 废止旧记忆。

## Project Overview

- **盒音工坊 · BoxTone** (`com.boxtone.audiokit`): HarmonyOS Stage-mode app for customizing Huawei earbuds charging-case opening tones over classic Bluetooth SPP (MBB `0x09` protocol family).
- **Versions & SDK**: `AppScope/app.json5` defines `versionName: "1.4.0"` (`versionCode: 1000400`); `build-profile.json5` sets `compatibleSdkVersion: "6.1.0(23)"`, `targetSdkVersion: "26.0.0"`, `runtimeOS: "HarmonyOS"`.
- **Toolchain requirement**: Requires DevEco Studio + HarmonyOS SDK (bottom floating bar uses closed-source `@kit.UIDesignKit`, unavailable in open-source OpenHarmony SDK). ABI is `arm64-v8a` for `release`, and `arm64-v8a` + `x86_64` for `debug`.

## Directory Structure

```text
BoxTone/
├── AppScope/app.json5                  # bundleName (com.boxtone.audiokit), versionName/versionCode
├── build-profile.json5                 # Root signingConfigs (debug/release), products, buildModeSet
├── hvigorfile.ts                       # Root hvigor plugin `boxtoneSigning` (encrypts & injects passwords)
├── entry/
│   ├── build-profile.json5             # CMake args (-DOHOS_STL=c++_static), ABI filters, obfuscation toggle
│   ├── obfuscation-rules.txt           # ArkGuard keep rules (NAPI symbols + external JSON keys)
│   ├── hvigorfile.ts                   # Module hapTasks
│   ├── oh-package.json5                # Local dep libaudiodec.so + devDep @ohos/hypium
│   └── src/
│       ├── main/
│       │   ├── module.json5            # EntryAbility, permissions, backgroundModes (bluetoothInteraction)
│       │   ├── cpp/                    # Native NDK audio decoder (`audiodec.cpp`, `CMakeLists.txt`, `types/libaudiodec/index.d.ts`)
│       │   ├── resources/              # base / dark / en_US / rawfile (9 built-in .wav tones)
│       │   └── ets/
│       │       ├── entryability/       # `EntryAbility.ets` (pre-consent base init + lifecycle hooks)
│       │       ├── pages/              # `Index.ets`, `main/` (Tone/Library/Device), `settings/` (Profile/Backup/Log/Feedback/SupportedDevices/Changelog)
│       │       ├── components/         # Shared UI (`WritePanel`, `WaveformView`, `GlassCard`, `DeviceRow`, `ToneCard`, etc.)
│       │       ├── models/             # `ToneModel.ets`, `DeviceModel.ets`, `LogModel.ets`
│       │       ├── common/             # `constants/` (App/Theme/ToneCatalog), `i18n/`, `utils/` (AppEnv, AppRestart, Logger, MemProbe, EventBus, ByteUtils, Sha256Utils...)
│       │       └── services/           # Business services (`AppBootstrap`, `PrivacyConsentService`, `BluetoothService`, `NearLinkService`, `CaseWriteService`, `Audio*`, `Tone*`, `RatingService`, `SelfCheckService`...)
│       │           ├── audio/          # `WavCodec`, `WavDecodeTask`, `BuiltinDecodeTask`, `ConvertTask`, `ImportControl`
│       │           ├── bluetooth/      # `MbbProtocol`, `ToneTypes`
│       │           └── write/          # `WriteEngine`, `WriteTask`, `WriteGuard`, `LinkConnector`, `SppConnectGate`, `AudioLink`, `SppChannel`, `PacketInbox`, `MbbSession`, `ToneUploader`, `DeviceTimeline`, `SppErrors`, `WriteTypes`, `WriteSpec`
│       └── test/                       # Hypium tests (`List.test.ets`, `LocalUnit.test.ets`, `WriteEngine.test.ets`)
├── docs/                               # Stable specs & current plans (indexed by `docs/README.md`)
├── tools/                              # `dev.sh`, `check-release.sh`, `verify-logic.mjs`, `mem-repro.sh`, `check-sensitive-staged.ps1`
├── server/                             # Standalone feedback email relay (`feedback-server.mjs`, SCF bootstrap)
├── signing/                            # Gitignored local debug/release certs, material/, and password files
└── dist/                               # Gitignored HAP outputs (`boxtone-<buildMode>-<sign>.hap`, `.last-build`) & release sourcemap
```

## Build, Signing, Test & Check Commands

> **Windows shell note**: Repository shell scripts (`build.sh`, `tools/dev.sh`, `tools/check-release.sh`) target bash. On Windows without a WSL distro, run them via Git Bash (`"C:\Program Files\Git\bin\bash.exe" -lc "<cmd>"`). Repo does not commit `./hvigorw`; `dev.sh` / `build.sh` locate DevEco's Node + `hvigorw.js` via `DEVECO_HOME` (default `D:/App/DevEco Studio`) and `DEVECO_SDK_HOME` (default `$DEVECO_HOME/sdk`).

### Build & Device Loop (`build.sh` / `tools/dev.sh`)

```bash
./build.sh check                        # Precheck SDK hints, required manifests, media refs, .ets count
./build.sh                              # Precheck + build debug HAP
./build.sh clean                        # Remove entry/build, build, .hvigor, .cxx

./tools/dev.sh                          # Build debug -> install -> run -> tail hilog
./tools/dev.sh build                    # Build debug HAP + debug sign -> dist/boxtone-debug-debug.hap
./tools/dev.sh build release            # Build release HAP + release sign -> dist/boxtone-release-release.hap (market only; cannot hdc install)
./tools/dev.sh build release debug      # Build release compile + debug sign -> dist/boxtone-release-debug.hap (sideloadable; verifies release behavior & AppEnv.isDebug()===false)

./tools/dev.sh install                  # Install dist/.last-build (auto-falls back from *-release.hap to *-debug.hap)
./tools/dev.sh reinstall                # Uninstall com.boxtone.audiokit (clears data) then install; required when switching signing certs
./tools/dev.sh run                      # Launch EntryAbility
./tools/dev.sh stop                     # Force-stop app
./tools/dev.sh log                      # Stream hilog filtered by BoxTone|JSAPP|jscrash
./tools/dev.sh devices                  # List connected hdc targets + cached wireless target (tools/.hdc-target)
./tools/dev.sh reconnect                # Reconnect wireless debugging (env: BOX_HDC_TARGET, BOX_HDC_RETRY)
```

Direct `hvigor` invocation (when bypassing wrapper scripts):

```bash
BOX_SIGN=debug "$DEVECO_HOME/tools/node/node.exe" "$DEVECO_HOME/tools/hvigor/bin/hvigorw.js" \
  --mode module -p product=default -p buildMode=debug -p requiredDeviceType=phone assembleHap --no-daemon
```

### Signing Mechanism (`hvigorfile.ts` + `build-profile.json5`)

- `build-profile.json5` intentionally leaves `storePassword` and `keyPassword` empty.
- Root `hvigorfile.ts` (`boxtoneSigning` plugin) selects `debug` or `release` profile from `BOX_SIGN` env var (falling back to `buildMode`), reads plaintext `signing/debug-password.txt` or `signing/keystore-password.txt` (or `.enc` encrypted fallback), derives the AES-128-GCM work key from `material/` next to `storeFile` (`signing/debug/material/` vs `signing/material/` — never mix them), and injects encrypted password strings in memory.
- **Troubleshooting**: Error `00303116` indicates missing password file or mismatched `material/`. Switching `debug` ↔ `release` for the first time may fail with `00308018`; re-running the exact command once resolves it. Release-signed HAPs fail `hdc install` with `9568322` (untrusted app source); sideload with `release debug`.
- **Release archival**: Always archive `entry/build/default/outputs/default/entry-default-signed.hap` (copied to `dist/boxtone-release-release.hap`) alongside `sourceMaps.map` outside `dist/` and upload `sourceMaps.map` to AGC Crash service (`dist/` is overwritten by subsequent builds).

### Testing & Verification

```bash
./tools/dev.sh test                     # Run Hypium unit tests (`entry@default test`) and check `test_result.txt` for 0 failures/errors
```

Direct `hvigor` test invocation:

```bash
"$DEVECO_HOME/tools/node/node.exe" "$DEVECO_HOME/tools/hvigor/bin/hvigorw.js" \
  --mode module -p module=entry@default test --no-daemon
```

CI & static checks (no DevEco / HarmonyOS SDK required, see `.github/workflows/ci.yml`):

```bash
./tools/check-release.sh static         # Verify libaudiodec.so exports/fields & .ets imports are in entry/obfuscation-rules.txt
./tools/check-release.sh                # Full release obfuscation audit: static + release build + check ets/modules.abc
./tools/check-release.sh verify         # Verify existing release HAP (`debug:false` + native symbols present in modules.abc)
```

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File ./tools/check-sensitive-staged.ps1 -All   # Secret scan across all tracked files (pre-commit hook scans staged files)
```

- `node tools/verify-logic.mjs`: Offline Node 22+ check for `SelfCheckService.runAll()`.
- `node tools/verify-invariants.mjs`: Offline Node 22+ exhaustive BFS state-space model checker (`SppConnectGate`, `LinkConnector` closed-loop), property/regression checks (`WavCodec`, `ByteUtils`, `MbbProtocol`, `ToneUploader`, `DeviceSupport`, `RatingService`), and CPU hot-path microbenchmarks.
- `./tools/mem-repro.sh [rounds] [fg_sec] [bg_sec] [home|settings]`: HDC script driving foreground/background and Bluetooth settings loops to collect `MemProbe` logs (`MEM_SAMPLE` / `MEM_DUP` / `MEM_LEAK`).
