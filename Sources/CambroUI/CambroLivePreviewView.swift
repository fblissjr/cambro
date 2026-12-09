import CambroCore
import SwiftUI

#if os(macOS)
import AppKit
import CoreGraphics
import ScreenCaptureKit
#endif

/// Opt-in low-overhead display framing preview + live audio peak meter (zero GPU cost when disabled).
public struct CambroLivePreviewView: View {
    let isEnabled: Bool
    let audioPeakDB: Double?

    #if os(macOS)
    @State private var previewImage: NSImage?
    #endif

    public init(isEnabled: Bool, audioPeakDB: Double?) {
        self.isEnabled = isEnabled
        self.audioPeakDB = audioPeakDB
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(macOS)
            if isEnabled {
                ZStack {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(.regularMaterial)
                    if let previewImage {
                        Image(nsImage: previewImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(.rect(cornerRadius: 8))
                            .padding(4)
                    } else {
                        Label("Sampling primary display…", systemImage: "display")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(height: 180)
                .task(id: isEnabled) {
                    while !Task.isCancelled && isEnabled {
                        if CGPreflightScreenCaptureAccess(),
                           let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                           let display = content.displays.first {
                            let filter = SCContentFilter(display: display, excludingWindows: [])
                            let cfg = SCStreamConfiguration()
                            cfg.width = 640
                            cfg.height = max(2, Int((640.0 * Double(display.height) / max(1.0, Double(display.width))).rounded()) & ~1)
                            if let cgImg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) {
                                previewImage = NSImage(cgImage: cgImg, size: NSSize(width: cfg.width, height: cfg.height))
                            }
                        }
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
            }
            #endif

            if let db = audioPeakDB {
                AudioPeakMeterBar(dbFS: db)
            }
        }
    }
}

public struct AudioPeakMeterBar: View {
    let dbFS: Double

    public init(dbFS: Double) {
        self.dbFS = dbFS
    }

    private var normalizedLevel: Double {
        let clamped = min(max(dbFS, -60.0), 0.0)
        return (clamped + 60.0) / 60.0
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform")
                .font(.caption)
                .foregroundStyle(.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.quaternary)
                    Capsule()
                        .fill(normalizedLevel > 0.85 ? .red : (normalizedLevel > 0.65 ? .orange : .green))
                        .frame(width: max(4, geo.size.width * normalizedLevel))
                }
            }
            .frame(height: 6)
            Text(String(format: "%.0f dB", dbFS))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)
        }
    }
}
