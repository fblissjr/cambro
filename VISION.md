# VISION.md

Enduring purpose, design compass, and non-goals for **Cambro** (`cambro`).

---

## Why Cambro Exists

Every macOS screen recorder forces a bad trade:
- **Consumer tools** are closed single-pipe black boxes (`Screen -> MP4`) that either lack basic audio/scene control or lock local desktop utilities behind recurring subscriptions.
- **Broadcast suites** carry decades of cross-platform GUI bloat, continuous fixed-tick frame copying, and virtual-audio driver workarounds that fight Apple Silicon and macOS rather than using them.

**Cambro** bridges both worlds: **instant, zero-ceremony quick capture** on top of an **OBS-grade composable Apple Silicon media graph**.

---

## Core Principles

1. **Zero Ceremony by Default, Full Graph When Needed (`Two-Gear Engine`)**
   - Recording a single display, window, or region takes one hotkey or CLI command and routes directly through hardware `SCRecordingOutput` with variable frame rate and near-zero CPU/GPU overhead (**Gear 1**).
   - Adding a second window, an iPhone Continuity Camera PiP, a live `.metal` filter shader, or per-app `CoreAudio` `CATapDescription` stems upgrades transparently to a zero-copy `IOSurface` + `CVMetalTextureCache` Metal compositor (**Gear 2**).

2. **Plain Files First, Non-Destructive Sidecars Always**
   - Every recording writes a standard `.mp4` or `.mov` that plays immediately in QuickTime, browsers, chat apps, and NLEs—with **Track 1** carrying a ready-to-play Master Mix and **Tracks 2..N** carrying isolated microphone and system/app stems.
   - Alongside the media file, Cambro writes an optional `CMClock`-aligned `<name>.events.jsonl` sidecar (cursor coordinates, clicks, active window transitions, chapter markers, audio peaks) so post-processing, zoom, redaction, and transcription remain non-destructive.

3. **Zero Third-Party Dependencies in Core (`Supply-Chain Minimalism`)**
   - Core capture, Metal compositing, multi-stem CoreAudio taps, SQLite WAL indexing, TOML configuration, Unix socket IPC, and on-device ANE `SpeechAnalyzer` transcription rely strictly on native Apple OS frameworks (`macOS 27.2+` and `iOS 27.2+`).

4. **Hackable by Engineers and Agents**
   - Extend Cambro without C++ plugin ABI fragility at three seams:
     1. Small, `Sendable` Swift 6 graph protocols (`VideoSourceNode`, `VideoFilterNode`, `AudioSourceNode`, `OutputSink`, `PostCaptureHook`).
     2. Drop-in user files under `~/.config/cambro/` (`cambro.toml`, runtime-compiled `shaders/*.metal`, and executable `hooks/*` receiving JSON metadata on `stdin`).
     3. Local Unix-socket & Bonjour `_cambro._tcp` control plane (`cambro` CLI, test-failure `15s` instant-replay triggers, and the iOS 27.2 companion deck).

5. **Truthful Runtime & Self-Invisible Chrome**
   - Never fabricate silent audio, fake telemetry, or synthetic transcripts; report missing TCC grants (`Screen Recording`, `Microphone`, `Speech Recognition`, `Camera`) explicitly.
   - Cambro's own floating HUDs and region overlays set `NSWindow.SharingType.none` and self-exclude from `SCContentFilter` so recording controls never leak into captured footage.

---

## Non-Goals

- Cross-platform Windows/Linux abstractions that prevent zero-copy `IOSurface` / `ScreenCaptureKit` / `CoreAudio` integration.
- Mandatory cloud accounts, telemetry, or hosted rendering pipelines.
- Baking irreversible visual gimmicks into raw capture takes when an `.events.jsonl` sidecar + post-pass can keep the original clean.
