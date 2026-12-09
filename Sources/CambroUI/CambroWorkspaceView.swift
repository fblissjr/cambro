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
                Section {
                    ForEach(controller.scenes) { scene in
                        SceneSidebarRow(
                            scene: scene,
                            general: controller.config.general,
                            isActiveRecording: controller.isRecording && controller.status.activeSceneID == scene.id
                        )
                        .tag(StudioSidebarItem.scene(scene.id))
                        .contextMenu {
                            Button("Duplicate Scene", systemImage: "plus.square.on.square") {
                                controller.duplicateScene(id: scene.id)
                            }
                            .disabled(controller.isRecording)
                            Divider()
                            Button("Delete Scene", systemImage: "trash", role: .destructive) {
                                controller.deleteScene(id: scene.id)
                            }
                            .disabled(controller.isRecording || controller.scenes.count <= 1)
                        }
                    }
                } header: {
                    HStack {
                        Text("Scenes")
                        Spacer()
                        Button {
                            controller.createNewScene()
                        } label: {
                            Image(systemName: "plus")
                        }
                        .buttonStyle(.plain)
                        .help("New Scene")
                        .disabled(controller.isRecording)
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
                                .contextMenu {
                                    Button("Copy Video", systemImage: "film") {
                                        controller.copyVideoFileToClipboard(rec.mediaURL)
                                    }
                                    #if os(macOS)
                                    Button("Reveal in Finder", systemImage: "folder") {
                                        controller.revealInFinder(rec.mediaPath)
                                    }
                                    #endif
                                    Divider()
                                    Button("Remove from Library", systemImage: "minus.circle") {
                                        controller.deleteRecording(id: rec.id, deleteFilesOnDisk: false)
                                    }
                                    Button("Delete Video & Files", systemImage: "trash", role: .destructive) {
                                        controller.deleteRecording(id: rec.id, deleteFilesOnDisk: true)
                                    }
                                }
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
                            controller.countdownRemaining.map { "Starting in \($0)…" }
                                ?? (controller.isRecording ? "Stop" : "Record"),
                            systemImage: controller.isRecording ? "stop.fill" : "record.circle.fill"
                        ) {
                            controller.toggleRecording()
                        }
                        .disabled(controller.countdownRemaining != nil)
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

    private var cameraSource: VideoSourceSpec? {
        controller.activeSelectedScene.videoSources.first {
            if case .camera = $0.kind { return true }
            return false
        }
    }

    private var hasCameraPiP: Bool {
        cameraSource != nil
    }

    private var selectedDisplayTag: UInt32 {
        for src in controller.activeSelectedScene.videoSources where src.isEnabled {
            if case .display(let id) = src.kind {
                return id
            }
        }
        return 0
    }

    private var selectedMicTag: String {
        guard let micBus = controller.activeSelectedScene.audioBuses.first(where: {
            if case .microphone = $0.kind { return true }
            return false
        }) else {
            return "__muted__"
        }
        if micBus.isMuted {
            return "__muted__"
        }
        if case .microphone(let devID) = micBus.kind, let devID, !devID.isEmpty {
            return devID
        }
        return "__default__"
    }

    private var selectedCameraDeviceTag: String {
        guard let cam = cameraSource,
              case .camera(let devID) = cam.kind,
              let devID, !devID.isEmpty else {
            return "__default__"
        }
        return devID
    }

    private var selectedPiPPreset: (corner: PiPCornerPreset, size: PiPSizePreset) {
        guard let cam = cameraSource else { return (.bottomRight, .medium) }
        return NormalizedRect.inferPiPPreset(from: cam.layoutFrame)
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
        let sceneNameBinding = Binding<String>(
            get: { controller.activeSelectedScene.name },
            set: { controller.renameSelectedScene($0) }
        )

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
                        TextField("Scene Name", text: sceneNameBinding)
                            .textFieldStyle(.plain)
                            .font(.title2.weight(.semibold))
                            .disabled(controller.isRecording)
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
                Toggle("Live Composited Preview", isOn: $controller.isLivePreviewEnabled)
                CambroLivePreviewView(
                    isEnabled: controller.isLivePreviewEnabled,
                    scene: scene,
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

                    #if os(macOS)
                    if let displays = controller.deviceSummary?.displays, !displays.isEmpty {
                        Picker(
                            "Target Display",
                            selection: Binding<UInt32>(
                                get: { selectedDisplayTag },
                                set: { controller.setPrimaryScreenSource(displayID: $0 == 0 ? nil : $0) }
                            )
                        ) {
                            Text("Primary Display (Auto)").tag(UInt32(0))
                            ForEach(displays) { disp in
                                Text("Display \(disp.id) (\(disp.width)×\(disp.height))").tag(disp.id)
                            }
                        }
                        .disabled(controller.isRecording)
                    }

                    if hasCameraPiP {
                        let preset = selectedPiPPreset
                        HStack(spacing: 12) {
                            Picker(
                                "Camera",
                                selection: Binding<String>(
                                    get: { selectedCameraDeviceTag },
                                    set: { newID in
                                        controller.configureCameraPiP(
                                            deviceID: newID == "__default__" ? nil : newID,
                                            corner: preset.corner,
                                            size: preset.size
                                        )
                                    }
                                )
                            ) {
                                Text("Default Camera").tag("__default__")
                                ForEach(controller.deviceSummary?.cameras ?? []) { cam in
                                    Text(cam.isContinuityCamera ? "\(cam.name) (Continuity)" : cam.name)
                                        .tag(cam.id)
                                }
                            }

                            Picker(
                                "Corner",
                                selection: Binding<PiPCornerPreset>(
                                    get: { preset.corner },
                                    set: { newCorner in
                                        controller.configureCameraPiP(
                                            deviceID: selectedCameraDeviceTag == "__default__" ? nil : selectedCameraDeviceTag,
                                            corner: newCorner,
                                            size: preset.size
                                        )
                                    }
                                )
                            ) {
                                ForEach(PiPCornerPreset.allCases, id: \.self) { corner in
                                    Text(corner.displayName).tag(corner)
                                }
                            }

                            Picker(
                                "Size",
                                selection: Binding<PiPSizePreset>(
                                    get: { preset.size },
                                    set: { newSize in
                                        controller.configureCameraPiP(
                                            deviceID: selectedCameraDeviceTag == "__default__" ? nil : selectedCameraDeviceTag,
                                            corner: preset.corner,
                                            size: newSize
                                        )
                                    }
                                )
                            ) {
                                ForEach(PiPSizePreset.allCases, id: \.self) { size in
                                    Text(size.displayName).tag(size)
                                }
                            }
                        }
                        .disabled(controller.isRecording)
                    }
                    #endif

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
                    Button("Install Starter Shaders & Open ~/.config/cambro", systemImage: "sparkles") {
                        controller.installStarterTemplatesAndReveal()
                    }
                    .font(.callout)
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Audio Stems (\(scene.audioBuses.count))")
                        .font(.headline)

                    Picker(
                        "Microphone",
                        selection: Binding<String>(
                            get: { selectedMicTag },
                            set: { tag in
                                if tag == "__muted__" {
                                    controller.setMicrophoneDevice(deviceID: nil, enabled: false)
                                } else if tag == "__default__" {
                                    controller.setMicrophoneDevice(deviceID: nil, enabled: true)
                                } else {
                                    controller.setMicrophoneDevice(deviceID: tag, enabled: true)
                                }
                            }
                        )
                    ) {
                        Text("Muted / Off").tag("__muted__")
                        Text("Default Microphone").tag("__default__")
                        ForEach(controller.deviceSummary?.microphones ?? []) { mic in
                            Text(mic.name).tag(mic.id)
                        }
                    }
                    .disabled(controller.isRecording)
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
    @State private var chapterEvents: [CaptureEvent] = []
    @State private var transcriptText: String?
    @State private var summaryText: String?
    @State private var isRenaming: Bool = false
    @State private var titleDraft: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        if isRenaming {
                            HStack(spacing: 8) {
                                TextField("Recording Title", text: $titleDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit {
                                        controller.renameRecording(id: record.id, newTitle: titleDraft)
                                        isRenaming = false
                                    }
                                Button("Save") {
                                    controller.renameRecording(id: record.id, newTitle: titleDraft)
                                    isRenaming = false
                                }
                                Button("Cancel") {
                                    isRenaming = false
                                }
                            }
                        } else {
                            HStack(spacing: 6) {
                                Text(record.title)
                                    .font(.title3.weight(.semibold))
                                Button {
                                    titleDraft = record.title
                                    isRenaming = true
                                } label: {
                                    Image(systemName: "pencil")
                                        .font(.caption)
                                }
                                .buttonStyle(.plain)
                                .help("Rename Recording")
                            }
                        }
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
                        Menu {
                            Button("Remove from Library", systemImage: "minus.circle") {
                                controller.deleteRecording(id: record.id, deleteFilesOnDisk: false)
                            }
                            Button("Delete Video & Files", systemImage: "trash", role: .destructive) {
                                controller.deleteRecording(id: record.id, deleteFilesOnDisk: true)
                            }
                        } label: {
                            Image(systemName: "trash")
                        }
                        .help("Delete Recording")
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

                if !chapterEvents.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Chapter Markers (Click to Seek)")
                            .font(.headline)
                        ForEach(chapterEvents, id: \.timestampUnixMs) { ev in
                            Button {
                                let target = CMTime(seconds: ev.offsetSeconds, preferredTimescale: 600)
                                player?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                                player?.play()
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "bookmark.fill")
                                        .foregroundStyle(.tint)
                                    Text(CambroWorkspaceView.formatDuration(ev.offsetSeconds))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    Text(ev.label ?? "Marker")
                                        .font(.callout)
                                    Spacer()
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else if !record.markers.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Chapter Markers")
                            .font(.headline)
                        ForEach(record.markers, id: \.self) { marker in
                            Label(marker, systemImage: "bookmark.fill")
                                .font(.callout)
                        }
                    }
                }

                if let summaryText, !summaryText.isEmpty {
                    DisclosureGroup("AI Summary (.summary.md)") {
                        Text(summaryText)
                            .font(.callout)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 6)
                    }
                }

                if let transcriptText, !transcriptText.isEmpty {
                    DisclosureGroup("Transcript (\(URL(fileURLWithPath: record.captionsPath ?? "").lastPathComponent))") {
                        Text(transcriptText)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 6)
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
            isRenaming = false
            player?.pause()
            if FileManager.default.fileExists(atPath: record.mediaPath) {
                player = AVPlayer(url: record.mediaURL)
            } else {
                player = nil
            }

            if let eventsPath = record.eventsPath,
               let content = try? String(contentsOfFile: eventsPath, encoding: .utf8),
               let decoded = try? EventTrackCodec.decodeLines(content) {
                chapterEvents = decoded.filter { $0.kind == .chapterMarker }
            } else {
                chapterEvents = []
            }

            if let captionsPath = record.captionsPath,
               let text = try? String(contentsOfFile: captionsPath, encoding: .utf8) {
                transcriptText = text
            } else {
                transcriptText = nil
            }

            let summaryPath = record.mediaURL.deletingPathExtension().path + ".summary.md"
            if let text = try? String(contentsOfFile: summaryPath, encoding: .utf8) {
                summaryText = text
            } else {
                summaryText = nil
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
                Picker("Pre-Roll Countdown", selection: $controller.config.general.countdownSeconds) {
                    Text("None").tag(0)
                    Text("3 Seconds").tag(3)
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
        .onChange(of: controller.config.general) { _, _ in
            controller.syncAndPersistConfigQuietly()
        }
        .onChange(of: controller.config.post) { _, _ in
            controller.syncAndPersistConfigQuietly()
        }
    }
}
