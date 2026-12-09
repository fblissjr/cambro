#if os(macOS)
import AppKit
import CambroCore
import CambroUI
import SwiftUI

@Observable
final class MacAppCoordinator {
    let studioController = CambroStudioController(bootDaemon: true)
    private var hudController: RecordingHUDPanelController?
    private let regionOverlay = RegionSelectionOverlayController()
    private var hotKeyManager: GlobalHotKeyManager?

    init() {
        let hud = RecordingHUDPanelController(studioController: studioController)
        self.hudController = hud
        studioController.onRecordingStateChanged = { [weak hud] snapshot in
            hud?.updateVisibility(for: snapshot)
        }
        studioController.onTransientFeedback = { [weak hud] message in
            hud?.showToast(message)
        }
        studioController.onRequestInteractiveRegionCapture = { [weak self] in
            self?.beginInteractiveRegionCapture()
        }
        self.hotKeyManager = GlobalHotKeyManager { [weak self] action in
            guard let self else { return }
            switch action {
            case .toggleRecording:
                self.studioController.toggleRecording()
            case .regionCapture:
                if !self.studioController.isRecording {
                    self.beginInteractiveRegionCapture()
                }
            case .dropMarker:
                self.studioController.dropMarker()
            case .saveReplay:
                self.studioController.saveInstantReplay(seconds: 15.0)
            }
        }
    }

    func beginInteractiveRegionCapture() {
        regionOverlay.present { [weak self] displayID, rect in
            guard let self, let rect else { return }
            self.studioController.startRegionRecording(displayID: displayID, rect: rect)
        }
    }
}

@main
struct CambroMacApp: App {
    @State private var coordinator = MacAppCoordinator()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup("Cambro Studio", id: "studio") {
            CambroWorkspaceView(controller: coordinator.studioController)
                .frame(minWidth: 900, minHeight: 580)
        }

        MenuBarExtra(
            "Cambro",
            systemImage: coordinator.studioController.isRecording
                ? "record.circle.fill"
                : (coordinator.studioController.isStandbyReplayActive ? "clock.arrow.trianglehead.counterclockwise.rotate.90" : "menubar.dock.rectangle")
        ) {
            CambroMenuBarContent(
                coordinator: coordinator,
                openStudio: {
                    NSApp.activate()
                    openWindow(id: "studio")
                }
            )
        }

        Settings {
            CambroSettingsView(controller: coordinator.studioController)
                .frame(width: 480, height: 360)
        }
    }
}

private struct CambroMenuBarContent: View {
    @Bindable var coordinator: MacAppCoordinator
    let openStudio: () -> Void

    var body: some View {
        let studio = coordinator.studioController
        if studio.isRecording {
            Button(
                "Stop Recording (\(Self.formatSeconds(studio.status.elapsedSeconds)))  \(CambroGlobalHotKey.toggleRecording.displayShortcut)",
                systemImage: "stop.fill"
            ) {
                studio.stopRecording()
            }
            .labelStyle(.titleAndIcon)

            Button("Drop Chapter Marker  \(CambroGlobalHotKey.dropMarker.displayShortcut)", systemImage: "bookmark.fill") {
                studio.dropMarker()
            }
            .labelStyle(.titleAndIcon)

            if studio.canSaveReplay {
                Button("Save Last 15s Replay  \(CambroGlobalHotKey.saveReplay.displayShortcut)", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90") {
                    studio.saveInstantReplay(seconds: 15.0)
                }
                .labelStyle(.titleAndIcon)
            }
        } else {
            Button(
                "Record \(studio.activeSelectedScene.name)  \(CambroGlobalHotKey.toggleRecording.displayShortcut)",
                systemImage: "record.circle"
            ) {
                studio.startRecordingSelectedScene()
            }
            .labelStyle(.titleAndIcon)

            Button("Record Screen Region…  \(CambroGlobalHotKey.regionCapture.displayShortcut)", systemImage: "viewfinder.rectangular") {
                coordinator.beginInteractiveRegionCapture()
            }
            .labelStyle(.titleAndIcon)

            Button(
                studio.isStandbyReplayActive ? "Stop Standby 15s Buffer" : "Start Standby 15s Buffer",
                systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90"
            ) {
                studio.toggleStandbyReplay()
            }
            .labelStyle(.titleAndIcon)

            if studio.canSaveReplay {
                Button("Save Last 15s Replay  \(CambroGlobalHotKey.saveReplay.displayShortcut)", systemImage: "square.and.arrow.down") {
                    studio.saveInstantReplay(seconds: 15.0)
                }
                .labelStyle(.titleAndIcon)
            }

            Divider()

            Menu("Active Scene") {
                ForEach(studio.scenes) { scene in
                    Button {
                        studio.selectScene(scene.id)
                    } label: {
                        if scene.id == studio.selectedSceneID {
                            Label(scene.name, systemImage: "checkmark")
                        } else {
                            Text(scene.name)
                        }
                    }
                }
            }
        }

        Divider()

        Button("Open Cambro Studio", systemImage: "macwindow") {
            openStudio()
        }
        .labelStyle(.titleAndIcon)

        Divider()

        Button("Quit Cambro") {
            NSApp.terminate(nil)
        }
    }

    private static func formatSeconds(_ secs: Double) -> String {
        let s = max(0, Int(secs.rounded(.down)))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

private struct CambroSettingsView: View {
    @Bindable var controller: CambroStudioController

    var body: some View {
        Form {
            Section("General Capture") {
                TextField("Output Directory (blank = Movies/Cambro)", text: $controller.config.general.outputDir)
                Toggle("Separate System & Mic Audio Tracks", isOn: $controller.config.general.separateAudioTracks)
                Toggle("Rolling 15s Instant Replay Buffer", isOn: $controller.config.general.replayBufferEnabled)
                Toggle("Write .events.jsonl Telemetry Sidecar", isOn: $controller.config.general.writeEventsSidecar)
            }
            Section("Post-Capture Automation") {
                Toggle("Auto-Transcribe via ANE SpeechAnalyzer", isOn: $controller.config.post.autoTranscribe)
                Toggle("Run ~/.config/cambro/hooks/*", isOn: $controller.config.post.runUserHooks)
                TextField("Optional heylook URL", text: $controller.config.post.heylookEndpoint)
                Button("Save Preferences") {
                    controller.saveConfigChanges()
                }
            }
        }
        .formStyle(.grouped)
    }
}
#else
@main
struct CambroMacAppStub {
    static func main() {}
}
#endif
