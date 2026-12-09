---
name: macos-media-capture
description: Ground-truth rules for Swift 6.4 and macOS 27.2+ ("Golden Gate") / iOS 27.2+ screen recording, ScreenCaptureKit (SCRecordingOutput, SCClipBufferingOutput, SCRecordingEditor), zero-copy IOSurface + CVMetalTextureCache compositing, CoreAudio CATapDescription process taps, self-excluded floating Liquid Glass NSPanel HUDs, and sticky TCC codesigning. Use whenever editing Cambro capture, audio, compositor, or AppKit HUD code.
---

# macOS 27.2+ & Swift 6.4 Media Capture Rules (`macos-media-capture`)

Follow these verified invariants when building or extending `CambroEngine`, `CambroPost`, `CambroUI`, and `CambroMacApp`.

---

## 1. Ground-Truth SDK Inspection via `swift-lsp`

Before calling unfamiliar `ScreenCaptureKit`, `CoreVideo`, `VideoToolbox`, `CoreAudio`, `AVFoundation`, `Speech`, or `SwiftUI` APIs, verify the exact signature against the installed Xcode 27.x SDK using `swift_sdk_interface` (which indexes both `.swiftinterface` modules and C/Objective-C `Frameworks/<Module>.framework/Headers/*.h` headers):

- `swift_sdk_interface(module: "ScreenCaptureKit", symbol: "SCRecordingOutput")`
- `swift_sdk_interface(module: "ScreenCaptureKit", symbol: "SCClipBufferingOutput")`
- `swift_sdk_interface(module: "CoreVideo", symbol: "CVMetalTextureCacheCreate")`
- `swift_sdk_interface(module: "CoreAudio", symbol: "CATap")`
- `swift_sdk_interface(module: "Speech", symbol: "SpeechAnalyzer")`

After editing `.swift` files:
- Run `swift_diagnostics(platform: "both")` on cross-platform files in `CambroCore`, `CambroPost`, and `CambroUI`.
- Run `swift_diagnostics(platform: "macos")` on macOS-specific files in `CambroEngine`, `CambroMacApp`, and `CambroCLI`.

---

## 2. Swift 6.4 Real-Time Media Concurrency Firewall

1. **`SCStreamOutput` & `AVCapture` Callbacks Are Non-`@MainActor`**:
   - `SCStream.addStreamOutput(_:type:sampleHandlerQueue:)` invokes `stream(_:didOutputSampleBuffer:of:)` on a dedicated serial `DispatchQueue`.
   - `CMSampleBuffer` and `CVPixelBuffer` are C reference types without `Sendable` conformance. Consume them **synchronously on the capture/compositor queue** (extracting `IOSurfaceRef` / `CMTime`) rather than hopping `Task { @MainActor in ... }` with a sample buffer.
   - For `AVAssetReader` / `AVAssetWriter` in Swift 6.4 (`macOS 27+`), use the concurrency-safe `CMReadySampleBuffer` APIs (`let provider = reader.outputProvider(for: trackOutput)`, `let receiver = writer.inputReceiver(for: writerInput)`, `try reader.start()`, `try writer.start()`, `while let buf = try await provider.next() { try await receiver.append(buf) }`, `receiver.finish()`) rather than deprecated `add(_:)`, `startReading()`, or `copyNextSampleBuffer()`.
   - Never call `NSLock.lock()` / `unlock()` directly inside an `async` function or `Task` closure (`NS_SWIFT_UNAVAILABLE_FROM_ASYNC`); always use `lock.withLock { ... }`.
2. **Order of Operations on `SCStream`**:
   - For `SCRecordingOutput`: always call `try stream.addRecordingOutput(recordingOutput)` **before** `try await stream.startCapture()` so the very first captured frame and audio sample land in the file (`SCStream.h` contract).
   - For `SCClipBufferingOutput` (macOS 27.0+ 15-second rolling replay buffer): `SCStream` **must be actively capturing** (`stream.isCapturing == true`) **before** calling `try stream.addClipBufferingOutput(clipOutput)`.
   - Never combine `captureDynamicRange = .hdrLocalDisplay` / `.hdrCanonicalDisplay` with `SCRecordingOutput` unless using supported SDR/HDR10 recording presets; raw HDR dynamic range on `SCRecordingOutput` fails at `addRecordingOutput` time.

---

## 3. Coordinate Systems & Self-Invisible HUD Windows

1. **Three Coordinate Spaces on macOS**:
   - **AppKit Screen Coordinates (`NSScreen.frame`, `NSEvent.mouseLocation`)**: Origin is **bottom-left** of the primary screen, measured in **points**.
   - **`ScreenCaptureKit` `SCStreamConfiguration.sourceRect`**: Origin is **top-left** of the target `SCDisplay`, measured in **display logical points** (`CGRect` in points), while `SCStreamConfiguration.width` and `.height` are measured in **pixels** (`Int(rect.width * CGFloat(filter.pointPixelScale))`, rounded down to an **even** integer `width & ~1` for YUV 4:2:0 H.264/HEVC encoders!).
   - Always enforce **even pixel dimensions** (`max(2, px & ~1)`) on `SCStreamConfiguration.width`/`height` and `AVAssetWriterInput` dimensions so VideoToolbox hardware encoders never reject odd-sized region crops.
2. **Self-Excluding Cambro HUDs & Overlays**:
   - Every floating HUD, countdown banner, and region-picker `NSPanel` must set:
     - `styleMask: [.borderless, .nonactivatingPanel]`
     - `level = .statusBar` (or `.screenSaver` for region selection)
     - `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]`
     - **`sharingType = .none`** (excludes the window from `ScreenCaptureKit` display streams at the WindowServer level)
   - Additionally, filter out Cambro's own `Bundle.main.bundleIdentifier` windows when constructing display `SCContentFilter(display:excludingWindows:)`.

---

## 4. Multi-Track Audio & Sticky TCC Signing

1. **Dual-Track Direct Recording (`macOS 27.0+`)**:
   - On `SCRecordingOutputConfiguration`, set `mixesAudioWithMicrophone = false` when capturing both system audio and microphone when isolated stems are requested, or `true` when single-track universal playback is preferred.
   - Always set `streamConfig.excludesCurrentProcessAudio = true` so Cambro UI sounds/previews never feed back into system audio capture.
2. **Per-App Audio Taps (`CoreAudio.CATapDescription`)**:
   - Use `CATapDescription(stereoMixdownOfProcesses:)` or `CATapDescription(stereoGlobalTapButExcludeProcesses:)` with `AudioHardwareTap` for zero-driver per-application audio stems in Gear 2.
3. **Sticky TCC Permissions Across Rebuilds**:
   - macOS ties `Screen Recording` and `Microphone` TCC grants to the binary's code-signing authority. Ad-hoc (`codesign -s -`) invalidates TCC trust on every recompile.
   - Always build `.app` bundles via `./scripts/build_macos_app.sh` (which delegates to `./scripts/codesign_local_app.sh` using a persistent `Cambro Local Dev` or `Apple Development` identity).
