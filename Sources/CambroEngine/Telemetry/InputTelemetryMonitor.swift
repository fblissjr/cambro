import CambroCore
import Foundation

#if os(macOS)
import AppKit

/// Captures global & local mouse click and throttled cursor movement telemetry into `EventTrackWriter`.
public final class InputTelemetryMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private let writer: EventTrackWriter
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var lastMoveTime: TimeInterval = 0
    private var lastMovePoint: NSPoint = .zero

    public init(writer: EventTrackWriter) {
        self.writer = writer
    }

    @MainActor
    public func start() {
        stop()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .mouseMoved, .leftMouseDragged]

        let gMon = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleEvent(event)
        }
        let lMon = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleEvent(event)
            return event
        }
        lock.withLock {
            self.globalMonitor = gMon
            self.localMonitor = lMon
        }
    }

    @MainActor
    public func stop() {
        let monitors = lock.withLock { () -> (Any?, Any?) in
            let m = (globalMonitor, localMonitor)
            globalMonitor = nil
            localMonitor = nil
            return m
        }
        if let g = monitors.0 { NSEvent.removeMonitor(g) }
        if let l = monitors.1 { NSEvent.removeMonitor(l) }
    }

    private func handleEvent(_ event: NSEvent) {
        let loc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(loc, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let frame = screen?.frame, frame.width > 0, frame.height > 0 else { return }

        // Normalize into top-left video coordinates [0, 1] x [0, 1].
        let normX = min(max(Double((loc.x - frame.minX) / frame.width), 0.0), 1.0)
        let normY = min(max(1.0 - Double((loc.y - frame.minY) / frame.height), 0.0), 1.0)

        switch event.type {
        case .leftMouseDown, .rightMouseDown:
            let button = event.type == .rightMouseDown ? "right" : "left"
            let w = writer
            Task {
                try? await w.append(
                    kind: .mouseClicked,
                    x: normX,
                    y: normY,
                    metadata: ["button": button]
                )
            }
        case .mouseMoved, .leftMouseDragged:
            let now = ProcessInfo.processInfo.systemUptime
            let shouldRecord = lock.withLock { () -> Bool in
                guard now - lastMoveTime >= 0.10 else { return false }
                let dx = loc.x - lastMovePoint.x
                let dy = loc.y - lastMovePoint.y
                guard (dx * dx + dy * dy) >= 36.0 else { return false }
                lastMoveTime = now
                lastMovePoint = loc
                return true
            }
            guard shouldRecord else { return }
            let w = writer
            Task {
                try? await w.append(kind: .cursorMoved, x: normX, y: normY)
            }
        default:
            break
        }
    }
}
#endif
