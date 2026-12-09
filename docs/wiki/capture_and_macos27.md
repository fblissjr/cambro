# 2. macOS 27.2+ Capture, Liquid Glass HUDs & Sticky TCC

## 2.1 `ScreenCaptureKit` Lifecycle Contracts (`macOS 27.2+`)

1. **`SCRecordingOutput` Registration Order**:
   - Create `SCRecordingOutputConfiguration`, set `outputURL`, `outputFileType` (`.mp4` or `.mov`), `videoCodecType` (`.hevc` or `.h264`), and `mixesAudioWithMicrophone = !scene.separateAudioTracks`.
   - Attach via `try stream.addRecordingOutput(recordingOutput)` **before** `try await stream.startCapture()`.
2. **`SCClipBufferingOutput` Registration Order**:
   - Rolling 15-second instant-replay buffering requires `stream.isCapturing == true`. Attach `try stream.addClipBufferingOutput(clipOutput)` immediately **after** `try await stream.startCapture()` completes.
3. **Even Pixel Dimensions & Retina Scaling**:
   - Hardware VideoToolbox YUV 4:2:0 encoders reject odd pixel widths or heights. Always clamp `SCStreamConfiguration.width` and `.height` to even pixel counts (`max(2, pixels & ~1)`), multiplying point rects by `CGFloat(filter.pointPixelScale)`.

## 2.2 Golden Gate 4-Layer Liquid Glass & Floating HUD Panels

- **Main Studio Window (`CambroWorkspaceView`)**:
  - Layer 1 (Content): Opaque window background / `.formStyle(.grouped)` inspector—never place `.glassEffect()` behind scrolling lists or video timelines.
  - Layer 2 (Navigation): `NavigationSplitView` + `.backgroundExtensionEffect()`.
  - Layer 3 (Toolbar): Unified `.toolbar` with `ToolbarItemGroup` and `ToolbarSpacer(.flexible)`.
  - Layer 4 (Transient Transport Overlay): `GlassEffectContainer(spacing: 12)` with `.buttonStyle(.glassProminent)` / `.buttonStyle(.glass)` and `.glassEffect(.regular.interactive(), in: .capsule)`.
- **Floating Recording HUD, Transient Toast HUD, Multi-Monitor Region Overlay & Global Hotkeys**:
  - `RecordingHUDPanel` uses `.nonactivatingPanel` + `sharingType = .none` so clicking **Marker**, **Save 15s**, or **Stop** never steals focus or appears in captured footage. `showToast(_:durationSeconds:)` displays a click-through, self-excluded Liquid Glass capsule for countdowns, marker drops, replay exports, and clipboard actions.
  - `RegionSelectionOverlayController` spawns one borderless `sharingType = .none` panel per `NSScreen` and draws live `W × H pt (evenPxW × evenPxH px)` dimensions while dragging.
  - `GlobalHotKeyManager` registers `⌃⌥⌘R` (Record/Stop), `⌃⌥⌘A` (Region), `⌃⌥⌘M` (Marker), and `⌃⌥⌘S` (Save 15s Replay) via `Carbon.HIToolbox` without requiring Accessibility TCC prompts.
  - `InputTelemetryMonitor` logs mouse clicks (`.mouseClicked`) and throttled cursor moves (`.cursorMoved`) normalized to top-left `[0, 1]` video coordinates alongside `NSWorkspace` app focus changes.

## 2.3 Persistent Local Code Signing, AppIcon & Atomic Installer

macOS ties `Screen Recording` (`kTCCServiceScreenCapture`) and `Microphone` (`kTCCServiceMicrophone`) permissions to the app bundle's code signature. `./scripts/build_macos_app.sh` generates a continuous-squircle `AppIcon.icns` via `./scripts/make_icns.sh` and invokes `./scripts/codesign_local_app.sh`, which signs `Cambro.app` with an `Apple Development` certificate or auto-bootstraps a 10-year `Cambro Local Dev` certificate in Login Keychain so rebuilds preserve TCC grants. `./scripts/install_macos_app.sh` atomically stages and installs `Cambro.app` into `/Applications` and symlinks the bundled `cambro` CLI into `~/.local/bin`.
