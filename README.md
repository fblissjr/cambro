# Cambro (`cambro`)

Native **Swift 6.4 (`v6`)** screen recorder, zero-copy `IOSurface`/Metal scene compositor, multi-stem audio recorder, and CLI/socket media engine for **macOS 27.2+ ("Golden Gate")** on Apple Silicon.

Cambro is built to be simple on day one and deeply hackable on day two: no subscriptions, no virtual audio drivers, no Electron shell, and **zero external SwiftPM dependencies**.

---

## Core Design

- **Two-Gear Capture Engine**: Every session is described by a declarative `SceneSpec` and deterministically routed by `SceneGearRouter`:
  - **Gear 1 — Direct Hardware Fast-Path (`SCRecordingOutput`)**: Single display, window, or region captures with zero pixel shaders bind straight to `ScreenCaptureKit`'s hardware encoder with variable frame rate, optional isolated system + mic tracks (`mixesAudioWithMicrophone = false`), and rolling 15-second `SCClipBufferingOutput` instant replay.
  - **Gear 2 — Zero-Copy Metal Graph (`MetalCompositor` + `AVAssetWriter`)**: Multi-source scenes (e.g., Display + Continuity/Mac Camera PiP), live `~/.config/cambro/shaders/*.metal` filters, ProRes 422/4444 (`.mov`), or per-application `CoreAudio` `CATapDescription` audio taps composite zero-copy over `IOSurface` + `CVMetalTextureCache` with rolling 15-second instant replay attached.
- **Multi-Stem Audio & Track-0 Master Mix**:
  - Zero virtual audio drivers: per-app include/exclude audio capture uses native `CoreAudio` `CATapDescription` (`isProcessRestoreEnabled = true`).
  - In Gear 2, `AudioPCMNormalizer` (planar/interleaved Float32 & Int16, 48 kHz resampling) and `Gear2AudioMasterMixer` emit a ready-to-play **Track 0 Master Mix** (with a `0.05s` silent-tap holdoff so quiet apps never stall the pipeline) plus optional isolated **Tracks `1..N`** for NLE editing.
- **Plain Files + Non-Destructive Sidecars**: Standard `.mp4`/`.mov` files land in your configured output folder (defaulting to your user `Movies/Cambro` directory) alongside optional `<name>.events.jsonl` telemetry sidecars (chapter markers, click coordinates, active app transitions), `.srt`/`.vtt` transcripts, and `.summary.md` notes.
- **Three Extension Seams**: Swift 6 graph protocols (`NodeRegistry`), hot-loaded `~/.config/cambro/{cambro.toml,shaders,hooks}`, and a local `0600` `/tmp/cambro-<uid>.sock` control plane (`cambro` CLI).
- **Zero External SwiftPM Dependencies**: Pure Apple OS frameworks (`ScreenCaptureKit`, `Metal`, `CoreVideo`, `AVFoundation`, `CoreAudio`, `Speech`, `FoundationModels`, `SwiftUI`, `AppKit`, `SQLite3`).

---

## Requirements

- **macOS 27.2+ ("Golden Gate")** on Apple Silicon
- **Xcode 27.2+** (`Swift 6.4`) for building from source

---

## Build, Sticky-TCC Signing & Install

macOS ties Screen Recording and Microphone TCC permissions to the app bundle's code signature. Cambro's build script automatically signs `Cambro.app` with your `Apple Development` certificate or bootstraps a 10-year `Cambro Local Dev` certificate in Login Keychain so rebuilds preserve your TCC grants.

```bash
# Build release Cambro.app + cambro CLI, generate AppIcon.icns, sign,
# atomically install to /Applications, link ~/.local/bin/cambro, and launch:
./scripts/install_macos_app.sh --open
```

Other packaging options:

```bash
# Build & sign into ./build/Cambro.app without installing
./scripts/build_macos_app.sh

# Install to a custom app/CLI location or skip rebuilding
./scripts/install_macos_app.sh [--dest <dir>] [--cli-dir <dir>] [--no-cli] [--no-build] [--open]
```

---

## Studio App, Floating HUD & Global Hotkeys

- **Golden Gate Liquid Glass Studio**:
  - Full Scene CRUD (`+ New Scene`, duplicate, inline rename, delete) backed by live auto-saving to `~/.config/cambro/cambro.toml`.
  - Visual & audio pickers for Target Display, Microphone, Camera device (including iPhone Continuity Camera), PiP corner & size presets, built-in/custom `.metal` shaders, and per-app `CoreAudio` tap include/exclude buses.
  - Opt-in **Live Composited Preview** running `MetalCompositor` in real time for shaders and PiP framing, plus optional **Pre-Roll Countdown** (None / 3 Seconds).
  - Recording Library with `AVPlayer` playback, **click-to-seek chapter markers** from `.events.jsonl`, inline `.srt`/`.vtt` transcript and `.summary.md` disclosures, copy video/path, rename/delete, and native `SCRecordingEditor` Trim & Share.
- **Self-Excluded HUDs (`sharingType = .none`)**:
  - Non-activating floating Liquid Glass recording strip (timer, `+ Marker`, `15s` replay export, `Stop`), auto-dismissing transient feedback toasts, and a multi-monitor interactive region selector—all invisible to ScreenCaptureKit.
- **Global Hotkeys (`Carbon.HIToolbox`, no Accessibility TCC prompt)**:

| Shortcut | Action |
| :--- | :--- |
| `⌃⌥⌘R` | Start / Stop recording active scene |
| `⌃⌥⌘A` | Interactive multi-monitor region capture |
| `⌃⌥⌘M` | Drop timestamped chapter marker |
| `⌃⌥⌘S` | Export last 15 seconds from instant replay buffer |

---

## `cambro` CLI Reference

When `Cambro.app` is running, `cambro` controls the live daemon over `/tmp/cambro-<uid>.sock`. Pass `--headless` to `record` to capture directly in-process (cleanly finalized on `Ctrl-C` / `SIGTERM`).

```bash
# Inspect TCC permissions, GPU, CoreAudio taps, ANE SpeechAnalyzer, and custom shaders
cambro doctor [--json]

# List displays, microphones, cameras (incl. Continuity Camera), and visible windows
cambro devices [--json]

# List configured scenes and which Gear (1 or 2) each resolves to
cambro scenes [--json]

# Show live recording / standby replay status
cambro status [--json]

# Record active scene, specific scene, window, or point region (daemon or headless)
cambro record [--scene <id>] [--window <id>] [--region x,y,w,h] [--duration <s>] [--no-mic] [--no-system-audio] [--out <path>] [--headless]

# Drop a timestamped chapter marker into the live .events.jsonl sidecar
cambro marker "Auth redirect fails with 500"

# Export the last 15s (live or standby) or toggle zero-disk-write standby replay
cambro replay [--seconds 15] [--out <path>]
cambro replay --standby-start [--scene <id>]
cambro replay --standby-stop

# Stop the active daemon recording
cambro stop

# Run on-device Apple Neural Engine transcription (.srt or .vtt)
cambro transcribe <media-path> [--format srt|vtt]
```

---

## Configuration & Extension Seams

Click **Install Starter Shaders & Open `~/.config/cambro`** inside Cambro Studio to bootstrap `~/.config/cambro/` with starter `.metal` shaders and an example post-capture hook.

1. **Declarative Scenes (`~/.config/cambro/cambro.toml`)**:
   - Comment-preserving lossless TOML with **Null-Means-Cascade** inheritance: unset per-scene options inherit from `[general]`, and ProRes codecs automatically coerce `.mp4` to `.mov`.
   - See [cambro.example.toml](./cambro.example.toml) for a complete Gear 1 + Gear 2 + `process_tap_exclude` configuration.
2. **Runtime Metal Shaders (`~/.config/cambro/shaders/*.metal`)**:
   - Drop any `.metal` file implementing `kernel void cambro_filter(texture2d<half, access::read> inTex, texture2d<half, access::write> outTex, constant CambroFilterParams &params, uint2 gid)`—Cambro compiles it at runtime via `MTLDevice.makeLibrary(source:options:)`.
3. **Post-Capture Hooks & On-Device Intelligence (`~/.config/cambro/hooks/*`)**:
   - Executable scripts in `~/.config/cambro/hooks/` run in lexicographical order after recording finalizes, receiving the `RecordingRecord` JSON on `stdin` plus `CAMBRO_MEDIA_PATH`, `CAMBRO_EVENTS_PATH`, and `CAMBRO_CAPTIONS_PATH`.
   - Built-in optional post-capture hooks: on-device ANE `SpeechAnalyzerTranscriber` (`.srt`/`.vtt`), `FoundationModels` `SmartSlugger`, and optional local `heylook` (`/v1/messages`) markdown summaries (`.summary.md`).
4. **Local Control Socket & Swift 6 Graph Protocols**:
   - `/tmp/cambro-<uid>.sock` (`0600` owner-only `AF_UNIX` UTF-8 JSON lines) and `NodeRegistry` (`VideoSourceNode`, `VideoFilterNode`, `AudioSourceNode`, `OutputSink`, `PostCaptureHook`).

---

## Module Layout & Development

| Target | Responsibility |
| :--- | :--- |
| `CambroCore` | `SceneSpec`, `SceneGearRouter`, `CambroConfig` + `CambroTOMLCodec`, `EventTrack` (`.events.jsonl`), `ControlWire`, SQLite3 WAL `RecordingStore`. |
| `CambroEngine` | `NodeRegistry`, `CaptureSessionActor`, Gear 1 `SCRecordingOutput` + `SCClipBufferingOutput`, Gear 2 `MetalCompositor` + `AudioPCMNormalizer` + `Gear2AudioMasterMixer`, `CoreAudioProcessTapCapturer`, `InputTelemetryMonitor`, `UnixSocketControlServer`. |
| `CambroPost` | `PostCaptureOrchestrator`, ANE `SpeechAnalyzerTranscriber`, `UserExecutableHooksRunner`, `SmartSluggerHook`, `HeylookSummaryHook`. |
| `CambroUI` | `@Observable` `CambroStudioController`, Golden Gate Liquid Glass `CambroWorkspaceView`, `CambroLivePreviewView`. |
| `CambroMacApp` | AppKit lifecycle, `MenuBarExtra`, self-excluded `RecordingHUDPanel` + toast HUD, `RegionSelectionOverlay`, `GlobalHotKeyManager`. |
| `cambro` | Unified CLI (`doctor`, `devices`, `scenes`, `status`, `record`, `stop`, `marker`, `replay`, `transcribe`). |
| `CambroTests` | Swift Testing (`@Suite`, `@Test`) unit & hardware integration tests. |

```bash
# Run full unit & hardware integration test suite
swift test
```

See **[VISION.md](./VISION.md)**, **[AGENTS.md](./AGENTS.md)**, and **[docs/wiki/README.md](./docs/wiki/README.md)** for architectural details.
