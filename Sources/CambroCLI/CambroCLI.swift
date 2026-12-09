import CambroCore
import CambroEngine
import CambroPost
import Foundation
import Speech

private final class SignalWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var sources: [any DispatchSourceSignal] = []
    private var continuation: CheckedContinuation<Void, Never>?
    private var triggered = false

    func waitUntilSignaledOrDuration(_ durationSeconds: Double?) async {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let alreadyTriggered = lock.withLock { () -> Bool in
                if triggered { return true }
                self.continuation = cont
                return false
            }
            if alreadyTriggered {
                cont.resume()
                return
            }

            let queue = DispatchQueue(label: "com.cambro.cli.signals")
            for sig in [SIGINT, SIGTERM] {
                let src = DispatchSource.makeSignalSource(signal: sig, queue: queue)
                src.setEventHandler { [weak self] in
                    self?.trigger()
                }
                src.resume()
                lock.withLock {
                    sources.append(src)
                }
            }

            if let durationSeconds, durationSeconds > 0 {
                queue.asyncAfter(deadline: .now() + durationSeconds) { [weak self] in
                    self?.trigger()
                }
            }
        }

        let toCancel = lock.withLock { () -> [any DispatchSourceSignal] in
            let s = sources
            sources.removeAll()
            return s
        }
        for src in toCancel {
            src.cancel()
        }
    }

    private func trigger() {
        let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard !triggered else { return nil }
            triggered = true
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume()
    }
}

@main
struct CambroCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        let cmd = args.first ?? "help"
        let rest = Array(args.dropFirst())

        do {
            switch cmd {
            case "doctor":
                try await runDoctor(args: rest)
            case "devices":
                await runDevices(args: rest)
            case "scenes":
                try runScenes(args: rest)
            case "status":
                try runStatus(args: rest)
            case "record":
                try await runRecord(args: rest)
            case "stop":
                try runStop()
            case "marker":
                try runMarker(args: rest)
            case "replay":
                try runReplay(args: rest)
            case "transcribe":
                try await runTranscribe(args: rest)
            case "help", "--help", "-h":
                printUsage()
            default:
                FileHandle.standardError.write(Data("Unknown subcommand '\(cmd)'.\n\n".utf8))
                printUsage()
                Foundation.exit(2)
            }
        } catch {
            FileHandle.standardError.write(Data("cambro error: \(error.localizedDescription)\n".utf8))
            Foundation.exit(1)
        }
    }

    private static func runDoctor(args: [String]) async throws {
        let summary = await ShareableContentCatalog.probe(includeWindows: false)
        let daemonLive = UnixSocketControlClient.isDaemonReachable()
        let config = (try? CambroConfig.loadOrDefault()) ?? CambroConfig()
        let shaders = NodeRegistry.shared.discoverUserShaderNames()
        let speechReady = SpeechTranscriber.isAvailable

        if args.contains("--json") {
            let report: [String: Any] = [
                "daemon_reachable": daemonLive,
                "socket_path": CambroPaths.controlSocketPath,
                "config_file": CambroPaths.configFile.path,
                "output_dir": config.general.resolvedOutputDirectoryURL.path,
                "screen_recording_granted": summary.screenRecordingGranted,
                "microphone_status": summary.microphoneStatus,
                "metal_device": summary.metalDeviceName ?? NSNull(),
                "speech_transcriber_available": speechReady,
                "displays_count": summary.displays.count,
                "microphones_count": summary.microphones.count,
                "cameras_count": summary.cameras.count,
                "custom_shaders": shaders,
            ]
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            print(String(data: data, encoding: .utf8) ?? "{}")
            return
        }

        print("Cambro Environment Doctor")
        print("-------------------------")
        print("Daemon socket       : \(CambroPaths.controlSocketPath) (\(daemonLive ? "online" : "offline"))")
        print("Config file         : \(CambroPaths.configFile.path)")
        print("Output directory    : \(config.general.resolvedOutputDirectoryURL.path)")
        print("Screen Capture TCC  : \(summary.screenRecordingGranted ? "granted" : "not granted")")
        print("Microphone TCC      : \(summary.microphoneStatus)")
        print("Metal GPU           : \(summary.metalDeviceName ?? "unavailable")")
        print("CoreAudio CATap     : \(summary.coreAudioProcessTapSupported ? "supported" : "unsupported")")
        print("ANE SpeechAnalyzer  : \(speechReady ? "available" : "unavailable")")
        print("Displays / Mics     : \(summary.displays.count) display(s), \(summary.microphones.count) mic(s), \(summary.cameras.count) camera(s)")
        print("Custom .metal files : \(shaders.isEmpty ? "none (\(CambroPaths.shadersDirectory.path))" : shaders.joined(separator: ", "))")
    }

    private static func runDevices(args: [String]) async {
        let summary = await ShareableContentCatalog.probe(includeWindows: true)
        if args.contains("--json") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(summary),
               let json = String(data: data, encoding: .utf8) {
                print(json)
            }
            return
        }
        print("Displays (\(summary.displays.count)):")
        for d in summary.displays {
            print("  - id=\(d.id)  \(d.width)x\(d.height)")
        }
        print("\nMicrophones (\(summary.microphones.count)):")
        for m in summary.microphones {
            print("  - \(m.name)  [\(m.id)]")
        }
        print("\nCameras (\(summary.cameras.count)):")
        for c in summary.cameras {
            let tag = c.isContinuityCamera ? " (iPhone Continuity Camera)" : ""
            print("  - \(c.name)\(tag)  [\(c.id)]")
        }
        if !summary.windows.isEmpty {
            print("\nVisible Windows (\(summary.windows.count)):")
            for w in summary.windows.prefix(25) {
                print("  - id=\(w.id)  [\(w.appName)] \(w.title) (\(w.width)x\(w.height))")
            }
        }
    }

    private struct SceneJSONItem: Codable {
        let id: String
        let name: String
        let gear: ExecutionGear
        let reasons: [String]
        let captures_system_audio: Bool
        let captures_microphone: Bool
        let separate_audio_tracks: Bool
        let scene: SceneSpec
    }

    private static func runScenes(args: [String]) throws {
        let config = try CambroConfig.loadOrDefault()
        if args.contains("--json") {
            let items: [SceneJSONItem] = config.scenes.map { rawScene in
                let scene = rawScene.applyingCascade(from: config.general)
                let decision = SceneGearRouter.evaluate(scene)
                return SceneJSONItem(
                    id: scene.id,
                    name: scene.name,
                    gear: decision.gear,
                    reasons: decision.reasons,
                    captures_system_audio: scene.capturesSystemAudio,
                    captures_microphone: scene.capturesMicrophone,
                    separate_audio_tracks: scene.separateAudioTracks,
                    scene: scene
                )
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(items)
            print(String(data: data, encoding: .utf8) ?? "[]")
            return
        }
        for rawScene in config.scenes {
            let scene = rawScene.applyingCascade(from: config.general)
            let decision = SceneGearRouter.evaluate(scene)
            print("\(scene.id) — \(scene.name)")
            print("  gear   : \(decision.gear.rawValue)")
            print("  reason : \(decision.reasons.joined(separator: " "))")
            print("  audio  : system=\(scene.capturesSystemAudio) mic=\(scene.capturesMicrophone) separate_tracks=\(scene.separateAudioTracks)")
        }
    }

    private static func runStatus(args: [String]) throws {
        let wantsJSON = args.contains("--json")
        guard UnixSocketControlClient.isDaemonReachable() else {
            if wantsJSON {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(DaemonStatusSnapshot())
                print(String(data: data, encoding: .utf8) ?? "{}")
            } else {
                print("state: idle (Cambro.app daemon is not running)")
            }
            return
        }
        let resp = try UnixSocketControlClient.send(ControlRequest(action: .status))
        guard let s = resp.status else {
            if wantsJSON {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(DaemonStatusSnapshot())
                print(String(data: data, encoding: .utf8) ?? "{}")
            } else {
                print("state: unknown")
            }
            return
        }
        if wantsJSON {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(s)
            print(String(data: data, encoding: .utf8) ?? "{}")
            return
        }
        print("state          : \(s.state.rawValue)")
        if let scene = s.activeSceneID { print("active_scene   : \(scene)") }
        if let gear = s.activeGear { print("active_gear    : \(gear.rawValue)") }
        if let path = s.outputPath { print("output_path    : \(path)") }
        if s.state == .recording || s.state == .standbyReplay {
            print(String(format: "elapsed        : %.1fs (%lld bytes, %d markers, replay=%@)",
                         s.elapsedSeconds, s.recordedBytes, s.markerCount, s.replayBufferActive ? "on" : "off"))
        }
    }

    private static func runRecord(args: [String]) async throws {
        var sceneID: String?
        var windowID: UInt32?
        var regionRect: DisplayPointRect?
        var durationSeconds: Double?
        var outputPath: String?
        var disableMic = false
        var disableSysAudio = false
        var forceHeadless = false

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--scene" where i + 1 < args.count:
                sceneID = args[i + 1]; i += 2
            case "--window" where i + 1 < args.count:
                windowID = UInt32(args[i + 1]); i += 2
            case "--region" where i + 1 < args.count:
                regionRect = DisplayPointRect.parseCSV(args[i + 1]); i += 2
            case "--duration" where i + 1 < args.count:
                durationSeconds = Double(args[i + 1]); i += 2
            case "--out" where i + 1 < args.count:
                outputPath = args[i + 1]; i += 2
            case "--no-mic":
                disableMic = true; i += 1
            case "--no-system-audio":
                disableSysAudio = true; i += 1
            case "--headless":
                forceHeadless = true; i += 1
            default:
                i += 1
            }
        }

        let config = (try? CambroConfig.loadOrDefault()) ?? CambroConfig()
        var targetScene = config.scene(id: sceneID).applyingCascade(from: config.general)
        if let wid = windowID {
            targetScene.id = "cli-window-\(wid)"
            targetScene.videoSources = [
                VideoSourceSpec(id: "win", label: "Window \(wid)", kind: .window(windowID: wid, appBundleID: nil))
            ]
            targetScene.filters = []
        } else if let rect = regionRect {
            targetScene.id = "cli-region"
            targetScene.videoSources = [
                VideoSourceSpec(id: "reg", label: "Region", kind: .displayRegion(displayID: nil, rectPoints: rect))
            ]
            targetScene.filters = []
        }
        if disableMic {
            targetScene.audioBuses.removeAll {
                if case .microphone = $0.kind { return true }
                return false
            }
        }
        if disableSysAudio {
            targetScene.audioBuses.removeAll { $0.kind == .systemAudio }
        }

        let params = StartRecordingParams(
            sceneID: targetScene.id,
            adhocScene: targetScene,
            outputPath: outputPath,
            durationSeconds: durationSeconds
        )

        if !forceHeadless && UnixSocketControlClient.isDaemonReachable() {
            let resp = try UnixSocketControlClient.send(
                ControlRequest(action: .startRecording, startParams: params)
            )
            guard resp.ok, let snap = resp.status else {
                throw CaptureEngineError.streamFailed(resp.error ?? "Daemon start failed.")
            }
            print("Recording started via Cambro daemon (\(snap.activeGear?.rawValue ?? "gear1")) -> \(snap.outputPath ?? "")")
            return
        }

        // Standalone headless execution with clean SIGINT / SIGTERM finalization.
        let store = try RecordingStore()
        let post = PostCaptureOrchestrator()
        let session = CaptureSessionActor(
            store: store,
            configProvider: { config },
            postCaptureCallback: { rec, cfg in
                await post.runAll(record: rec, config: cfg)
            }
        )

        var headlessParams = params
        headlessParams.durationSeconds = nil
        let snap = try await session.startRecording(params: headlessParams)
        if let d = durationSeconds {
            print("Headless recording active -> \(snap.outputPath ?? "") (capturing for \(String(format: "%.1f", d))s; press Ctrl-C to stop early)...")
        } else {
            print("Headless recording active -> \(snap.outputPath ?? "") (press Ctrl-C to finalize)...")
        }

        let waiter = SignalWaiter()
        await waiter.waitUntilSignaledOrDuration(durationSeconds)

        if await session.statusSnapshot().state == .recording {
            print("Finalizing recording…")
            let completed = try await session.stopRecording()
            print("Saved recording: \(completed.mediaPath) (\(completed.byteSize) bytes)")
        }
    }

    private static func runStop() throws {
        let resp = try UnixSocketControlClient.send(ControlRequest(action: .stopRecording), timeoutSeconds: 20.0)
        guard resp.ok else {
            throw CaptureEngineError.streamFailed(resp.error ?? "Stop failed.")
        }
        if let rec = resp.completedRecording {
            print("Stopped & saved: \(rec.mediaPath) (\(String(format: "%.1fs", rec.durationSeconds)), \(rec.byteSize) bytes)")
        } else {
            print("Stopped.")
        }
    }

    private static func runMarker(args: [String]) throws {
        let note = args.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let resp = try UnixSocketControlClient.send(
            ControlRequest(action: .addMarker, markerLabel: note.isEmpty ? "CLI Marker" : note)
        )
        guard resp.ok else {
            throw CaptureEngineError.streamFailed(resp.error ?? "Failed to add marker.")
        }
        print("Marker added (#\(resp.status?.markerCount ?? 1)).")
    }

    private static func runReplay(args: [String]) throws {
        if args.contains("--standby-start") {
            var sceneID: String?
            if let sIdx = args.firstIndex(of: "--scene"), sIdx + 1 < args.count {
                sceneID = args[sIdx + 1]
            }
            let resp = try UnixSocketControlClient.send(
                ControlRequest(action: .startStandbyReplay, startParams: StartRecordingParams(sceneID: sceneID))
            )
            guard resp.ok else {
                throw CaptureEngineError.streamFailed(resp.error ?? "Failed to start standby replay.")
            }
            print("Standby 15s instant-replay buffer active (zero disk writes).")
            return
        }
        if args.contains("--standby-stop") {
            let resp = try UnixSocketControlClient.send(ControlRequest(action: .stopStandbyReplay))
            guard resp.ok else {
                throw CaptureEngineError.streamFailed(resp.error ?? "Failed to stop standby replay.")
            }
            print("Standby 15s instant-replay buffer stopped.")
            return
        }

        var secs = 15.0
        var outPath: String?
        var i = 0
        while i < args.count {
            if args[i] == "--seconds", i + 1 < args.count {
                secs = Double(args[i + 1]) ?? 15.0; i += 2
            } else if args[i] == "--out", i + 1 < args.count {
                outPath = args[i + 1]; i += 2
            } else {
                i += 1
            }
        }
        let resp = try UnixSocketControlClient.send(
            ControlRequest(action: .saveReplay, replaySeconds: secs, replayOutputPath: outPath),
            timeoutSeconds: 15.0
        )
        guard resp.ok, let path = resp.exportedClipPath else {
            throw CaptureEngineError.streamFailed(resp.error ?? "Replay export failed.")
        }
        print("Exported \(Int(secs))s instant replay: \(path)")
    }

    private static func runTranscribe(args: [String]) async throws {
        guard let first = args.first, !first.hasPrefix("-") else {
            throw SpeechTranscriptionError.audioExtractionFailed("Usage: cambro transcribe <media-path> [--format srt|vtt]")
        }
        var format: CaptionOutputFormat = .srt
        if let fmtIdx = args.firstIndex(of: "--format"), fmtIdx + 1 < args.count,
           let parsed = CaptionOutputFormat(rawValue: args[fmtIdx + 1].lowercased()) {
            format = parsed
        }
        let mediaURL = CambroPaths.expandTilde(first)
        let (cues, _, outURL) = try await SpeechAnalyzerTranscriber.transcribeMedia(
            at: mediaURL,
            format: format
        )
        print("Transcribed \(cues.count) cue(s) -> \(outURL.path)")
    }

    private static func printUsage() {
        print("""
        cambro — Native Apple Silicon Screen Recorder & Media Graph CLI

        Usage:
          cambro doctor [--json]
          cambro devices [--json]
          cambro scenes [--json]
          cambro status [--json]
          cambro record [--scene <id>] [--window <id>] [--region x,y,w,h] [--duration <s>] [--no-mic] [--no-system-audio] [--out <path>] [--headless]
          cambro stop
          cambro marker "<note>"
          cambro replay [--seconds 15] [--out <path>] | --standby-start [--scene <id>] | --standby-stop
          cambro transcribe <media-path> [--format srt|vtt]
        """)
    }
}
