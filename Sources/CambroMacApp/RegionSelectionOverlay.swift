#if os(macOS)
import AppKit
import CambroCore
import CoreGraphics

/// Multi-monitor interactive drag-to-crop overlay (`sharingType = .none`) converting AppKit
/// view-local bottom-left coordinates into ScreenCaptureKit top-left display logical points.
public final class RegionSelectionOverlayController {
    private var panels: [NSPanel] = []

    public init() {}

    public func present(onComplete: @escaping (UInt32?, DisplayPointRect?) -> Void) {
        dismiss()
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            onComplete(nil, nil)
            return
        }

        var completed = false
        let finishOnce: (UInt32?, DisplayPointRect?) -> Void = { [weak self] displayID, rect in
            guard !completed else { return }
            completed = true
            self?.dismiss()
            onComplete(displayID, rect)
        }

        for screen in screens {
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            let scale = Double(screen.backingScaleFactor)
            let overlayPanel = RegionOverlayPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            overlayPanel.level = .screenSaver
            overlayPanel.backgroundColor = .clear
            overlayPanel.isOpaque = false
            overlayPanel.hasShadow = false
            overlayPanel.ignoresMouseEvents = false
            overlayPanel.acceptsMouseMovedEvents = true
            overlayPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            overlayPanel.sharingType = .none

            let view = RegionDragCaptureView(
                frame: NSRect(origin: .zero, size: screen.frame.size),
                backingScaleFactor: scale
            ) { localRect in
                guard let localRect, localRect.width >= 16, localRect.height >= 16 else {
                    finishOnce(displayID, nil)
                    return
                }
                let topLeftY = screen.frame.height - localRect.maxY
                let ptRect = DisplayPointRect(
                    x: Double(localRect.minX),
                    y: Double(max(0, topLeftY)),
                    width: Double(localRect.width),
                    height: Double(localRect.height)
                )
                finishOnce(displayID, ptRect)
            }
            overlayPanel.contentView = view
            overlayPanel.makeKeyAndOrderFront(nil)
            panels.append(overlayPanel)
        }

        NSCursor.crosshair.push()
    }

    public func dismiss() {
        if !panels.isEmpty {
            NSCursor.pop()
        }
        for panel in panels {
            panel.orderOut(nil)
        }
        panels.removeAll()
    }
}

private final class RegionOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class RegionDragCaptureView: NSView {
    private let completion: (NSRect?) -> Void
    private let backingScaleFactor: Double
    private var dragStart: NSPoint?
    private var dragCurrent: NSPoint?

    init(frame frameRect: NSRect, backingScaleFactor: Double, completion: @escaping (NSRect?) -> Void) {
        self.backingScaleFactor = max(1.0, backingScaleFactor)
        self.completion = completion
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            completion(nil)
        } else {
            super.keyDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        dragStart = pt
        dragCurrent = pt
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        dragCurrent = convert(event.locationInWindow, from: nil)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        dragCurrent = convert(event.locationInWindow, from: nil)
        completion(currentSelectionRect)
    }

    private var currentSelectionRect: NSRect? {
        guard let s = dragStart, let c = dragCurrent else { return nil }
        return NSRect(
            x: min(s.x, c.x),
            y: min(s.y, c.y),
            width: abs(c.x - s.x),
            height: abs(c.y - s.y)
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.28).setFill()
        bounds.fill()

        if let sel = currentSelectionRect {
            NSGraphicsContext.current?.compositingOperation = .clear
            sel.fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver

            NSColor.white.setStroke()
            let border = NSBezierPath(rect: sel.insetBy(dx: 0.5, dy: 0.5))
            border.lineWidth = 2.0
            border.stroke()

            let ptRect = DisplayPointRect(x: 0, y: 0, width: Double(sel.width), height: Double(sel.height))
            let px = ptRect.evenPixelDimensions(pointPixelScale: backingScaleFactor)
            let labelText = "\(Int(sel.width)) × \(Int(sel.height)) pt (\(px.width) × \(px.height) px)"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let attrStr = NSAttributedString(string: labelText, attributes: attrs)
            let textSize = attrStr.size()
            let pillW = textSize.width + 18
            let pillH = textSize.height + 10
            let pillX = min(max(8, sel.midX - pillW / 2), bounds.width - pillW - 8)
            let pillY = sel.maxY + 10 + pillH < bounds.height ? (sel.maxY + 10) : max(8, sel.minY - pillH - 10)
            let pillRect = NSRect(x: pillX, y: pillY, width: pillW, height: pillH)

            NSColor.black.withAlphaComponent(0.76).setFill()
            NSBezierPath(roundedRect: pillRect, xRadius: 8, yRadius: 8).fill()
            attrStr.draw(at: NSPoint(x: pillRect.minX + 9, y: pillRect.minY + 5))
        }
    }
}
#endif
