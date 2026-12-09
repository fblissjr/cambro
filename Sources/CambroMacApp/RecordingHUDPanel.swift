#if os(macOS)
import AppKit
import CambroCore
import CambroUI
import SwiftUI

/// Non-activating, self-excluded (`sharingType = .none`) floating Liquid Glass recording HUD.
public final class RecordingHUDPanelController {
    private var panel: NSPanel?
    private unowned let studioController: CambroStudioController

    public init(studioController: CambroStudioController) {
        self.studioController = studioController
    }

    public func updateVisibility(for snapshot: DaemonStatusSnapshot) {
        if snapshot.state == .recording || snapshot.state == .starting {
            showIfNeeded()
        } else {
            hide()
        }
    }

    public func showIfNeeded() {
        if let panel {
            panel.orderFrontRegardless()
            return
        }

        let hudPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 390, height: 56),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hudPanel.isFloatingPanel = true
        hudPanel.level = .statusBar
        hudPanel.backgroundColor = .clear
        hudPanel.isOpaque = false
        hudPanel.hasShadow = false
        hudPanel.hidesOnDeactivate = false
        hudPanel.isMovableByWindowBackground = true
        hudPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        // Critical: Exclude Cambro's own HUD from ScreenCaptureKit display streams.
        hudPanel.sharingType = .none

        let hosting = NSHostingView(rootView: FloatingHUDStripView(controller: studioController))
        hudPanel.contentView = hosting

        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let originX = visible.midX - 195
            let originY = visible.maxY - 68
            hudPanel.setFrameOrigin(NSPoint(x: originX, y: originY))
        }

        hudPanel.orderFrontRegardless()
        self.panel = hudPanel
    }

    public func hide() {
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct FloatingHUDStripView: View {
    @Bindable var controller: CambroStudioController
    @Namespace private var hudNamespace

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                Circle()
                    .fill(.red)
                    .frame(width: 10, height: 10)

                Text(Self.formatElapsed(controller.status.elapsedSeconds))
                    .font(.system(.callout, design: .monospaced).weight(.semibold))

                Button("+ Marker", systemImage: "bookmark.fill") {
                    controller.dropMarker()
                }
                .buttonStyle(.glass)
                .glassEffectID("hudMarker", in: hudNamespace)

                if controller.status.replayBufferActive {
                    Button("15s", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90") {
                        controller.saveInstantReplay(seconds: 15.0)
                    }
                    .buttonStyle(.glass)
                    .glassEffectID("hudReplay", in: hudNamespace)
                }

                Button("Stop", systemImage: "stop.fill") {
                    controller.stopRecording()
                }
                .buttonStyle(.glassProminent)
                .tint(.red)
                .glassEffectID("hudStop", in: hudNamespace)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
    }

    private static func formatElapsed(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
#endif
