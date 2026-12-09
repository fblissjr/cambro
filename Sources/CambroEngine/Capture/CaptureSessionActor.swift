import AVFoundation
import CambroCore
import CoreMedia
import Foundation

#if os(macOS)
import AppKit
import CoreGraphics
import ScreenCaptureKit
#endif

public struct DisplayDescriptor: Identifiable, Codable, Sendable, Equatable {
    public var id: UInt32
    public var width: Int
    public var height: Int

    public init(id: UInt32, width: Int, height: Int) {
        self.id = id
        self.width = width
        self.height = height
    }
}

public struct WindowDescriptor: Identifiable, Codable, Sendable, Equatable {
    public var id: UInt32
    public var title: String
    public var appName: String
    public var appBundleID: String
    public var width: Int
    public var height: Int

    public init(id: UInt32, title: String, appName: String, appBundleID: String, width: Int, height: Int) {
        self.id = id
        self.title = title
        self.appName = appName
        self.appBundleID = appBundleID
        self.width = width
        self.height = height
    }
}

public struct CaptureDeviceDescriptor: Identifiable, Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var isContinuityCamera: Bool

    public init(id: String, name: String, isContinuityCamera: Bool = false) {
        self.id = id
        self.name = name
        self.isContinuityCamera = isContinuityCamera
    }
}

public struct ShareableDeviceSummary: Codable, Sendable, Equatable {
    public var screenRecordingGranted: Bool
    public var microphoneStatus: String
    public var metalDeviceName: String?
    public var coreAudioProcessTapSupported: Bool
    public var displays: [DisplayDescriptor]
    public var windows: [WindowDescriptor]
    public var microphones: [CaptureDeviceDescriptor]
    public var cameras: [CaptureDeviceDescriptor]

    public init(
        screenRecordingGranted: Bool,
        microphoneStatus: String,
        metalDeviceName: String?,
        coreAudioProcessTapSupported: Bool,
        displays: [DisplayDescriptor],
        windows: [WindowDescriptor],
        microphones: [CaptureDeviceDescriptor],
        cameras: [CaptureDeviceDescriptor]
    ) {
        self.screenRecordingGranted = screenRecordingGranted
        self.microphoneStatus = microphoneStatus
        self.metalDeviceName = metalDeviceName
        self.coreAudioProcessTapSupported = coreAudioProcessTapSupported
        self.displays = displays
        self.windows = windows
        self.microphones = microphones
        self.cameras = cameras
    }
}

public enum CaptureEngineError: LocalizedError, Sendable {
    case unsupportedPlatform
    case screenRecordingPermissionDenied
    case alreadyRecording
    case notRecording
    case noDisplayFound
    case windowNotFound(UInt32)
    case replayBufferInactive
    case streamFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            return "Desktop screen capture is only supported on macOS."
        case .screenRecordingPermissionDenied:
            return "Screen Recording permission has not been granted in System Settings > Privacy & Security > Screen & System Audio Recording."
        case .alreadyRecording:
            return "A recording or standby replay session is already active."
        case .notRecording:
            return "No recording session is currently active."
        case .noDisplayFound:
            return "No active macOS display was returned by ScreenCaptureKit."
        case .windowNotFound(let wid):
            return "Window ID \(wid) is no longer visible."
        case .replayBufferInactive:
            return "The 15-second instant replay buffer is not active on this session."
        case .streamFailed(let detail):
            return "ScreenCaptureKit session failed: \(detail)"
        }
    }
}

public enum ShareableContentCatalog {
    public static func probe(includeWindows: Bool = true) async -> ShareableDeviceSummary {
        let micAuth: String
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: micAuth = "authorized"
        case .notDetermined: micAuth = "not_determined"
        case .denied: micAuth = "denied"
        case .restricted: micAuth = "restricted"
        @unknown default: micAuth = "unknown"
        }

        let metalName = (try? MetalCompositor())?.device.name

        #if os(macOS)
        let screenGranted = CGPreflightScreenCaptureAccess()
        let micSession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        )
        let mics = micSession.devices.map {
            CaptureDeviceDescriptor(id: $0.uniqueID, name: $0.localizedName)
        }

        let camSession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .continuityCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        let cams = camSession.devices.map {
            CaptureDeviceDescriptor(
                id: $0.uniqueID,
                name: $0.localizedName,
                isContinuityCamera: $0.deviceType == .continuityCamera
            )
        }

        var displays: [DisplayDescriptor] = []
        var windows: [WindowDescriptor] = []
        if screenGranted,
           let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) {
            displays = content.displays.map {
                DisplayDescriptor(id: $0.displayID, width: $0.width, height: $0.height)
            }
            if includeWindows {
                let ownBundle = Bundle.main.bundleIdentifier
                windows = content.windows.compactMap { win in
                    guard win.frame.width >= 80, win.frame.height >= 60 else { return nil }
                    let appName = win.owningApplication?.applicationName ?? ""
                    let bundleID = win.owningApplication?.bundleIdentifier ?? ""
                    if let ownBundle, bundleID == ownBundle { return nil }
                    let title = win.title ?? ""
                    if appName.isEmpty && title.isEmpty { return nil }
                    return WindowDescriptor(
                        id: win.windowID,
                        title: title.isEmpty ? appName : title,
                        appName: appName,
                        appBundleID: bundleID,
                        width: Int(win.frame.width),
                        height: Int(win.frame.height)
                    )
                }
            }
        }

        return ShareableDeviceSummary(
            screenRecordingGranted: screenGranted,
            microphoneStatus: micAuth,
            metalDeviceName: metalName,
            coreAudioProcessTapSupported: true,
            displays: displays,
            windows: windows,
            microphones: mics,
            cameras: cams
        )
        #else
        return ShareableDeviceSummary(
            screenRecordingGranted: false,
            microphoneStatus: micAuth,
            metalDeviceName: metalName,
            coreAudioProcessTapSupported: false,
            displays: [],
            windows: [],
            microphones: [],
            cameras: []
        )
        #endif
    }

    #if os(macOS)
    @discardableResult
    public static func requestScreenCapturePermissionIfNeeded() -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }
        return CGRequestScreenCaptureAccess()
    }
    #endif
}

#if os(macOS)
private final class DirectRecordingDelegateBridge: NSObject, SCStreamDelegate, SCRecordingOutputDelegate, SCClipBufferingOutputDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var startContinuation: CheckedContinuation<Void, any Error>?
    private var finishContinuation: CheckedContinuation<Void, any Error>?
    private var lastError: (any Error)?

    nonisolated(nonsending) func waitForStart(on stream: SCStream) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            lock.withLock {
                self.startContinuation = cont
            }
            stream.startCapture { [weak self] error in
                if let error {
                    self?.takeStartContinuation()?.resume(throwing: error)
                }
            }
        }
    }

    nonisolated(nonsending) func waitForFinish(on stream: SCStream) async throws {
        let alreadyFailed: (any Error)? = lock.withLock { lastError }
        if let alreadyFailed {
            throw alreadyFailed
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            lock.withLock {
                self.finishContinuation = cont
            }
            stream.stopCapture { [weak self] error in
                if let error {
                    self?.takeFinishContinuation()?.resume(throwing: error)
                }
            }
        }
    }

    private func takeStartContinuation() -> CheckedContinuation<Void, any Error>? {
        lock.withLock {
            let pending = startContinuation
            startContinuation = nil
            return pending
        }
    }

    private func takeFinishContinuation() -> CheckedContinuation<Void, any Error>? {
        lock.withLock {
            let pending = finishContinuation
            finishContinuation = nil
            return pending
        }
    }

    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        takeStartContinuation()?.resume(returning: ())
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: any Error) {
        let (startCont, finishCont) = lock.withLock { () -> (CheckedContinuation<Void, any Error>?, CheckedContinuation<Void, any Error>?) in
            lastError = error
            let s = startContinuation
            let f = finishContinuation
            startContinuation = nil
            finishContinuation = nil
            return (s, f)
        }
        startCont?.resume(throwing: error)
        finishCont?.resume(throwing: error)
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        takeFinishContinuation()?.resume(returning: ())
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let (startCont, finishCont) = lock.withLock { () -> (CheckedContinuation<Void, any Error>?, CheckedContinuation<Void, any Error>?) in
            lastError = error
            let s = startContinuation
            let f = finishContinuation
            startContinuation = nil
            finishContinuation = nil
            return (s, f)
        }
        startCont?.resume(throwing: error)
        finishCont?.resume(throwing: error)
    }
}

private final class DirectRecordingSession: @unchecked Sendable {
    let scene: SceneSpec
    let gear: ExecutionGear
    let outputURL: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let audioTrackCount: Int
    let stream: SCStream
    let recordingOutput: SCRecordingOutput
    let clipBufferingOutput: SCClipBufferingOutput?
    let bridge: DirectRecordingDelegateBridge
    let startedAtDate: Date

    init(
        scene: SceneSpec,
        gear: ExecutionGear,
        outputURL: URL,
        pixelWidth: Int,
        pixelHeight: Int,
        audioTrackCount: Int,
        stream: SCStream,
        recordingOutput: SCRecordingOutput,
        clipBufferingOutput: SCClipBufferingOutput?,
        bridge: DirectRecordingDelegateBridge
    ) {
        self.scene = scene
        self.gear = gear
        self.outputURL = outputURL
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.audioTrackCount = audioTrackCount
        self.stream = stream
        self.recordingOutput = recordingOutput
        self.clipBufferingOutput = clipBufferingOutput
        self.bridge = bridge
        self.startedAtDate = Date()
    }
}

private final class StandbyReplaySession: @unchecked Sendable {
    let scene: SceneSpec
    let pixelWidth: Int
    let pixelHeight: Int
    let audioTrackCount: Int
    let stream: SCStream
    let clipBufferingOutput: SCClipBufferingOutput
    let bridge: DirectRecordingDelegateBridge
    let startedAtDate: Date

    init(
        scene: SceneSpec,
        pixelWidth: Int,
        pixelHeight: Int,
        audioTrackCount: Int,
        stream: SCStream,
        clipBufferingOutput: SCClipBufferingOutput,
        bridge: DirectRecordingDelegateBridge
    ) {
        self.scene = scene
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.audioTrackCount = audioTrackCount
        self.stream = stream
        self.clipBufferingOutput = clipBufferingOutput
        self.bridge = bridge
        self.startedAtDate = Date()
    }
}
#endif

public actor CaptureSessionActor {
    public typealias PostCaptureCallback = @Sendable (RecordingRecord, CambroConfig) async -> RecordingRecord

    private let store: RecordingStore
    private var configProvider: @Sendable () -> CambroConfig
    private var postCaptureCallback: PostCaptureCallback?

    private var state: RecordingLifecycleState = .idle
    private var activeScene: SceneSpec?
    private var activeGear: ExecutionGear?
    private var activeEventWriter: EventTrackWriter?
    private var autoStopTask: Task<Void, Never>?

    #if os(macOS)
    private var activeDirectSession: DirectRecordingSession?
    private var activeGear2Session: LiveGear2Session?
    private var activeStandbyReplay: StandbyReplaySession?
    private var activeInputMonitor: InputTelemetryMonitor?
    private nonisolated(unsafe) var workspaceObserver: (any NSObjectProtocol)?
    #endif

    public init(
        store: RecordingStore,
        configProvider: @escaping @Sendable () -> CambroConfig = {
            (try? CambroConfig.loadOrDefault()) ?? CambroConfig()
        },
        postCaptureCallback: PostCaptureCallback? = nil
    ) {
        self.store = store
        self.configProvider = configProvider
        self.postCaptureCallback = postCaptureCallback
    }

    public func setPostCaptureCallback(_ callback: PostCaptureCallback?) {
        self.postCaptureCallback = callback
    }

    public func currentConfig() -> CambroConfig {
        configProvider()
    }

    public func statusSnapshot() async -> DaemonStatusSnapshot {
        let markerCount = await activeEventWriter?.markerCount ?? 0
        #if os(macOS)
        if let session = activeDirectSession {
            let recDur = CMTimeGetSeconds(session.recordingOutput.recordedDuration)
            let elapsed = recDur.isFinite && recDur > 0
                ? recDur
                : Date().timeIntervalSince(session.startedAtDate)
            return DaemonStatusSnapshot(
                state: state,
                activeSceneID: session.scene.id,
                activeGear: session.gear,
                outputPath: session.outputURL.path,
                eventsSidecarPath: activeEventWriter?.fileURL.path,
                elapsedSeconds: max(0, elapsed),
                recordedBytes: Int64(session.recordingOutput.recordedFileSize),
                replayBufferActive: session.clipBufferingOutput != nil,
                markerCount: markerCount
            )
        }
        if let gear2 = activeGear2Session {
            return DaemonStatusSnapshot(
                state: state,
                activeSceneID: gear2.scene.id,
                activeGear: .metalCompositor,
                outputPath: gear2.outputURL.path,
                eventsSidecarPath: activeEventWriter?.fileURL.path,
                elapsedSeconds: max(0, gear2.currentElapsedSeconds()),
                recordedBytes: gear2.currentByteSize(),
                replayBufferActive: gear2.clipBufferingOutput != nil,
                markerCount: markerCount,
                audioPeakDB: gear2.currentPeakDB()
            )
        }
        if let standby = activeStandbyReplay {
            return DaemonStatusSnapshot(
                state: .standbyReplay,
                activeSceneID: standby.scene.id,
                activeGear: .directRecordingOutput,
                elapsedSeconds: max(0, Date().timeIntervalSince(standby.startedAtDate)),
                recordedBytes: 0,
                replayBufferActive: true,
                markerCount: 0
            )
        }
        #endif
        return DaemonStatusSnapshot(
            state: state,
            activeSceneID: activeScene?.id,
            activeGear: activeGear,
            markerCount: markerCount
        )
    }

    public func startStandbyReplay(sceneID: String? = nil) async throws -> DaemonStatusSnapshot {
        #if !os(macOS)
        throw CaptureEngineError.unsupportedPlatform
        #else
        guard state == .idle else {
            throw CaptureEngineError.alreadyRecording
        }
        guard ShareableContentCatalog.requestScreenCapturePermissionIfNeeded() else {
            throw CaptureEngineError.screenRecordingPermissionDenied
        }

        state = .starting
        do {
            let config = configProvider()
            let scene = config.scene(id: sceneID).applyingCascade(from: config.general)
            try await ensureMediaPermissions(for: scene)
            let (filter, streamConfig, pixelDims) = try await buildFilterAndStreamConfig(for: scene)

            let bridge = DirectRecordingDelegateBridge()
            let stream = SCStream(filter: filter, configuration: streamConfig, delegate: bridge)
            try await stream.startCapture()

            let clip = SCClipBufferingOutput(delegate: bridge)
            do {
                try stream.addClipBufferingOutput(clip)
            } catch {
                try? await stream.stopCapture()
                throw error
            }

            let tracks = computeDirectAudioTrackCount(scene: scene)
            self.activeScene = scene
            self.activeGear = .directRecordingOutput
            self.activeStandbyReplay = StandbyReplaySession(
                scene: scene,
                pixelWidth: pixelDims.width,
                pixelHeight: pixelDims.height,
                audioTrackCount: tracks,
                stream: stream,
                clipBufferingOutput: clip,
                bridge: bridge
            )
            self.state = .standbyReplay
            return await statusSnapshot()
        } catch {
            self.state = .idle
            self.activeScene = nil
            self.activeGear = nil
            throw error
        }
        #endif
    }

    public func stopStandbyReplay() async throws -> DaemonStatusSnapshot {
        #if !os(macOS)
        throw CaptureEngineError.unsupportedPlatform
        #else
        guard state == .standbyReplay, let standby = activeStandbyReplay else {
            throw CaptureEngineError.replayBufferInactive
        }
        state = .stopping
        try? standby.stream.removeClipBufferingOutput(standby.clipBufferingOutput)
        try? await standby.stream.stopCapture()
        self.activeStandbyReplay = nil
        self.activeScene = nil
        self.activeGear = nil
        self.state = .idle
        return await statusSnapshot()
        #endif
    }

    public func startRecording(params: StartRecordingParams) async throws -> DaemonStatusSnapshot {
        #if !os(macOS)
        throw CaptureEngineError.unsupportedPlatform
        #else
        if state == .standbyReplay {
            _ = try await stopStandbyReplay()
        }
        guard state == .idle else {
            throw CaptureEngineError.alreadyRecording
        }
        guard ShareableContentCatalog.requestScreenCapturePermissionIfNeeded() else {
            throw CaptureEngineError.screenRecordingPermissionDenied
        }

        state = .starting
        do {
            let config = configProvider()
            let rawScene = params.adhocScene ?? config.scene(id: params.sceneID)
            let scene = rawScene.applyingCascade(from: config.general)
            try await ensureMediaPermissions(for: scene)
            let decision = SceneGearRouter.evaluate(scene)
            let outputURL = try prepareOutputURL(explicitPath: params.outputPath, scene: scene, config: config)
            let (filter, streamConfig, pixelDims) = try await buildFilterAndStreamConfig(for: scene)

            var eventWriter: EventTrackWriter?
            if scene.writeEventsSidecar {
                let sidecarURL = EventTrackCodec.sidecarURL(for: outputURL)
                let writer = try EventTrackWriter(fileURL: sidecarURL)
                try await writer.append(
                    kind: .sessionStarted,
                    label: scene.name,
                    metadata: [
                        "scene_id": scene.id,
                        "gear": decision.gear.rawValue,
                        "width": "\(pixelDims.width)",
                        "height": "\(pixelDims.height)",
                    ]
                )
                eventWriter = writer
            }

            switch decision.gear {
            case .directRecordingOutput:
                let bridge = DirectRecordingDelegateBridge()
                let stream = SCStream(filter: filter, configuration: streamConfig, delegate: bridge)

                let recConfig = SCRecordingOutputConfiguration()
                recConfig.outputURL = outputURL
                recConfig.outputFileType = scene.container == .mov ? .mov : .mp4
                let desiredCodec: AVVideoCodecType = (scene.codec == .h264) ? .h264 : .hevc
                if recConfig.availableVideoCodecTypes.contains(desiredCodec) {
                    recConfig.videoCodecType = desiredCodec
                }
                recConfig.mixesAudioWithMicrophone = !scene.separateAudioTracks

                let recOutput = SCRecordingOutput(configuration: recConfig, delegate: bridge)
                try stream.addRecordingOutput(recOutput)
                try await bridge.waitForStart(on: stream)

                var clipOutput: SCClipBufferingOutput?
                if scene.replayBufferEnabled {
                    let clip = SCClipBufferingOutput(delegate: bridge)
                    if (try? stream.addClipBufferingOutput(clip)) != nil {
                        clipOutput = clip
                    }
                }

                let trackCount = computeDirectAudioTrackCount(scene: scene)
                self.activeDirectSession = DirectRecordingSession(
                    scene: scene,
                    gear: .directRecordingOutput,
                    outputURL: outputURL,
                    pixelWidth: pixelDims.width,
                    pixelHeight: pixelDims.height,
                    audioTrackCount: trackCount,
                    stream: stream,
                    recordingOutput: recOutput,
                    clipBufferingOutput: clipOutput,
                    bridge: bridge
                )

            case .metalCompositor:
                let registeredNodes = await NodeRegistry.shared.snapshotFilters()
                let gear2 = try await LiveGear2Session(
                    scene: scene,
                    outputURL: outputURL,
                    filter: filter,
                    streamConfig: streamConfig,
                    pixelWidth: pixelDims.width,
                    pixelHeight: pixelDims.height,
                    registeredNodes: registeredNodes,
                    eventWriter: eventWriter
                )
                self.activeGear2Session = gear2
            }

            if let writer = eventWriter {
                installWorkspaceObserver(writer: writer)
                let inputMon = InputTelemetryMonitor(writer: writer)
                self.activeInputMonitor = inputMon
                await MainActor.run {
                    inputMon.start()
                }
            }

            self.activeScene = scene
            self.activeGear = decision.gear
            self.activeEventWriter = eventWriter
            self.state = .recording

            if let duration = params.durationSeconds, duration > 0 {
                self.autoStopTask?.cancel()
                self.autoStopTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(duration))
                    guard !Task.isCancelled else { return }
                    _ = try? await self?.stopRecording()
                }
            }

            return await statusSnapshot()
        } catch {
            if let writer = activeEventWriter {
                try? await writer.close()
            }
            self.state = .idle
            self.activeScene = nil
            self.activeGear = nil
            self.activeEventWriter = nil
            throw error
        }
        #endif
    }

    public func addMarker(_ label: String) async throws -> DaemonStatusSnapshot {
        guard state == .recording else {
            throw CaptureEngineError.notRecording
        }
        let clean = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            return await statusSnapshot()
        }
        try await activeEventWriter?.append(kind: .chapterMarker, label: clean)
        return await statusSnapshot()
    }

    public func saveReplayClip(
        durationSeconds: Double = 15.0,
        explicitOutputPath: String? = nil
    ) async throws -> RecordingRecord {
        #if !os(macOS)
        throw CaptureEngineError.unsupportedPlatform
        #else
        let clipOutput: SCClipBufferingOutput
        let scene: SceneSpec
        let clipGear: ExecutionGear
        let defaultDir: URL
        let fallbackWidth: Int
        let fallbackHeight: Int
        let fallbackAudioTracks: Int

        if state == .recording, let session = activeDirectSession, let activeClip = session.clipBufferingOutput {
            clipOutput = activeClip
            scene = session.scene
            clipGear = .directRecordingOutput
            defaultDir = session.outputURL.deletingLastPathComponent()
            fallbackWidth = session.pixelWidth
            fallbackHeight = session.pixelHeight
            fallbackAudioTracks = session.audioTrackCount
        } else if state == .recording, let gear2 = activeGear2Session, let activeClip = gear2.clipBufferingOutput {
            clipOutput = activeClip
            scene = gear2.scene
            clipGear = .metalCompositor
            defaultDir = gear2.outputURL.deletingLastPathComponent()
            fallbackWidth = gear2.pixelWidth
            fallbackHeight = gear2.pixelHeight
            fallbackAudioTracks = gear2.audioTrackCount
        } else if state == .standbyReplay, let standby = activeStandbyReplay {
            clipOutput = standby.clipBufferingOutput
            scene = standby.scene
            clipGear = .directRecordingOutput
            defaultDir = configProvider().general.resolvedOutputDirectoryURL
            fallbackWidth = standby.pixelWidth
            fallbackHeight = standby.pixelHeight
            fallbackAudioTracks = standby.audioTrackCount
        } else {
            throw CaptureEngineError.replayBufferInactive
        }

        let clamped = min(max(durationSeconds, 1.0), 15.0)
        let clipURL: URL
        if let explicitOutputPath, !explicitOutputPath.isEmpty {
            clipURL = CambroPaths.expandTilde(explicitOutputPath)
        } else {
            let stamp = Self.timestampToken()
            clipURL = defaultDir.appendingPathComponent("replay-\(stamp).\(scene.container.fileExtension)")
        }
        try FileManager.default.createDirectory(at: clipURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            clipOutput.exportClip(to: clipURL, duration: clamped) { err in
                if let err {
                    cont.resume(throwing: err)
                } else {
                    cont.resume(returning: ())
                }
            }
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: clipURL.path)
        let byteSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let asset = AVURLAsset(url: clipURL)
        let loadedDur = (try? await asset.load(.duration)).map { CMTimeGetSeconds($0) }
        let finalDur = (loadedDur?.isFinite == true && (loadedDur ?? 0) > 0) ? (loadedDur ?? clamped) : clamped
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio).count) ?? fallbackAudioTracks

        let replayRecord = RecordingRecord(
            title: clipURL.deletingPathExtension().lastPathComponent,
            sceneID: scene.id,
            gear: clipGear,
            mediaPath: clipURL.path,
            durationSeconds: finalDur,
            byteSize: byteSize,
            width: fallbackWidth,
            height: fallbackHeight,
            audioTrackCount: audioTracks
        )
        try await store.upsert(replayRecord)

        try? await activeEventWriter?.append(
            kind: .replayExported,
            label: clipURL.lastPathComponent,
            metadata: ["duration_seconds": String(format: "%.1f", finalDur), "path": clipURL.path]
        )
        return replayRecord
        #endif
    }

    public func stopRecording() async throws -> RecordingRecord {
        #if !os(macOS)
        throw CaptureEngineError.unsupportedPlatform
        #else
        guard state == .recording else {
            throw CaptureEngineError.notRecording
        }
        state = .stopping
        autoStopTask?.cancel()
        autoStopTask = nil
        removeWorkspaceObserver()
        if let inputMon = activeInputMonitor {
            self.activeInputMonitor = nil
            await MainActor.run {
                inputMon.stop()
            }
        }

        let outputURL: URL
        let scene: SceneSpec
        let gear: ExecutionGear
        let duration: Double
        let diskSize: Int64
        let pixelWidth: Int
        let pixelHeight: Int
        let audioTrackCount: Int

        if let session = activeDirectSession {
            if let clip = session.clipBufferingOutput {
                try? session.stream.removeClipBufferingOutput(clip)
            }
            try await session.bridge.waitForFinish(on: session.stream)

            let recDur = CMTimeGetSeconds(session.recordingOutput.recordedDuration)
            duration = (recDur.isFinite && recDur > 0)
                ? recDur
                : Date().timeIntervalSince(session.startedAtDate)
            let fileAttrs = try? FileManager.default.attributesOfItem(atPath: session.outputURL.path)
            diskSize = (fileAttrs?[.size] as? NSNumber)?.int64Value ?? Int64(session.recordingOutput.recordedFileSize)
            outputURL = session.outputURL
            scene = session.scene
            gear = session.gear
            pixelWidth = session.pixelWidth
            pixelHeight = session.pixelHeight
            audioTrackCount = session.audioTrackCount
            self.activeDirectSession = nil
        } else if let gear2 = activeGear2Session {
            let summary = try await gear2.stop()
            duration = summary.durationSeconds
            diskSize = summary.byteSize
            outputURL = gear2.outputURL
            scene = gear2.scene
            gear = .metalCompositor
            pixelWidth = summary.width
            pixelHeight = summary.height
            audioTrackCount = summary.audioTrackCount
            self.activeGear2Session = nil
        } else {
            self.state = .idle
            throw CaptureEngineError.notRecording
        }

        var markers: [String] = []
        var eventsPath: String?
        if let writer = activeEventWriter {
            markers = await writer.markers
            eventsPath = writer.fileURL.path
            try? await writer.append(
                kind: .sessionStopped,
                metadata: [
                    "duration_seconds": String(format: "%.2f", duration),
                    "byte_size": "\(diskSize)",
                ]
            )
            try? await writer.close()
        }

        var record = RecordingRecord(
            title: outputURL.deletingPathExtension().lastPathComponent,
            sceneID: scene.id,
            gear: gear,
            mediaPath: outputURL.path,
            eventsPath: eventsPath,
            durationSeconds: max(0.01, duration),
            byteSize: max(0, diskSize),
            width: pixelWidth,
            height: pixelHeight,
            audioTrackCount: audioTrackCount,
            markers: markers
        )

        self.activeEventWriter = nil
        self.activeScene = nil
        self.activeGear = nil
        self.state = .idle

        try await store.upsert(record)
        let cfg = configProvider()
        if let postCaptureCallback {
            record = await postCaptureCallback(record, cfg)
            try await store.upsert(record)
        }
        return record
        #endif
    }

    public func handleControlRequest(_ request: ControlRequest) async -> ControlResponse {
        do {
            switch request.action {
            case .ping, .status:
                return ControlResponse(ok: true, status: await statusSnapshot())
            case .listScenes:
                return ControlResponse(ok: true, status: await statusSnapshot(), scenes: configProvider().scenes)
            case .listRecordings:
                let rows = try await store.listRecent(limit: request.limit ?? 25)
                return ControlResponse(ok: true, status: await statusSnapshot(), recordings: rows)
            case .startRecording:
                let snap = try await startRecording(params: request.startParams ?? StartRecordingParams())
                return ControlResponse(ok: true, status: snap)
            case .stopRecording:
                let completed = try await stopRecording()
                return ControlResponse(ok: true, status: await statusSnapshot(), completedRecording: completed)
            case .addMarker:
                let snap = try await addMarker(request.markerLabel ?? "Marker")
                return ControlResponse(ok: true, status: snap)
            case .saveReplay:
                let rec = try await saveReplayClip(
                    durationSeconds: request.replaySeconds ?? 15.0,
                    explicitOutputPath: request.replayOutputPath
                )
                return ControlResponse(
                    ok: true,
                    status: await statusSnapshot(),
                    savedReplayRecord: rec,
                    exportedClipPath: rec.mediaPath
                )
            case .startStandbyReplay:
                let snap = try await startStandbyReplay(sceneID: request.startParams?.sceneID)
                return ControlResponse(ok: true, status: snap)
            case .stopStandbyReplay:
                let snap = try await stopStandbyReplay()
                return ControlResponse(ok: true, status: snap)
            }
        } catch {
            return ControlResponse(ok: false, error: error.localizedDescription, status: await statusSnapshot())
        }
    }

    #if os(macOS)
    private func ensureMediaPermissions(for scene: SceneSpec) async throws {
        if scene.capturesMicrophone {
            let status = AVCaptureDevice.authorizationStatus(for: .audio)
            switch status {
            case .authorized:
                break
            case .notDetermined:
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                if !granted {
                    throw CaptureEngineError.streamFailed(
                        "Microphone permission was denied. Enable it in System Settings > Privacy & Security > Microphone or mute the microphone bus."
                    )
                }
            case .denied, .restricted:
                throw CaptureEngineError.streamFailed(
                    "Microphone permission is denied. Enable it in System Settings > Privacy & Security > Microphone or mute the microphone bus."
                )
            @unknown default:
                break
            }
        }

        let needsCamera = scene.videoSources.contains { src in
            guard src.isEnabled else { return false }
            if case .camera = src.kind { return true }
            return false
        }
        if needsCamera {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            switch status {
            case .authorized:
                break
            case .notDetermined:
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                if !granted {
                    throw CaptureEngineError.streamFailed(
                        "Camera permission was denied. Enable it in System Settings > Privacy & Security > Camera or disable the camera PiP layer."
                    )
                }
            case .denied, .restricted:
                throw CaptureEngineError.streamFailed(
                    "Camera permission is denied. Enable it in System Settings > Privacy & Security > Camera or disable the camera PiP layer."
                )
            @unknown default:
                break
            }
        }
    }

    private func buildFilterAndStreamConfig(
        for scene: SceneSpec
    ) async throws -> (SCContentFilter, SCStreamConfiguration, (width: Int, height: Int)) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ownBundle = Bundle.main.bundleIdentifier
        let ownWindows = content.windows.filter { win in
            guard let ownBundle else { return false }
            return win.owningApplication?.bundleIdentifier == ownBundle
        }

        let primarySource = scene.videoSources.first(where: { $0.isEnabled && $0.kind.isDirectScreenCaptureCompatible })?.kind
            ?? scene.videoSources.first(where: \.isEnabled)?.kind
            ?? .primaryDisplay

        let filter: SCContentFilter
        let streamConfig = SCStreamConfiguration()
        let pixelDims: (width: Int, height: Int)

        switch primarySource {
        case .window(let windowID, _):
            guard let targetWin = content.windows.first(where: { $0.windowID == windowID }) else {
                throw CaptureEngineError.windowNotFound(windowID)
            }
            filter = SCContentFilter(desktopIndependentWindow: targetWin)
            let ptRect = DisplayPointRect(
                x: 0,
                y: 0,
                width: Double(targetWin.frame.width),
                height: Double(targetWin.frame.height)
            )
            pixelDims = ptRect.evenPixelDimensions(pointPixelScale: Double(filter.pointPixelScale))

        case .displayRegion(let displayID, let rectPoints):
            guard let targetDisplay = resolveDisplay(id: displayID, from: content.displays) else {
                throw CaptureEngineError.noDisplayFound
            }
            filter = SCContentFilter(display: targetDisplay, excludingWindows: ownWindows)
            streamConfig.sourceRect = CGRect(
                x: rectPoints.x,
                y: rectPoints.y,
                width: rectPoints.width,
                height: rectPoints.height
            )
            pixelDims = rectPoints.evenPixelDimensions(pointPixelScale: Double(filter.pointPixelScale))

        case .display(let displayID):
            guard let targetDisplay = resolveDisplay(id: displayID, from: content.displays) else {
                throw CaptureEngineError.noDisplayFound
            }
            filter = SCContentFilter(display: targetDisplay, excludingWindows: ownWindows)
            let ptRect = DisplayPointRect(
                x: 0,
                y: 0,
                width: Double(filter.contentRect.width > 0 ? filter.contentRect.width : CGFloat(targetDisplay.width)),
                height: Double(filter.contentRect.height > 0 ? filter.contentRect.height : CGFloat(targetDisplay.height))
            )
            pixelDims = ptRect.evenPixelDimensions(pointPixelScale: Double(filter.pointPixelScale))

        case .primaryDisplay, .camera, .remoteIOSPeer:
            guard let targetDisplay = content.displays.first else {
                throw CaptureEngineError.noDisplayFound
            }
            filter = SCContentFilter(display: targetDisplay, excludingWindows: ownWindows)
            let ptRect = DisplayPointRect(
                x: 0,
                y: 0,
                width: Double(filter.contentRect.width > 0 ? filter.contentRect.width : CGFloat(targetDisplay.width)),
                height: Double(filter.contentRect.height > 0 ? filter.contentRect.height : CGFloat(targetDisplay.height))
            )
            pixelDims = ptRect.evenPixelDimensions(pointPixelScale: Double(filter.pointPixelScale))
        }

        streamConfig.width = pixelDims.width
        streamConfig.height = pixelDims.height
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, scene.fps)))
        streamConfig.showsCursor = scene.showsCursor
        streamConfig.showMouseClicks = scene.showMouseClicks
        if scene.showMouseClicks {
            streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        }
        streamConfig.capturesAudio = scene.capturesSystemAudio
        streamConfig.excludesCurrentProcessAudio = true
        streamConfig.sampleRate = 48_000
        streamConfig.channelCount = 2

        let capturesMic = scene.capturesMicrophone
        streamConfig.captureMicrophone = capturesMic
        if let micOpt = scene.activeMicrophoneDeviceID, let explicitID = micOpt {
            streamConfig.microphoneCaptureDeviceID = explicitID
        }

        return (filter, streamConfig, pixelDims)
    }

    private func computeDirectAudioTrackCount(scene: SceneSpec) -> Int {
        let capturesMic = scene.capturesMicrophone
        if scene.capturesSystemAudio && capturesMic {
            return scene.separateAudioTracks ? 2 : 1
        } else if scene.capturesSystemAudio || capturesMic {
            return 1
        }
        return 0
    }

    private func resolveDisplay(id: UInt32?, from displays: [SCDisplay]) -> SCDisplay? {
        if let id {
            return displays.first(where: { $0.displayID == id })
        }
        return displays.first
    }

    private func prepareOutputURL(explicitPath: String?, scene: SceneSpec, config: CambroConfig) throws -> URL {
        if let explicitPath, !explicitPath.isEmpty {
            let url = CambroPaths.expandTilde(explicitPath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            return url
        }
        let dir = config.general.resolvedOutputDirectoryURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let filename = "\(Self.timestampToken())-\(scene.id).\(scene.container.fileExtension)"
        return dir.appendingPathComponent(filename)
    }

    private func installWorkspaceObserver(writer: EventTrackWriter) {
        removeWorkspaceObserver()
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let name = app.localizedName ?? "App"
            let bundleID = app.bundleIdentifier
            Task {
                try? await writer.append(
                    kind: .activeWindowChanged,
                    label: name,
                    appBundleID: bundleID
                )
            }
        }
    }

    private func removeWorkspaceObserver() {
        if let obs = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceObserver = nil
        }
    }
    #endif

    private static func timestampToken() -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd-HHmmss"
        return fmt.string(from: Date())
    }
}
