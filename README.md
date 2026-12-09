# Cambro (`cambro`)

Native **Swift 6.4 (`v6`)** screen recorder, zero-copy `IOSurface`/Metal scene compositor, multi-stem audio recorder, and CLI/socket media engine for **macOS 27.2+ ("Golden Gate")** and **iOS 27.2+**.

## Highlights

- **Two-Gear Capture Engine**:
  - **Gear 1 (Direct Fast-Path)**: Single-display, window, or region captures bind directly to `SCRecordingOutput` (`mixesAudioWithMicrophone = false` for isolated system + mic tracks) with rolling 15-second `SCClipBufferingOutput` instant replay and variable frame rate.
  - **Gear 2 (Zero-Copy Metal Graph)**: Multi-source scenes (e.g., Display + Continuity Camera PiP), live `~/.config/cambro/shaders/*.metal` filters, and per-app `CoreAudio` `CATapDescription` audio stems run zero-copy over `IOSurface` + `CVMetalTextureCache`.
- **Plain Files + Non-Destructive Sidecars**: Writes standard `.mp4`/`.mov` files alongside optional `<name>.events.jsonl` telemetry sidecars (chapter markers, click coordinates, active app transitions).
- **Three Extension Seams**: Swift 6 graph protocols (`VideoSourceNode`, `VideoFilterNode`, `AudioSourceNode`, `OutputSink`, `PostCaptureHook`), hot-loaded `~/.config/cambro/{cambro.toml,shaders,hooks}`, and a local `/tmp/cambro-<uid>.sock` + `_cambro._tcp` control plane (`cambro` CLI).
- **Zero External SwiftPM Dependencies**: Pure Apple OS frameworks (`ScreenCaptureKit`, `Metal`, `CoreVideo`, `AVFoundation`, `CoreAudio`, `Speech`, `FoundationModels`, `SwiftUI`, `AppKit`, `SQLite3`).

## Quick Start

```bash
# Run unit & integration tests
swift test

# Inspect active capture & audio environment
swift run cambro doctor

# Package Cambro.app (with AppIcon.icns & persistent local TCC signing)
./scripts/build_macos_app.sh

# Atomically install Cambro.app into /Applications and link the cambro CLI
./scripts/install_macos_app.sh --open
```

See **[VISION.md](./VISION.md)**, **[AGENTS.md](./AGENTS.md)**, and **[docs/wiki/README.md](./docs/wiki/README.md)** for architecture details.
