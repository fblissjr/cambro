import AVKit
import CambroCore
import CambroEngine
import SwiftUI

public struct CambroWorkspaceView: View {
    @Bindable var controller: CambroStudioController
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @Namespace private var transportGlassNamespace

    public init(controller: CambroStudioController) {
        self.controller = controller
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: $controller.selectedItem) {
                Section("Scenes") {
                    ForEach(controller.scenes) { scene in
                        SceneSidebarRow(
                            scene: scene,
                            general: controller.config.general,
                            isActiveRecording: controller.isRecording && controller.status.activeSceneID == scene.id
                        )
                        .tag(StudioSidebarItem.scene(scene.id))
                    }
                }

                Section("Recent Recordings") {
                    if controller.recordings.isEmpty {
                        Text("No recordings yet")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(controller.recordings) { rec in
                            RecordingSidebarRow(record: rec)
                                .tag(StudioSidebarItem.recording(rec.id))
                        }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
            .backgroundExtensionEffect()
            .onChange(of: controller.selectedItem) { _, newValue in
                if case .scene(let sceneID) = newValue {
                    controller.selectedSceneID = sceneID
                }
            }
        } detail: {
            ZStack(alignment: .bottom) {
                Group {
                    if let recording = controller.selectedRecording {
                        CambroRecordingDetailView(controller: controller, record: recording)
                    } else {
                        CambroSceneCanvasView(controller: controller)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Golden Gate Layer 4: Transient Liquid Glass transport bar
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        Button(
                            controller.isRecording ? "Stop" : "Record",
                            systemImage: controller.isRecording ? "stop.fill" : "record.circle.fill"
                        ) {
                            controller.toggleRecording()
                        }
                        .buttonStyle(.glassProminent)
                        .tint(controller.isRecording ? .red : .accentColor)
                        .glassEffectID("primaryRecordButton", in: transportGlassNamespace)

                        #if os(macOS)
                        if !controller.isRecording {
                            Button("Region", systemImage: "viewfinder.rectangular") {
                                controller.onRequestInteractiveRegionCapture?()
                            }
                            .buttonStyle(.glass)
                            .glassEffectID("regionButton", in: transportGlassNamespace)

                            Button(
                                controller.isStandbyReplayActive ? "Stop Standby" : "Standby 15s",
                                systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90"
                            ) {
                                controller.toggleStandbyReplay()
                            }
                            .buttonStyle(.glass)
                            .tint(controller.isStandbyReplayActive ? .orange : .primary)
                            .glassEffectID("standbyButton", in: transportGlassNamespace)
                        }
                        #endif

                        if controller.isRecording {
                            Text(Self.formatDuration(controller.status.elapsedSeconds))
                                .font(.system(.body, design: .monospaced).weight(.semibold))
                                .padding(.horizontal, 6)

                            Button("Marker", systemImage: "bookmark.fill") {
                                controller.dropMarker()
                            }
                            .buttonStyle(.glass)
                            .glassEffectID("markerButton", in: transportGlassNamespace)
                        }

                        if controller.canSaveReplay {
                            Button("Save 15s", systemImage: "square.and.arrow.down") {
                                controller.saveInstantReplay(seconds: 15.0)
                            }
                            .buttonStyle(.glass)
                            .glassEffectID("replayButton", in: transportGlassNamespace)
                        }

                        Button("Inspector", systemImage: "sidebar.right") {
                            controller.isInspectorPresented.toggle()
                        }
                        .buttonStyle(.glass)
                        .glassEffectID("inspectorToggle", in: transportGlassNamespace)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                .padding(.bottom, 20)
            }
            .inspector(isPresented: $controller.isInspectorPresented) {
                CambroInspectorView(controller: controller)
                    .inspectorColumnWidth(min: 260, ideal: 300, max: 380)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh Devices", systemImage: "arrow.clockwise") {
                    Task { await controller.refreshDevices() }
                }
            }
            ToolbarSpacer(.flexible)
        }
    }

    static func formatDuration(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds.rounded(.down)))
        let mins = whole / 60
        let secs = whole % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

private struct SceneSidebarRow: View {
    let scene: SceneSpec
    let general: GeneralSettings
    let isActiveRecording: Bool

    var body: some View {
        let decision = SceneGearRouter.evaluate(scene.applyingCascade(from: general))
        HStack(spacing: 8) {
            Image(systemName: isActiveRecording ? "record.circle.fill" : (decision.gear == .directRecordingOutput ? "bolt.fill" : "square.3.layers.3d"))
                .foregroundStyle(isActiveRecording ? .red : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(scene.name)
                    .font(.body.weight(.medium))
                Text(decision.gear == .directRecordingOutput ? "Gear 1 · Direct SCStream" : "Gear 2 · Metal Graph")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct RecordingSidebarRow: View {
    let record: RecordingRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(record.title)
                .font(.body)
                .lineLimit(1)
            HStack(spacing: 6) {
                Text(CambroWorkspaceView.formatDuration(record.durationSeconds))
                Text("·")
                Text("\(record.audioTrackCount) trk")
                if !record.markers.isEmpty {
                    Text("· \(record.markers.count)m")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

private struct CambroSceneCanvasView: View {
    @Bindable var controller: CambroStudioController

    private var hasCameraPiP: Bool {
        controller.activeSelectedScene.videoSources.contains {
            if case .camera = $0.kind { return true }
            return false
        }
    }

    private var activeFilterTag: String {
        guard let first = controller.activeSelectedScene.filters.first(where: \.isEnabled) else {
            return "none"
        }
        switch first.kind {
        case .roundedShadow: return "rounded_shadow"
        case .vignette: return "vignette"
        case .customMetalShader(let name, _): return name
        case .colorControls: return "none"
        }
    }

    var body: some View {
        let scene = controller.resolvedActiveScene
        let decision = controller.activeGearDecision

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let err = controller.lastErrorMessage {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background {
                            RoundedRectangle(cornerRadius: 10)
                                .fill(.regularMaterial)
                        }
                } else if let banner = controller.lastBannerMessage {
                    Label(banner, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.callout)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(scene.name)
                            .font(.title2.weight(.semibold))
                        Spacer(minLength: 12)
                        Text(decision.gear == .directRecordingOutput ? "GEAR 1 · DIRECT HARDWARE" : "GEAR 2 · ZERO-COPY METAL")
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background {
                                Capsule().fill(.regularMaterial)
                            }
                    }
                    ForEach(decision.reasons, id: \.self) { reason in
                        Text(reason)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                #if os(macOS)
                Toggle("Live Framing Preview", isOn: $controller.isLivePreviewEnabled)
                CambroLivePreviewView(
                    isEnabled: controller.isLivePreviewEnabled,
                    audioPeakDB: controller.status.audioPeakDB
                )
                #else
                if let db = controller.status.audioPeakDB {
                    AudioPeakMeterBar(dbFS: db)
                }
                #endif

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Visual Sources (\(scene.videoSources.count))")
                            .font(.headline)
                        Spacer(minLength: 8)
                        Button(hasCameraPiP ? "Remove Camera PiP" : "Add Camera PiP") {
                            controller.toggleCameraPiP()
                        }
                        .disabled(controller.isRecording)
                    }
                    ForEach(scene.videoSources) { src in
                        HStack {
                            Image(systemName: "display")
                                .foregroundStyle(.secondary)
                            Text(src.label)
                            Spacer(minLength: 8)
                            Text("z=\(src.zIndex)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("GPU Filter Shader")
                            .font(.headline)
                        Spacer(minLength: 8)
                        Menu(activeFilterTag) {
                            Button("None") { controller.setSceneFilterPreset("none") }
                            Button("Rounded Shadow") { controller.setSceneFilterPreset("rounded_shadow") }
                            Button("Vignette") { controller.setSceneFilterPreset("vignette") }
                            if !controller.discoveredShaders.isEmpty {
                                Divider()
                                ForEach(controller.discoveredShaders, id: \.self) { shader in
                                    Button("\(shader).metal") {
                                        controller.setSceneFilterPreset(shader)
                                    }
                                }
                            }
                        }
                        .disabled(controller.isRecording)
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Audio Stems (\(scene.audioBuses.count))")
                        .font(.headline)
                    ForEach(scene.audioBuses) { bus in
                        HStack {
                            Image(systemName: bus.kind == .systemAudio ? "speaker.wave.2.fill" : "mic.fill")
                                .foregroundStyle(.secondary)
                            Text(bus.label)
                            Spacer(minLength: 8)
                            Text(bus.kind.requiresCustomAudioGraph ? "CoreAudio CATap" : (scene.separateAudioTracks ? "Isolated Track" : "Master Mix"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if bus.kind.requiresCustomAudioGraph {
                                Button(role: .destructive) {
                                    controller.removeAudioBus(id: bus.id)
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.plain)
                                .disabled(controller.isRecording)
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        TextField("App bundle ID (e.g. com.apple.Safari)", text: $controller.processTapBundleDraft)
                            .textFieldStyle(.roundedBorder)
                        Button("Tap App") {
                            controller.addProcessTapBus(bundleID: controller.processTapBundleDraft, isExclusive: false)
                        }
                        .disabled(controller.isRecording || controller.processTapBundleDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                        Button("Exclude App") {
                            controller.addProcessTapBus(bundleID: controller.processTapBundleDraft, isExclusive: true)
                        }
                        .disabled(controller.isRecording || controller.processTapBundleDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }

                if let summary = controller.deviceSummary, !summary.windows.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Quick Single-Window Capture")
                            .font(.headline)
                        ForEach(summary.windows.prefix(8)) { win in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(win.title)
                                        .lineLimit(1)
                                    Text("\(win.appName) · \(win.width)×\(win.height)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Button("Record Window") {
                                    controller.startWindowRecording(win)
                                }
                                .disabled(controller.isRecording)
                            }
                        }
                    }
                }

                Spacer(minLength: 80)
            }
            .padding(24)
        }
    }
}

private struct CambroRecordingDetailView: View {
    @Bindable var controller: CambroStudioController
    let record: RecordingRecord
    @State private var player: AVPlayer?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.title)
                            .font(.title3.weight(.semibold))
                        Text("\(record.width)×\(record.height) · \(record.audioTrackCount) audio track(s) · \(ByteCountFormatter.string(fromByteCount: record.byteSize, countStyle: .file))")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    HStack(spacing: 8) {
                        Button("Copy Video", systemImage: "film") {
                            controller.copyVideoFileToClipboard(record.mediaURL)
                        }
                        Button("Copy Path", systemImage: "doc.on.doc") {
                            controller.copyPathToClipboard(record.mediaPath)
                        }
                        #if os(macOS)
                        Button("Reveal", systemImage: "folder") {
                            controller.revealInFinder(record.mediaPath)
                        }
                        Button("Trim & Share", systemImage: "timeline.selection") {
                            controller.openSystemRecordingEditor(for: record)
                        }
                        #endif
                        Button("Transcribe (ANE)", systemImage: "captions.bubble") {
                            controller.transcribeRecording(record)
                        }
                    }
                }

                if FileManager.default.fileExists(atPath: record.mediaPath) {
                    VideoPlayer(player: player)
                        .frame(minHeight: 340, idealHeight: 420)
                        .clipShape(.rect(cornerRadius: 12))
                } else {
                    ContentUnavailableView(
                        "File Missing on Disk",
                        systemImage: "film.stack",
                        description: Text(record.mediaPath)
                    )
                }

                if !record.markers.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Chapter Markers")
                            .font(.headline)
                        ForEach(record.markers, id: \.self) { marker in
                            Label(marker, systemImage: "bookmark.fill")
                                .font(.callout)
                        }
                    }
                }

                if let captionsPath = record.captionsPath {
                    LabeledContent("Captions", value: captionsPath)
                        .font(.caption)
                }
                if let eventsPath = record.eventsPath {
                    LabeledContent("Telemetry Sidecar", value: eventsPath)
                        .font(.caption)
                }

                Spacer(minLength: 80)
            }
            .padding(24)
        }
        .task(id: record.id) {
            player?.pause()
            if FileManager.default.fileExists(atPath: record.mediaPath) {
                player = AVPlayer(url: record.mediaURL)
            } else {
                player = nil
            }
        }
        .onDisappear {
            player?.pause()
        }
    }
}

private struct CambroInspectorView: View {
    @Bindable var controller: CambroStudioController

    var body: some View {
        Form {
            Section("Output & Encoding") {
                TextField("Output Folder (blank = Movies/Cambro)", text: $controller.config.general.outputDir)
                Picker("Container", selection: $controller.config.general.container) {
                    ForEach(VideoContainerFormat.allCases, id: \.self) { fmt in
                        Text(fmt.rawValue.uppercased()).tag(fmt)
                    }
                }
                Picker("Codec", selection: $controller.config.general.codec) {
                    ForEach(VideoCodecKind.allCases, id: \.self) { codec in
                        Text(codec.rawValue.uppercased()).tag(codec)
                    }
                }
                Toggle("Separate Mic & System Tracks", isOn: $controller.config.general.separateAudioTracks)
                Toggle("15s Instant Replay Buffer", isOn: $controller.config.general.replayBufferEnabled)
                Toggle("Write .events.jsonl Sidecar", isOn: $controller.config.general.writeEventsSidecar)
                Toggle("Highlight Mouse Clicks", isOn: $controller.config.general.showMouseClicks)
            }

            Section("Post-Capture & ANE Intelligence") {
                Toggle("Auto-Transcribe on ANE (.srt)", isOn: $controller.config.post.autoTranscribe)
                Toggle("Smart Slug from Markers", isOn: $controller.config.post.smartSlugFilename)
                Toggle("Run ~/.config/cambro/hooks/*", isOn: $controller.config.post.runUserHooks)
                TextField("Optional heylook URL", text: $controller.config.post.heylookEndpoint)
                Button("Save to cambro.toml") {
                    controller.saveConfigChanges()
                }
            }

            if controller.isRecording {
                Section("Live Chapter Marker") {
                    TextField("Marker note...", text: $controller.markerDraft)
                    Button("Add Timestamped Marker") {
                        controller.dropMarker()
                    }
                }
            }

            Section("Environment & Extension Seams") {
                if let dev = controller.deviceSummary {
                    LabeledContent("Screen Capture TCC", value: dev.screenRecordingGranted ? "Granted" : "Needs Grant")
                    LabeledContent("Microphone TCC", value: dev.microphoneStatus)
                    LabeledContent("Metal GPU", value: dev.metalDeviceName ?? "Unavailable")
                    LabeledContent("Displays / Cameras", value: "\(dev.displays.count) / \(dev.cameras.count)")
                }
                LabeledContent("Custom .metal Shaders", value: "\(controller.discoveredShaders.count)")
                LabeledContent("Socket IPC", value: CambroPaths.controlSocketPath)
            }
        }
        .formStyle(.grouped)
    }
}
