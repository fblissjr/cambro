# 1. System Topology, Two-Gear Router & Extension Seams

## 1.1 Declarative `SceneSpec` & Deterministic Gear Routing

Every recording session—whether launched from the menu bar, floating HUD, Studio window, or `cambro record` CLI—is represented by an immutable, `Codable`, `Sendable` **`SceneSpec`** (`Sources/CambroCore/Models/SceneSpec.swift`).

`SceneGearRouter.evaluate(_:)` inspects a `SceneSpec` and deterministically chooses one of two execution gears:

1. **Gear 1 — `.directRecordingOutput` (`DirectRecordingPipeline`)**
   - **Selected when**: Exactly 1 screen/window/region visual source (`display`, `window`, or `displayRegion`), 0 GPU shader filters (`filters.isEmpty`), and audio buses limited to standard system audio and/or microphone (`processTap` count == 0).
   - **Execution**: Attaches `SCRecordingOutput` (`mixesAudioWithMicrophone` controlled by `SceneSpec.separateAudioTracks`) and optional `SCClipBufferingOutput` (15-second rolling instant replay) directly to `SCStream`.
   - **Benefits**: Variable frame rate (`SCFrameStatusIdle` drops static desktop frames), zero GPU render copies, minimum battery draw.

2. **Gear 2 — `.metalCompositor` (`CompositedRecordingPipeline` + `MetalCompositor` + `CoreAudioProcessTapCapturer` + `Gear2AudioMasterMixer`)**
   - **Selected when**: `SceneSpec` (after `applyingCascade(from: config.general)`) layers 2+ visual sources (e.g., Display + Continuity Camera PiP), includes 1+ `VideoFilterSpec` passes (rounded frame, vignette, or custom `NodeRegistry` / `~/.config/cambro/shaders/*.metal` shader), uses ProRes 422/4444, or routes per-application `CoreAudio` `CATapDescription` stems.
   - **Execution**: `LiveGear2Session` captures `SCStreamOutput` + `AVCaptureVideoDataOutput` + `CoreAudioProcessTapCapturer` stems, composites layers zero-copy via `IOSurface` + `CVMetalTextureCache` (`cambro_composite_layer`), normalizes planar/interleaved audio to 48 kHz stereo Float32 via `AudioPCMNormalizer`, sums active sources into a **Track 0 Master Mix** via `Gear2AudioMasterMixer` (with a `0.05s` silent-tap holdoff so quiet apps never stall emission, plus isolated Tracks `1..N` when `separateAudioTracks` is enabled), attaches `SCClipBufferingOutput` for 15s instant replay, and muxes through `CompositedAssetWriter` (`AVAssetWriter.inputPixelBufferReceiver` + `inputReceiver`).

3. **Standby 15-Second Instant Replay (`startStandbyReplay` / `stopStandbyReplay`)**
   - Runs `SCStream` with only `SCClipBufferingOutput` attached (zero disk writes while in `.standbyReplay`). Exporting a clip via UI, hotkey (`⌃⌥⌘S`), or `cambro replay` indexes the resulting `.mp4`/`.mov` directly into `RecordingStore`.

---

## 1.2 Five Core Graph Protocols (`Sources/CambroEngine/Graph/`)

Engineers and agents extend Cambro by implementing small, `Sendable` protocols registered in `NodeRegistry`:

- **`VideoSourceNode`**: Lifecycle (`start`, `stop`) producing `IOSurface`-backed frames synchronized to `CMClock.hostTimeClock`.
- **`VideoFilterNode`**: Encodes a Metal shader pass `(MTLCommandBuffer, MTLTexture, FilterRenderContext) throws -> MTLTexture`. Includes `RuntimeMetalShaderFilterNode` which compiles `~/.config/cambro/shaders/<name>.metal` via `MTLDevice.makeLibrary(source:options:)`.
- **`AudioSourceNode`**: Produces timestamped PCM audio buffers from `SCStream`, `AVCaptureDevice`, or `CoreAudio.CATapDescription`.
- **`OutputSink`**: Consumes encoded media or composited frames (`DirectFileSink`, `ReplayBufferSink`, `AssetWriterSink`).
- **`PostCaptureHook`** (`Sources/CambroPost/`): Async post-finalization step (`SpeechAnalyzerTranscriber`, `HookRunner`, `SmartSlugger`, `HeylookSummaryHook`).

---

## 1.3 Non-Destructive Telemetry Sidecar (`<recording>.events.jsonl`)

Each recording optionally writes newline-delimited `CaptureEvent` JSON records (`Sources/CambroCore/Telemetry/EventTrack.swift`) stamped with monotonic `offsetSeconds` relative to capture start on `CMClock.hostTimeClock`:

- `sessionStarted` (scene ID, gear, dimensions, codec, audio stem list)
- `chapterMarker` (user or CLI note via `cambro marker "<note>"`)
- `mouseClicked` / `cursorMoved` (normalized display coordinates + button)
- `activeWindowChanged` (frontmost app bundle ID + localized name)
- `replayExported` (clip path + duration)
- `sessionStopped` (final duration, byte size, output path)

---

## 1.4 Local Unix Socket Control Plane (`/tmp/cambro-<uid>.sock`)

`CambroMacApp` hosts `UnixSocketControlServer` (`AF_UNIX` stream socket at `/tmp/cambro-<uid>.sock` with `0600` owner-only permissions). Each request/response is a single UTF-8 JSON line (`ControlRequest` -> `ControlResponse`):

- `ping` / `status` -> `DaemonStatusSnapshot` (idle/recording/buffering, elapsed time, active scene, active gear, output path, markers count)
- `listScenes` -> `[SceneSpec]`
- `startRecording` -> starts capture with scene ID or ad-hoc override
- `stopRecording` -> finalizes file, runs post-hooks, returns `RecordingRecord`
- `addMarker` -> appends `chapterMarker` to live `.events.jsonl` and SQLite store
- `saveReplay` -> exports up to 15 seconds from `SCClipBufferingOutput` without interrupting ongoing capture
