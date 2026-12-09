import CambroCore
import CambroEngine
import CambroPost
import Foundation
import Observation

#if os(macOS)
import AppKit
import ScreenCaptureKit
#elseif os(iOS)
import UIKit
#endif

public enum StudioSidebarItem: Hashable, Sendable {
    case scene(String)
    case recording(String)
}

private nonisolated final class LiveConfigBox: @unchecked Sendable {
    private let lock = NSLock()
    private var config: CambroConfig

    init(_ initial: CambroConfig) {
        self.config = initial
    }

    func update(_ newConfig: CambroConfig) {
        lock.withLock { config = newConfig }
    }

    func snapshot() -> CambroConfig {
        lock.withLock { config }
    }
}

@Observable
public final class CambroStudioController {
    public var config: CambroConfig
    public var scenes: [SceneSpec]
    public var recordings: [RecordingRecord] = []
    public var selectedItem: StudioSidebarItem?
    public var selectedSceneID: String
    public var status: DaemonStatusSnapshot = DaemonStatusSnapshot()
    public var deviceSummary: ShareableDeviceSummary?
    public var discoveredShaders: [String] = []
    public var isInspectorPresented: Bool = true
    public var isLivePreviewEnabled: Bool = false
    public var markerDraft: String = ""
    public var processTapBundleDraft: String = ""
    public var countdownRemaining: Int?
    public var lastBannerMessage: String?
    public var lastErrorMessage: String?

    /// Optional AppKit hooks installed by `CambroMacApp`.
    public var onRecordingStateChanged: ((DaemonStatusSnapshot) -> Void)?
    public var onRequestInteractiveRegionCapture: (() -> Void)?
    public var onTransientFeedback: ((String) -> Void)?

    private let liveConfigBox: LiveConfigBox
    private var store: RecordingStore?
    private var sessionActor: CaptureSessionActor?
    private var controlServer: UnixSocketControlServer?
    private let postOrchestrator = PostCaptureOrchestrator()
    private var statusTickerTask: Task<Void, Never>?

    public init(bootDaemon: Bool = true) {
        let loaded = (try? CambroConfig.loadOrDefault()) ?? CambroConfig()
        self.config = loaded
        self.scenes = loaded.scenes
        self.liveConfigBox = LiveConfigBox(loaded)
        let firstSceneID = loaded.scenes.first?.id ?? "quick-display"
        self.selectedSceneID = firstSceneID
        self.selectedItem = .scene(firstSceneID)
        self.discoveredShaders = NodeRegistry.shared.discoverUserShaderNames()

        if bootDaemon {
            Task {
                await bootstrapEngine()
            }
        }
    }

    public var isRecording: Bool {
        status.state == .recording || status.state == .starting
    }

    public var isStandbyReplayActive: Bool {
        status.state == .standbyReplay
    }

    public var canSaveReplay: Bool {
        status.replayBufferActive && (status.state == .recording || status.state == .standbyReplay)
    }

    public var activeSelectedScene: SceneSpec {
        scenes.first(where: { $0.id == selectedSceneID }) ?? scenes.first ?? SceneSpec.defaultScenes[0]
    }

    public var resolvedActiveScene: SceneSpec {
        activeSelectedScene.applyingCascade(from: config.general)
    }

    public var activeGearDecision: GearDecision {
        SceneGearRouter.evaluate(resolvedActiveScene)
    }

    public var selectedRecording: RecordingRecord? {
        guard case .recording(let recID) = selectedItem else { return nil }
        return recordings.first(where: { $0.id == recID })
    }

    public func bootstrapEngine() async {
        do {
            let db = try RecordingStore()
            self.store = db
            let orchestrator = self.postOrchestrator
            let configBox = self.liveConfigBox
            let actor = CaptureSessionActor(
                store: db,
                configProvider: {
                    configBox.snapshot()
                },
                postCaptureCallback: { record, cfg in
                    await orchestrator.runAll(record: record, config: cfg)
                }
            )
            self.sessionActor = actor
            self.recordings = (try? await db.listRecent(limit: 50)) ?? []

            #if os(macOS)
            let server = UnixSocketControlServer { [weak self] req in
                let resp = await actor.handleControlRequest(req)
                await MainActor.run {
                    self?.syncFromControlResponse(resp)
                }
                return resp
            }
            try? server.start()
            self.controlServer = server
            #endif

            await refreshDevices()
        } catch {
            self.lastErrorMessage = error.localizedDescription
        }
    }

    public func refreshDevices() async {
        self.deviceSummary = await ShareableContentCatalog.probe(includeWindows: true)
        self.discoveredShaders = NodeRegistry.shared.discoverUserShaderNames()
        if let store {
            self.recordings = (try? await store.listRecent(limit: 50)) ?? self.recordings
        }
    }

    public func selectScene(_ sceneID: String) {
        selectedSceneID = sceneID
        selectedItem = .scene(sceneID)
    }

    public func mutateSelectedScene(_ transform: (inout SceneSpec) -> Void) {
        guard let idx = scenes.firstIndex(where: { $0.id == selectedSceneID }) else { return }
        var copy = scenes[idx]
        transform(&copy)
        scenes[idx] = copy
        config.scenes = scenes
        syncAndPersistConfigQuietly()
    }

    public func syncAndPersistConfigQuietly() {
        config.scenes = scenes
        liveConfigBox.update(config)
        try? config.save()
    }

    private func emitFeedback(_ message: String) {
        lastBannerMessage = message
        onTransientFeedback?(message)
    }

    // MARK: - Scene CRUD & Device / PiP Pickers

    public func createNewScene(name: String? = nil) {
        let baseName = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "Scene \(scenes.count + 1)"
        let uniqueID = makeUniqueSceneID(from: baseName)
        let newScene = SceneSpec(
            id: uniqueID,
            name: baseName,
            videoSources: [
                VideoSourceSpec(id: "\(uniqueID)-screen", label: "Primary Display", kind: .primaryDisplay)
            ],
            audioBuses: [
                AudioBusSpec(id: "\(uniqueID)-sys", label: "System Audio", kind: .systemAudio),
                AudioBusSpec(id: "\(uniqueID)-mic", label: "Default Microphone", kind: .microphone(deviceUniqueID: nil)),
            ]
        )
        scenes.append(newScene)
        selectedSceneID = newScene.id
        selectedItem = .scene(newScene.id)
        syncAndPersistConfigQuietly()
        emitFeedback("Created scene '\(newScene.name)'")
    }

    public func duplicateScene(id: String) {
        guard let source = scenes.first(where: { $0.id == id }) else { return }
        var copy = source
        copy.name = "\(source.name) Copy"
        copy.id = makeUniqueSceneID(from: copy.name)
        scenes.append(copy)
        selectedSceneID = copy.id
        selectedItem = .scene(copy.id)
        syncAndPersistConfigQuietly()
        emitFeedback("Duplicated scene '\(source.name)'")
    }

    public func renameSelectedScene(_ newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mutateSelectedScene { scene in
            scene.name = trimmed
        }
    }

    public func deleteScene(id: String) {
        guard scenes.count > 1 else {
            lastErrorMessage = "Cannot delete the last remaining scene."
            return
        }
        guard let idx = scenes.firstIndex(where: { $0.id == id }) else { return }
        let removed = scenes.remove(at: idx)
        if selectedSceneID == id, let fallback = scenes.first {
            selectedSceneID = fallback.id
            if case .scene = selectedItem {
                selectedItem = .scene(fallback.id)
            }
        }
        syncAndPersistConfigQuietly()
        emitFeedback("Deleted scene '\(removed.name)'")
    }

    public func setPrimaryScreenSource(displayID: UInt32?) {
        mutateSelectedScene { scene in
            let newKind: VideoSourceKind = displayID.map { .display(displayID: $0) } ?? .primaryDisplay
            let newLabel: String
            if let displayID,
               let desc = deviceSummary?.displays.first(where: { $0.id == displayID }) {
                newLabel = "Display \(displayID) (\(desc.width)×\(desc.height))"
            } else if let displayID {
                newLabel = "Display \(displayID)"
            } else {
                newLabel = "Primary Display"
            }

            if let idx = scene.videoSources.firstIndex(where: { $0.kind.isDirectScreenCaptureCompatible }) {
                scene.videoSources[idx].kind = newKind
                scene.videoSources[idx].label = newLabel
                scene.videoSources[idx].isEnabled = true
            } else {
                scene.videoSources.insert(
                    VideoSourceSpec(id: "\(scene.id)-screen", label: newLabel, kind: newKind, zIndex: 0),
                    at: 0
                )
            }
        }
    }

    public func setMicrophoneDevice(deviceID: String?, enabled: Bool) {
        mutateSelectedScene { scene in
            let micName: String
            if let deviceID,
               let desc = deviceSummary?.microphones.first(where: { $0.id == deviceID }) {
                micName = desc.name
            } else {
                micName = "Default Microphone"
            }

            if let idx = scene.audioBuses.firstIndex(where: {
                if case .microphone = $0.kind { return true }
                return false
            }) {
                if enabled {
                    scene.audioBuses[idx].kind = .microphone(deviceUniqueID: deviceID)
                    scene.audioBuses[idx].label = micName
                    scene.audioBuses[idx].isMuted = false
                } else {
                    scene.audioBuses[idx].isMuted = true
                }
            } else if enabled {
                scene.audioBuses.append(
                    AudioBusSpec(
                        id: "\(scene.id)-mic",
                        label: micName,
                        kind: .microphone(deviceUniqueID: deviceID)
                    )
                )
            }
        }
    }

    public func configureCameraPiP(deviceID: String?, corner: PiPCornerPreset, size: PiPSizePreset) {
        mutateSelectedScene { scene in
            let camName: String
            if let deviceID,
               let desc = deviceSummary?.cameras.first(where: { $0.id == deviceID }) {
                camName = desc.name
            } else {
                camName = "Camera PiP"
            }
            let rect = NormalizedRect.pipRect(corner: corner, size: size)
            if let idx = scene.videoSources.firstIndex(where: {
                if case .camera = $0.kind { return true }
                return false
            }) {
                scene.videoSources[idx].kind = .camera(deviceUniqueID: deviceID)
                scene.videoSources[idx].label = camName
                scene.videoSources[idx].layoutFrame = rect
                scene.videoSources[idx].isEnabled = true
            } else {
                scene.videoSources.append(
                    VideoSourceSpec(
                        id: "cam-pip-\(scene.id)",
                        label: camName,
                        kind: .camera(deviceUniqueID: deviceID),
                        layoutFrame: rect,
                        zIndex: 10,
                        cornerRadiusPoints: 24
                    )
                )
            }
        }
    }

    // MARK: - Recording CRUD & Starter Templates

    public func renameRecording(id: String, newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let store else { return }
        Task {
            do {
                guard var rec = try await store.get(id: id) else { return }
                rec.title = trimmed
                try await store.upsert(rec)
                self.recordings = (try? await store.listRecent(limit: 50)) ?? self.recordings
                self.emitFeedback("Renamed recording to '\(trimmed)'")
            } catch {
                self.lastErrorMessage = error.localizedDescription
            }
        }
    }

    public func deleteRecording(id: String, deleteFilesOnDisk: Bool) {
        guard let store else { return }
        Task {
            do {
                let existing = try await store.get(id: id)
                try await store.delete(id: id)
                if deleteFilesOnDisk, let rec = existing {
                    let fm = FileManager.default
                    let candidates = [
                        rec.mediaPath,
                        rec.eventsPath,
                        rec.captionsPath,
                        rec.mediaURL.deletingPathExtension().path + ".summary.md",
                    ].compactMap { $0 }
                    for path in candidates where fm.fileExists(atPath: path) {
                        try? fm.removeItem(atPath: path)
                    }
                }
                self.recordings = (try? await store.listRecent(limit: 50)) ?? self.recordings
                if case .recording(let selID) = self.selectedItem, selID == id {
                    self.selectedItem = .scene(self.selectedSceneID)
                }
                self.emitFeedback(deleteFilesOnDisk ? "Deleted recording and files" : "Removed recording from library")
            } catch {
                self.lastErrorMessage = error.localizedDescription
            }
        }
    }

    public func installStarterTemplatesAndReveal(openFinder: Bool = true) {
        do {
            let fm = FileManager.default
            let shadersDir = CambroPaths.shadersDirectory
            let hooksDir = CambroPaths.hooksDirectory
            try fm.createDirectory(at: shadersDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: hooksDir, withIntermediateDirectories: true)

            let crtURL = shadersDir.appendingPathComponent("crt_scanlines.metal")
            if !fm.fileExists(atPath: crtURL.path) {
                let crtShader = """
                #include <metal_stdlib>
                using namespace metal;

                struct CambroFilterParams {
                    float timeSeconds;
                    float intensity;
                    float paramA;
                    float paramB;
                };

                kernel void cambro_filter(
                    texture2d<half, access::read> inTex [[texture(0)]],
                    texture2d<half, access::write> outTex [[texture(1)]],
                    constant CambroFilterParams &params [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]
                ) {
                    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }
                    half4 color = inTex.read(gid);
                    float scan = 0.88 + 0.12 * sin(float(gid.y) * 1.5 + params.timeSeconds * 4.0);
                    float mixAmt = clamp(params.intensity, 0.0, 1.0);
                    half3 outRGB = mix(color.rgb, color.rgb * half(scan), half(mixAmt));
                    outTex.write(half4(outRGB, color.a), gid);
                }
                """
                try crtShader.write(to: crtURL, atomically: true, encoding: .utf8)
            }

            let noirURL = shadersDir.appendingPathComponent("noir_contrast.metal")
            if !fm.fileExists(atPath: noirURL.path) {
                let noirShader = """
                #include <metal_stdlib>
                using namespace metal;

                struct CambroFilterParams {
                    float timeSeconds;
                    float intensity;
                    float paramA;
                    float paramB;
                };

                kernel void cambro_filter(
                    texture2d<half, access::read> inTex [[texture(0)]],
                    texture2d<half, access::write> outTex [[texture(1)]],
                    constant CambroFilterParams &params [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]
                ) {
                    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }
                    half4 color = inTex.read(gid);
                    half luma = dot(color.rgb, half3(0.2126h, 0.7152h, 0.0722h));
                    half contrasted = clamp((luma - 0.5h) * 1.25h + 0.5h, 0.0h, 1.0h);
                    half3 outRGB = mix(color.rgb, half3(contrasted), half(clamp(params.intensity, 0.0, 1.0)));
                    outTex.write(half4(outRGB, color.a), gid);
                }
                """
                try noirShader.write(to: noirURL, atomically: true, encoding: .utf8)
            }

            let hookURL = hooksDir.appendingPathComponent("00-example-hook.sh.sample")
            if !fm.fileExists(atPath: hookURL.path) {
                let sampleHook = """
                #!/usr/bin/env bash
                # Rename to 00-example-hook.sh and `chmod +x` to run automatically after each recording.
                # Cambro passes a JSON payload on stdin and sets CAMBRO_MEDIA_PATH, CAMBRO_EVENTS_PATH, CAMBRO_CAPTIONS_PATH.
                set -euo pipefail
                echo "[cambro-hook] recorded: ${CAMBRO_MEDIA_PATH:-unknown}" >&2
                """
                try sampleHook.write(to: hookURL, atomically: true, encoding: .utf8)
            }

            self.discoveredShaders = NodeRegistry.shared.discoverUserShaderNames()
            #if os(macOS)
            if openFinder {
                NSWorkspace.shared.open(CambroPaths.configDirectory)
            }
            #endif
            emitFeedback("Installed starter shaders & hook templates in ~/.config/cambro")
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func makeUniqueSceneID(from name: String) -> String {
        let lower = name.lowercased()
        let allowed = CharacterSet.alphanumerics
        var slug = ""
        var prevDash = false
        for scalar in lower.unicodeScalars {
            if allowed.contains(scalar) {
                slug.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !slug.isEmpty {
                slug.append("-")
                prevDash = true
            }
        }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if slug.isEmpty { slug = "scene" }
        var candidate = slug
        var suffix = 2
        while scenes.contains(where: { $0.id == candidate }) {
            candidate = "\(slug)-\(suffix)"
            suffix += 1
        }
        return candidate
    }

    public func toggleCameraPiP(deviceID: String? = nil) {
        mutateSelectedScene { scene in
            if let existingIdx = scene.videoSources.firstIndex(where: {
                if case .camera = $0.kind { return true }
                return false
            }) {
                scene.videoSources.remove(at: existingIdx)
            } else {
                scene.videoSources.append(
                    VideoSourceSpec(
                        id: "cam-pip-\(scene.id)",
                        label: "Camera PiP",
                        kind: .camera(deviceUniqueID: deviceID),
                        layoutFrame: .bottomRightPiP,
                        zIndex: 10,
                        cornerRadiusPoints: 24
                    )
                )
            }
        }
    }

    public func addProcessTapBus(bundleID: String, isExclusive: Bool) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mutateSelectedScene { scene in
            let kind: AudioBusKind = isExclusive
                ? .processTapExclude(bundleIDs: [trimmed])
                : .processTapInclude(bundleIDs: [trimmed])
            let label = isExclusive ? "All Except \(trimmed)" : "App Tap: \(trimmed)"
            scene.audioBuses.append(
                AudioBusSpec(
                    id: "tap-\(UUID().uuidString.prefix(6))",
                    label: label,
                    kind: kind
                )
            )
        }
        processTapBundleDraft = ""
    }

    public func removeAudioBus(id: String) {
        mutateSelectedScene { scene in
            scene.audioBuses.removeAll { $0.id == id }
        }
    }

    public func setSceneFilterPreset(_ preset: String) {
        mutateSelectedScene { scene in
            scene.filters.removeAll()
            switch preset {
            case "none":
                break
            case "rounded_shadow":
                scene.filters.append(
                    VideoFilterSpec(
                        id: "filter-rounded",
                        label: "Rounded Shadow",
                        kind: .roundedShadow(cornerRadius: 18, padding: 24)
                    )
                )
            case "vignette":
                scene.filters.append(
                    VideoFilterSpec(
                        id: "filter-vignette",
                        label: "Vignette",
                        kind: .vignette(intensity: 0.45)
                    )
                )
            default:
                scene.filters.append(
                    VideoFilterSpec(
                        id: "filter-\(preset)",
                        label: preset,
                        kind: .customMetalShader(shaderName: preset, intensity: 1.0)
                    )
                )
            }
        }
    }

    public func saveConfigChanges() {
        config.scenes = scenes
        liveConfigBox.update(config)
        do {
            try config.save()
            emitFeedback("Saved configuration to cambro.toml")
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecordingSelectedScene()
        }
    }

    public func toggleStandbyReplay() {
        guard let sessionActor else { return }
        lastErrorMessage = nil
        Task {
            do {
                if isStandbyReplayActive {
                    self.status = try await sessionActor.stopStandbyReplay()
                    self.stopStatusTicker()
                    self.lastBannerMessage = "Stopped 15s standby replay buffer"
                } else {
                    self.status = try await sessionActor.startStandbyReplay(sceneID: selectedSceneID)
                    self.startStatusTickerIfNeeded()
                    self.lastBannerMessage = "15s standby replay buffer active (zero disk writes)"
                }
                self.onRecordingStateChanged?(self.status)
            } catch {
                self.lastErrorMessage = error.localizedDescription
            }
        }
    }

    public func startRecordingSelectedScene() {
        startRecording(params: StartRecordingParams(sceneID: selectedSceneID, adhocScene: resolvedActiveScene))
    }

    public func startRegionRecording(displayID: UInt32?, rect: DisplayPointRect) {
        var adhoc = resolvedActiveScene
        adhoc.id = "region-capture"
        adhoc.name = "Region (\(Int(rect.width))x\(Int(rect.height)))"
        adhoc.videoSources = [
            VideoSourceSpec(
                id: "region-src",
                label: adhoc.name,
                kind: .displayRegion(displayID: displayID, rectPoints: rect)
            )
        ]
        adhoc.filters = []
        startRecording(params: StartRecordingParams(sceneID: adhoc.id, adhocScene: adhoc))
    }

    public func startWindowRecording(_ window: WindowDescriptor) {
        var adhoc = resolvedActiveScene
        adhoc.id = "window-\(window.id)"
        adhoc.name = "\(window.appName): \(window.title)"
        adhoc.videoSources = [
            VideoSourceSpec(
                id: "win-src",
                label: adhoc.name,
                kind: .window(windowID: window.id, appBundleID: window.appBundleID)
            )
        ]
        adhoc.filters = []
        startRecording(params: StartRecordingParams(sceneID: adhoc.id, adhocScene: adhoc))
    }

    public func startRecording(params: StartRecordingParams) {
        guard let sessionActor else { return }
        lastErrorMessage = nil
        let countdown = config.general.countdownSeconds
        Task {
            do {
                if countdown > 0 && !isRecording {
                    for sec in stride(from: countdown, through: 1, by: -1) {
                        self.countdownRemaining = sec
                        self.onTransientFeedback?("Recording in \(sec)…")
                        try? await Task.sleep(for: .seconds(1))
                    }
                    self.countdownRemaining = nil
                }
                let snap = try await sessionActor.startRecording(params: params)
                self.status = snap
                self.onRecordingStateChanged?(snap)
                self.startStatusTickerIfNeeded()
            } catch {
                self.countdownRemaining = nil
                self.lastErrorMessage = error.localizedDescription
                self.status = await sessionActor.statusSnapshot()
                self.onRecordingStateChanged?(self.status)
            }
        }
    }

    public func stopRecording() {
        guard let sessionActor else { return }
        Task {
            do {
                let completed = try await sessionActor.stopRecording()
                self.status = await sessionActor.statusSnapshot()
                self.stopStatusTicker()
                self.onRecordingStateChanged?(self.status)
                if let store {
                    self.recordings = (try? await store.listRecent(limit: 50)) ?? self.recordings
                }
                self.selectedItem = .recording(completed.id)
                self.emitFeedback("Saved \(completed.mediaURL.lastPathComponent)")
            } catch {
                self.lastErrorMessage = error.localizedDescription
            }
        }
    }

    public func dropMarker(_ explicitNote: String? = nil) {
        guard let sessionActor, isRecording else { return }
        let label = (explicitNote ?? markerDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = label.isEmpty ? "Marker #\(status.markerCount + 1)" : label
        markerDraft = ""
        Task {
            do {
                self.status = try await sessionActor.addMarker(finalLabel)
                self.emitFeedback("Added marker: \(finalLabel)")
            } catch {
                self.lastErrorMessage = error.localizedDescription
            }
        }
    }

    public func saveInstantReplay(seconds: Double = 15.0) {
        guard let sessionActor, canSaveReplay else { return }
        Task {
            do {
                let replayRecord = try await sessionActor.saveReplayClip(durationSeconds: seconds)
                if let store {
                    self.recordings = (try? await store.listRecent(limit: 50)) ?? self.recordings
                }
                self.emitFeedback("Exported \(Int(seconds))s replay: \(replayRecord.mediaURL.lastPathComponent)")
            } catch {
                self.lastErrorMessage = error.localizedDescription
            }
        }
    }

    public func transcribeRecording(_ record: RecordingRecord) {
        Task {
            do {
                let (_, _, url) = try await SpeechAnalyzerTranscriber.transcribeMedia(
                    at: record.mediaURL,
                    format: config.post.captionFormat
                )
                if let store {
                    try? await store.updateCaptionsPath(id: record.id, captionsPath: url.path)
                    self.recordings = (try? await store.listRecent(limit: 50)) ?? self.recordings
                }
                self.emitFeedback("Generated captions: \(url.lastPathComponent)")
            } catch {
                self.lastErrorMessage = error.localizedDescription
            }
        }
    }

    public func copyVideoFileToClipboard(_ url: URL) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([url as NSURL])
        #elseif os(iOS)
        UIPasteboard.general.url = url
        #endif
        emitFeedback("Copied video file to clipboard")
    }

    public func copyPathToClipboard(_ path: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = path
        #endif
        emitFeedback("Copied path to clipboard")
    }

    #if os(macOS)
    public func revealInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    public func openSystemRecordingEditor(for record: RecordingRecord) {
        let window = NSApp.keyWindow ?? NSApp.windows.first
        guard let window else { return }
        let editor = SCRecordingEditor(url: record.mediaURL)
        editor.present(from: window) { [weak self] error in
            if let error {
                Task { @MainActor in
                    self?.lastErrorMessage = error.localizedDescription
                }
            }
        }
    }
    #endif

    private func syncFromControlResponse(_ response: ControlResponse) {
        if let snap = response.status {
            status = snap
            onRecordingStateChanged?(snap)
            if snap.state == .recording || snap.state == .standbyReplay {
                startStatusTickerIfNeeded()
            } else if snap.state == .idle {
                stopStatusTicker()
            }
        }
        if response.completedRecording != nil || response.savedReplayRecord != nil {
            Task {
                if let store {
                    self.recordings = (try? await store.listRecent(limit: 50)) ?? self.recordings
                }
            }
        }
    }

    private func startStatusTickerIfNeeded() {
        guard statusTickerTask == nil, let sessionActor else { return }
        // Updates live timer and audio VU meter ONLY while recording or standby replay is active.
        statusTickerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { break }
                let snap = await sessionActor.statusSnapshot()
                guard let self else { break }
                self.status = snap
                self.onRecordingStateChanged?(snap)
                if snap.state == .idle {
                    self.stopStatusTicker()
                    break
                }
            }
        }
    }

    private func stopStatusTicker() {
        statusTickerTask?.cancel()
        statusTickerTask = nil
    }
}
