# AGENTS.md

Operating guide and **LLM Knowledge Wiki Router** for **Cambro** (`cambro`) — a native Swift 6.4 (`v6` language mode) multiplatform (`macOS 27.2+` and `iOS 27.2+`) screen recorder, zero-copy Metal scene compositor, multi-stem audio recorder, and CLI/socket media engine.

## Where to Look First

- **[VISION.md](./VISION.md)**: Guiding principles (*Two-Gear Engine*, *Plain Files + Non-Destructive Sidecars*, *Supply-Chain Minimalism*, *Three-Seam Extensibility*, *Truthful Runtime*).
- **[docs/wiki/README.md](./docs/wiki/README.md)**: Index to the architectural knowledge base.
- **[.agents/skills/macos-media-capture/SKILL.md](./.agents/skills/macos-media-capture/SKILL.md)**: Mandatory Swift 6.4 + macOS 27.2+ `ScreenCaptureKit`, `IOSurface`/`Metal`, `CoreAudio` `CATapDescription`, `NSPanel` HUD, and sticky-TCC rules.

## LLM Knowledge Wiki Router

| Subsystem | Target / Path | Wiki Page |
| :--- | :--- | :--- |
| **System Topology, Two-Gear Router & Extension Seams** | `Package.swift`, `Sources/CambroCore/**`, `Sources/CambroEngine/**` | [docs/wiki/architecture.md](./docs/wiki/architecture.md) |
| **macOS 27.2+ Capture, Liquid Glass HUDs & Sticky TCC** | `Sources/CambroEngine/**`, `Sources/CambroUI/**`, `Sources/CambroMacApp/**`, `scripts/**` | [docs/wiki/capture_and_macos27.md](./docs/wiki/capture_and_macos27.md) |

## Module Architecture

| Target | Platforms | Actor Isolation | Responsibility |
| :--- | :--- | :--- | :--- |
| `CambroCore` | `macOS 27.2+`, `iOS 27.2+` | Standard `v6` (`Sendable` value types) | `SceneSpec`, `VideoSourceSpec`, `AudioBusSpec`, `VideoFilterSpec`, `SceneGearRouter`, `CambroConfig` + `TOMLCodec` (`cambro.toml`), `EventTrack` (`.events.jsonl`), `ControlWire` IPC DTOs, and SQLite3 WAL `RecordingStore`. |
| `CambroEngine` | `macOS 27.2+`, `iOS 27.2+` | Non-`@MainActor` (`actor` coordinators + serial `DispatchQueue`s) | Graph protocols (`VideoSourceNode`, `VideoFilterNode`, `AudioSourceNode`, `OutputSink`, `NodeRegistry`), `CaptureSessionActor`, Gear 1 `DirectRecordingPipeline` (`SCRecordingOutput` + `SCClipBufferingOutput`), Gear 2 `MetalCompositor` (`CVMetalTextureCache` + runtime `.metal` shaders), `ShareableContentCatalog`, `EventTrackWriter`, and `UnixSocketControlServer` / `UnixSocketControlClient`. |
| `CambroPost` | `macOS 27.2+`, `iOS 27.2+` | Non-`@MainActor` async services | `PostCaptureHook` pipeline: on-device ANE `SpeechAnalyzerTranscriber` (`.srt` / `.vtt`), `~/.config/cambro/hooks/*` executable `HookRunner`, and optional `FoundationModels` `SmartSlugger`. |
| `CambroUI` | `macOS 27.2+`, `iOS 27.2+` | `.defaultIsolation(MainActor.self)` | `@Observable` `CambroStudioController`, Golden Gate 4-layer Liquid Glass `CambroWorkspaceView` (Scenes, Library + `AVPlayer` / `SCRecordingEditor`, Shaders & Hooks Inspector), and iOS 27.2 Companion Deck view. |
| `CambroMacApp` | `macOS 27.2+` | `.defaultIsolation(MainActor.self)` | AppKit lifecycle, `MenuBarExtra`, non-activating self-excluded `RecordingHUDPanel` (`sharingType = .none`), interactive `RegionSelectionOverlay`, and socket daemon host. |
| `cambro` | `macOS 27.2+` | Standard `v6` | Unified CLI (`doctor`, `devices`, `scenes`, `status`, `record`, `stop`, `marker`, `replay`, `transcribe`). |
| `CambroTests` | `macOS 27.2+`, `iOS 27.2+` | Standard `v6` | Swift Testing (`@Suite`, `@Test`) contract and integration tests. |

## Commands

- **Fast LSP & Dual-SDK Typecheck (`swift-lsp`)**:
  - Probe toolchain: `swift_toolchain_probe` (or `python3 ~/.gemini/config/plugins/swift-lsp/skills/swift-lsp/scripts/sourcekit_mcp.py probe --workspace .`)
  - Dual-platform (`macos` + `ios`) diagnostics on cross-platform targets (`CambroCore`, `CambroPost`, `CambroUI`): `swift_diagnostics` with `platform: "both"`
  - Media SDK header / `.swiftinterface` lookup (`ScreenCaptureKit`, `CoreVideo`, `VideoToolbox`, `CoreAudio`, `Speech`, `SwiftUI`): `swift_sdk_interface`
- **Build & Test (`SwiftPM`)**:
  - Standard: `swift build` and `swift test`
  - Sandboxed scratch/cache paths:
    `GIT_CONFIG_GLOBAL=/dev/null TMPDIR=/tmp CLANG_MODULE_CACHE_PATH=/tmp/cambro-clang-cache xcrun swift test --disable-sandbox --scratch-path /tmp/cambro-build -Xswiftc -module-cache-path -Xswiftc /tmp/cambro-swift-modcache`
- **Package & Install `Cambro.app` with Persistent Local TCC Signing**:
  - Build bundle + `AppIcon.icns`: `./scripts/build_macos_app.sh`
  - Atomic install to `/Applications` + CLI symlink: `./scripts/install_macos_app.sh [--dest <dir>] [--cli-dir <dir>] [--no-cli] [--no-build] [--open]`
- **Run `cambro` CLI**:
  - `swift run cambro doctor`
  - `swift run cambro scenes`
  - `swift run cambro status`
- **Path-Privacy Audit**:
  - `~/.gemini/config/plugins/path-privacy/skills/path-privacy/scripts/find-external-paths.sh -d .`

## Non-Negotiable Repo Rules

1. **Zero External SwiftPM Dependencies**: Keep `dependencies: []` in `Package.swift`.
2. **Actor-Isolation Firewall**: Never mark `CambroCore`, `CambroEngine`, or `CambroPost` with `.defaultIsolation(MainActor.self)`, and never pass raw `CMSampleBuffer` or `CVPixelBuffer` across actor boundaries into `CambroUI`.
3. **SDK 27 SwiftUI Discipline**: Always use `@Observable` + `@State private var` (never combine a declaration-site `@State` default value with reassignment inside `init`, and never filter/sort collections inline inside `View.body`). Keep `27.3+`-only APIs behind `#available(macOS 27.3, iOS 27.3, *)` so `27.2.1` hosts compile and run cleanly.
4. **Path & Identity Privacy**: Keep every path in tracked files strictly repo-relative or generic (`~/.config/cambro`, `~/Library/Application Support/Cambro`, `~/.gemini/...`). Never write personal home-directory paths, sibling workspace names, or personal full names in tracked files or commit messages.
5. **Explicit Git Staging**: Stage files explicitly by path (`git add <file>`), never `git add -A` or `git add .`.
