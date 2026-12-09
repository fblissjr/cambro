# Cambro LLM Knowledge Wiki

Canonical technical reference for **Cambro** (`cambro`). Keep these pages updated in the same commit whenever you alter `SceneSpec`, capture pipelines, IPC wire contracts, or TOML configuration keys.

## Pages

1. **[architecture.md](./architecture.md)** — The Two-Gear Engine (`DirectRecordingPipeline` vs. `MetalCompositor`), protocol extension seams, `.events.jsonl` sidecar schema, `cambro.toml` schema, and Unix-socket control wire.
2. **[capture_and_macos27.md](./capture_and_macos27.md)** — `ScreenCaptureKit` (`SCRecordingOutput`, `SCClipBufferingOutput`, `SCRecordingEditor`), Retina display coordinate math, self-excluded floating Liquid Glass `NSPanel` HUDs, `CoreAudio` `CATapDescription` stems, and persistent local TCC code-signing.
