import CambroCore
import CambroEngine
import SwiftUI

#if os(macOS)
import AppKit
import CoreGraphics
import CoreImage
import CoreVideo
import ScreenCaptureKit
#endif

/// Opt-in low-overhead display framing preview + live Metal shader/PiP compositor preview + audio peak meter.
public struct CambroLivePreviewView: View {
    let isEnabled: Bool
    let scene: SceneSpec
    let audioPeakDB: Double?

    #if os(macOS)
    @State private var previewImage: NSImage?
    #endif

    public init(isEnabled: Bool, scene: SceneSpec, audioPeakDB: Double?) {
        self.isEnabled = isEnabled
        self.scene = scene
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
                        Label("Sampling display…", systemImage: "display")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(height: 200)
                .task(id: PreviewTaskKey(isEnabled: isEnabled, scene: scene)) {
                    let compositor = try? MetalCompositor()
                    let ciContext = CIContext(options: [.useSoftwareRenderer: false])
                    let startUptime = ProcessInfo.processInfo.systemUptime
                    let registeredNodes = await NodeRegistry.shared.snapshotFilters()

                    while !Task.isCancelled && isEnabled {
                        if CGPreflightScreenCaptureAccess(),
                           let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                           let display = Self.resolveTargetDisplay(for: scene, from: content.displays) {
                            let filter = SCContentFilter(display: display, excludingWindows: [])
                            let cfg = SCStreamConfiguration()
                            cfg.width = 640
                            cfg.height = max(2, Int((640.0 * Double(display.height) / max(1.0, Double(display.width))).rounded()) & ~1)
                            if let cgImg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) {
                                let elapsed = ProcessInfo.processInfo.systemUptime - startUptime
                                if let compositor,
                                   Self.needsMetalPreview(scene),
                                   let compositedImg = Self.renderCompositedPreview(
                                       baseImage: cgImg,
                                       scene: scene,
                                       compositor: compositor,
                                       ciContext: ciContext,
                                       registeredNodes: registeredNodes,
                                       timestampSeconds: elapsed
                                   ) {
                                    previewImage = compositedImg
                                } else {
                                    previewImage = NSImage(cgImage: cgImg, size: NSSize(width: cfg.width, height: cfg.height))
                                }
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

    #if os(macOS)
    private struct PreviewTaskKey: Equatable {
        let isEnabled: Bool
        let scene: SceneSpec
    }

    private static func resolveTargetDisplay(for scene: SceneSpec, from displays: [SCDisplay]) -> SCDisplay? {
        for src in scene.videoSources where src.isEnabled {
            if case .display(let displayID) = src.kind,
               let match = displays.first(where: { $0.displayID == displayID }) {
                return match
            }
            if case .displayRegion(let displayID, _) = src.kind,
               let displayID,
               let match = displays.first(where: { $0.displayID == displayID }) {
                return match
            }
        }
        return displays.first
    }

    private static func needsMetalPreview(_ scene: SceneSpec) -> Bool {
        if scene.filters.contains(where: \.isEnabled) {
            return true
        }
        let enabledSources = scene.videoSources.filter(\.isEnabled)
        if enabledSources.count > 1 {
            return true
        }
        return enabledSources.contains { $0.layoutFrame != .fullCanvas || $0.cornerRadiusPoints > 0 }
    }

    private static func renderCompositedPreview(
        baseImage: CGImage,
        scene: SceneSpec,
        compositor: MetalCompositor,
        ciContext: CIContext,
        registeredNodes: [String: any VideoFilterNode],
        timestampSeconds: Double
    ) -> NSImage? {
        let width = max(2, baseImage.width & ~1)
        let height = max(2, baseImage.height & ~1)
        guard let screenPB = makePixelBuffer(from: baseImage, width: width, height: height) else {
            return nil
        }

        let primarySpec = scene.videoSources.first(where: { $0.isEnabled && $0.kind.isDirectScreenCaptureCompatible })
        var layers: [CompositorLayer] = [
            CompositorLayer(
                pixelBuffer: screenPB,
                layoutFrame: primarySpec?.layoutFrame ?? .fullCanvas,
                zIndex: primarySpec?.zIndex ?? 0,
                cornerRadiusPoints: primarySpec?.cornerRadiusPoints ?? 0
            )
        ]

        var pipHolders: [CVPixelBuffer] = []
        for src in scene.videoSources where src.isEnabled {
            if case .camera = src.kind,
               let pipPB = makePiPPlaceholderBuffer(width: 240, height: 150) {
                pipHolders.append(pipPB)
                layers.append(
                    CompositorLayer(
                        pixelBuffer: pipPB,
                        layoutFrame: src.layoutFrame,
                        zIndex: src.zIndex,
                        cornerRadiusPoints: src.cornerRadiusPoints
                    )
                )
            }
        }

        guard let compositedPB = try? compositor.compositeScene(
            canvasWidth: width,
            canvasHeight: height,
            layers: layers,
            filters: scene.filters,
            registeredNodes: registeredNodes,
            timestampSeconds: timestampSeconds
        ) else {
            _ = pipHolders
            return nil
        }
        _ = pipHolders

        let ciImage = CIImage(cvPixelBuffer: compositedPB)
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let outCG = ciContext.createCGImage(ciImage, from: rect) else {
            return nil
        }
        return NSImage(cgImage: outCG, size: NSSize(width: width, height: height))
    }

    private static func makePixelBuffer(from cgImage: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        var pb: CVPixelBuffer?
        let rc = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        )
        guard rc == kCVReturnSuccess, let pixelBuffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pixelBuffer
    }

    private static func makePiPPlaceholderBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        ) == kCVReturnSuccess, let pixelBuffer = pb else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        // Subtle dark slate card with accent ring to show exact PiP placement & rounded corners.
        ctx.setFillColor(CGColor(red: 0.14, green: 0.16, blue: 0.22, alpha: 0.96))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setStrokeColor(CGColor(red: 0.35, green: 0.72, blue: 1.0, alpha: 0.9))
        ctx.setLineWidth(4)
        ctx.stroke(CGRect(x: 4, y: 4, width: width - 8, height: height - 8))
        return pixelBuffer
    }
    #endif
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
