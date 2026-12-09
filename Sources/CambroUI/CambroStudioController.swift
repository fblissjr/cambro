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
    public var lastBannerMessage: String?
    public var lastErrorMessage: String?

    /// Optional AppKit hooks installed by `CambroMacApp`.
    public var onRecordingStateChanged: ((DaemonStatusSnapshot) -> Void)?
    public var onRequestInteractiveRegionCapture: (() -> Void)?

    private var store: RecordingStore?
    private var sessionActor: CaptureSessionActor?
    private var controlServer: UnixSocketControlServer?
    private let postOrchestrator = PostCaptureOrchestrator()
    private var statusTickerTask: Task<Void, Never>?

    public init(bootDaemon: Bool = true) {
        let loaded = (try? CambroConfig.loadOrDefault()) ?? CambroConfig()
        self.config = loaded
        self.scenes = loaded.scenes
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
            let actor = CaptureSessionActor(
                store: db,
                configProvider: {
                    (try? CambroConfig.loadOrDefault()) ?? CambroConfig()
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
        do {
            try config.save()
            lastBannerMessage = "Saved configuration to cambro.toml"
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
        Task {
            do {
                let snap = try await sessionActor.startRecording(params: params)
                self.status = snap
                self.onRecordingStateChanged?(snap)
                self.startStatusTickerIfNeeded()
            } catch {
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
                self.lastBannerMessage = "Saved \(completed.mediaURL.lastPathComponent)"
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
                self.lastBannerMessage = "Added marker: \(finalLabel)"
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
                self.lastBannerMessage = "Exported \(Int(seconds))s replay: \(replayRecord.mediaURL.lastPathComponent)"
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
                self.lastBannerMessage = "Generated captions: \(url.lastPathComponent)"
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
        lastBannerMessage = "Copied video file to clipboard"
    }

    public func copyPathToClipboard(_ path: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
        #elseif os(iOS)
        UIPasteboard.general.string = path
        #endif
        lastBannerMessage = "Copied path to clipboard"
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
