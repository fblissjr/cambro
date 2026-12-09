import Foundation

public enum VideoContainerFormat: String, Codable, Sendable, CaseIterable, Equatable {
    case mp4
    case mov

    public var fileExtension: String { rawValue }
}

public enum VideoCodecKind: String, Codable, Sendable, CaseIterable, Equatable {
    case hevc
    case h264
    case proRes422
    case proRes4444

    public var requiresCustomAssetWriter: Bool {
        switch self {
        case .hevc, .h264:
            return false
        case .proRes422, .proRes4444:
            return true
        }
    }
}

public enum PiPCornerPreset: String, Codable, Sendable, CaseIterable, Equatable {
    case bottomRight = "bottom_right"
    case bottomLeft = "bottom_left"
    case topRight = "top_right"
    case topLeft = "top_left"

    public var displayName: String {
        switch self {
        case .bottomRight: return "Bottom Right"
        case .bottomLeft: return "Bottom Left"
        case .topRight: return "Top Right"
        case .topLeft: return "Top Left"
        }
    }
}

public enum PiPSizePreset: String, Codable, Sendable, CaseIterable, Equatable {
    case small
    case medium
    case large

    public var displayName: String {
        switch self {
        case .small: return "Small"
        case .medium: return "Medium"
        case .large: return "Large"
        }
    }

    public var normalizedDimensions: (width: Double, height: Double) {
        switch self {
        case .small: return (0.17, 0.18)
        case .medium: return (0.23, 0.24)
        case .large: return (0.30, 0.31)
        }
    }
}

public struct NormalizedRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public static let fullCanvas = NormalizedRect(x: 0, y: 0, width: 1, height: 1)
    public static let bottomRightPiP = NormalizedRect(x: 0.74, y: 0.72, width: 0.23, height: 0.24)

    public static func pipRect(corner: PiPCornerPreset, size: PiPSizePreset) -> NormalizedRect {
        let dims = size.normalizedDimensions
        let xMargin = 0.03
        let yMargin = 0.04
        let x: Double
        let y: Double
        switch corner {
        case .bottomRight:
            x = 1.0 - xMargin - dims.width
            y = 1.0 - yMargin - dims.height
        case .bottomLeft:
            x = xMargin
            y = 1.0 - yMargin - dims.height
        case .topRight:
            x = 1.0 - xMargin - dims.width
            y = yMargin
        case .topLeft:
            x = xMargin
            y = yMargin
        }
        return NormalizedRect(
            x: (x * 100.0).rounded() / 100.0,
            y: (y * 100.0).rounded() / 100.0,
            width: dims.width,
            height: dims.height
        )
    }

    public static func inferPiPPreset(from rect: NormalizedRect) -> (corner: PiPCornerPreset, size: PiPSizePreset) {
        let isRight = (rect.x + rect.width * 0.5) >= 0.5
        let isBottom = (rect.y + rect.height * 0.5) >= 0.5
        let corner: PiPCornerPreset
        switch (isRight, isBottom) {
        case (true, true): corner = .bottomRight
        case (false, true): corner = .bottomLeft
        case (true, false): corner = .topRight
        case (false, false): corner = .topLeft
        }
        let size: PiPSizePreset
        if rect.width <= 0.20 {
            size = .small
        } else if rect.width >= 0.27 {
            size = .large
        } else {
            size = .medium
        }
        return (corner, size)
    }

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = min(max(x, 0.0), 1.0)
        self.y = min(max(y, 0.0), 1.0)
        self.width = min(max(width, 0.01), 1.0)
        self.height = min(max(height, 0.01), 1.0)
    }

    public var csvString: String {
        String(format: "%.4f,%.4f,%.4f,%.4f", x, y, width, height)
    }

    public static func parseCSV(_ csv: String) -> NormalizedRect? {
        let parts = csv.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4 else { return nil }
        return NormalizedRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }
}

public struct DisplayPointRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = max(2.0, width)
        self.height = max(2.0, height)
    }

    public var csvString: String {
        String(format: "%.2f,%.2f,%.2f,%.2f", x, y, width, height)
    }

    /// VideoToolbox hardware YUV 4:2:0 encoders require even pixel dimensions.
    public func evenPixelDimensions(pointPixelScale: Double) -> (width: Int, height: Int) {
        let safeScale = max(1.0, pointPixelScale)
        let rawW = Int((width * safeScale).rounded(.down))
        let rawH = Int((height * safeScale).rounded(.down))
        return (width: max(2, rawW & ~1), height: max(2, rawH & ~1))
    }

    public static func parseCSV(_ csv: String) -> DisplayPointRect? {
        let parts = csv.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4, parts[2] >= 2, parts[3] >= 2 else { return nil }
        return DisplayPointRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
    }
}

public enum VideoSourceKind: Codable, Sendable, Equatable {
    case primaryDisplay
    case display(displayID: UInt32)
    case window(windowID: UInt32, appBundleID: String?)
    case displayRegion(displayID: UInt32?, rectPoints: DisplayPointRect)
    case camera(deviceUniqueID: String?)
    case remoteIOSPeer(peerName: String)

    public var isDirectScreenCaptureCompatible: Bool {
        switch self {
        case .primaryDisplay, .display, .window, .displayRegion:
            return true
        case .camera, .remoteIOSPeer:
            return false
        }
    }
}

public struct VideoSourceSpec: Identifiable, Codable, Sendable, Equatable {
    public var id: String
    public var label: String
    public var kind: VideoSourceKind
    public var layoutFrame: NormalizedRect
    public var zIndex: Int
    public var cornerRadiusPoints: Double
    public var isEnabled: Bool

    public init(
        id: String,
        label: String,
        kind: VideoSourceKind,
        layoutFrame: NormalizedRect = .fullCanvas,
        zIndex: Int = 0,
        cornerRadiusPoints: Double = 0,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.layoutFrame = layoutFrame
        self.zIndex = zIndex
        self.cornerRadiusPoints = cornerRadiusPoints
        self.isEnabled = isEnabled
    }
}

public enum AudioBusKind: Codable, Sendable, Equatable {
    case systemAudio
    case microphone(deviceUniqueID: String?)
    case processTapInclude(bundleIDs: [String])
    case processTapExclude(bundleIDs: [String])

    public var requiresCustomAudioGraph: Bool {
        switch self {
        case .systemAudio, .microphone:
            return false
        case .processTapInclude, .processTapExclude:
            return true
        }
    }
}

public struct AudioBusSpec: Identifiable, Codable, Sendable, Equatable {
    public var id: String
    public var label: String
    public var kind: AudioBusKind
    public var gainDB: Double
    public var isMuted: Bool

    public init(
        id: String,
        label: String,
        kind: AudioBusKind,
        gainDB: Double = 0.0,
        isMuted: Bool = false
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.gainDB = gainDB
        self.isMuted = isMuted
    }
}

public enum VideoFilterKind: Codable, Sendable, Equatable {
    case roundedShadow(cornerRadius: Double, padding: Double)
    case vignette(intensity: Double)
    case colorControls(exposureEV: Double, saturation: Double)
    case customMetalShader(shaderName: String, intensity: Double)
}

public struct VideoFilterSpec: Identifiable, Codable, Sendable, Equatable {
    public var id: String
    public var label: String
    public var kind: VideoFilterKind
    public var isEnabled: Bool

    public init(
        id: String,
        label: String,
        kind: VideoFilterKind,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.isEnabled = isEnabled
    }
}

public struct SceneSpec: Identifiable, Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var videoSources: [VideoSourceSpec]
    public var audioBuses: [AudioBusSpec]
    public var filters: [VideoFilterSpec]

    // Null-Means-Cascade optional overrides: `nil` inherits from `GeneralSettings`.
    public var fpsOverride: Int?
    public var containerOverride: VideoContainerFormat?
    public var codecOverride: VideoCodecKind?
    public var showsCursorOverride: Bool?
    public var showMouseClicksOverride: Bool?
    public var separateAudioTracksOverride: Bool?
    public var replayBufferEnabledOverride: Bool?
    public var writeEventsSidecarOverride: Bool?

    public init(
        id: String,
        name: String,
        videoSources: [VideoSourceSpec],
        audioBuses: [AudioBusSpec],
        filters: [VideoFilterSpec] = [],
        fpsOverride: Int? = nil,
        containerOverride: VideoContainerFormat? = nil,
        codecOverride: VideoCodecKind? = nil,
        showsCursorOverride: Bool? = nil,
        showMouseClicksOverride: Bool? = nil,
        separateAudioTracksOverride: Bool? = nil,
        replayBufferEnabledOverride: Bool? = nil,
        writeEventsSidecarOverride: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.videoSources = videoSources
        self.audioBuses = audioBuses
        self.filters = filters
        self.fpsOverride = fpsOverride.map { min(max($0, 1), 120) }
        self.containerOverride = containerOverride
        self.codecOverride = codecOverride
        self.showsCursorOverride = showsCursorOverride
        self.showMouseClicksOverride = showMouseClicksOverride
        self.separateAudioTracksOverride = separateAudioTracksOverride
        self.replayBufferEnabledOverride = replayBufferEnabledOverride
        self.writeEventsSidecarOverride = writeEventsSidecarOverride
    }

    public var fps: Int {
        get { fpsOverride ?? 60 }
        set { fpsOverride = min(max(newValue, 1), 120) }
    }

    public var container: VideoContainerFormat {
        get { containerOverride ?? .mp4 }
        set { containerOverride = newValue }
    }

    public var codec: VideoCodecKind {
        get { codecOverride ?? .hevc }
        set { codecOverride = newValue }
    }

    public var showsCursor: Bool {
        get { showsCursorOverride ?? true }
        set { showsCursorOverride = newValue }
    }

    public var showMouseClicks: Bool {
        get { showMouseClicksOverride ?? true }
        set { showMouseClicksOverride = newValue }
    }

    public var separateAudioTracks: Bool {
        get { separateAudioTracksOverride ?? true }
        set { separateAudioTracksOverride = newValue }
    }

    public var replayBufferEnabled: Bool {
        get { replayBufferEnabledOverride ?? true }
        set { replayBufferEnabledOverride = newValue }
    }

    public var writeEventsSidecar: Bool {
        get { writeEventsSidecarOverride ?? true }
        set { writeEventsSidecarOverride = newValue }
    }

    /// Resolves unset (`nil`) scene overrides from `[general]` settings and coerces ProRes to `.mov`.
    public func applyingCascade(from general: GeneralSettings) -> SceneSpec {
        let resolvedCodec = codecOverride ?? general.codec
        var resolvedContainer = containerOverride ?? general.container
        if resolvedCodec.requiresCustomAssetWriter && resolvedContainer == .mp4 {
            resolvedContainer = .mov
        }
        return SceneSpec(
            id: id,
            name: name,
            videoSources: videoSources,
            audioBuses: audioBuses,
            filters: filters,
            fpsOverride: fpsOverride ?? general.fps,
            containerOverride: resolvedContainer,
            codecOverride: resolvedCodec,
            showsCursorOverride: showsCursorOverride ?? general.showsCursor,
            showMouseClicksOverride: showMouseClicksOverride ?? general.showMouseClicks,
            separateAudioTracksOverride: separateAudioTracksOverride ?? general.separateAudioTracks,
            replayBufferEnabledOverride: replayBufferEnabledOverride ?? general.replayBufferEnabled,
            writeEventsSidecarOverride: writeEventsSidecarOverride ?? general.writeEventsSidecar
        )
    }

    public var capturesSystemAudio: Bool {
        audioBuses.contains { !$0.isMuted && $0.kind == .systemAudio }
    }

    public var activeMicrophoneDeviceID: String?? {
        for bus in audioBuses where !bus.isMuted {
            if case .microphone(let deviceID) = bus.kind {
                return .some(deviceID)
            }
        }
        return nil
    }

    public var capturesMicrophone: Bool {
        activeMicrophoneDeviceID != nil
    }

    public static var defaultScenes: [SceneSpec] {
        [
            SceneSpec(
                id: "quick-display",
                name: "Quick Display",
                videoSources: [
                    VideoSourceSpec(id: "main-screen", label: "Primary Display", kind: .primaryDisplay)
                ],
                audioBuses: [
                    AudioBusSpec(id: "sys-audio", label: "System Audio", kind: .systemAudio),
                    AudioBusSpec(id: "mic-audio", label: "Default Microphone", kind: .microphone(deviceUniqueID: nil)),
                ]
            ),
            SceneSpec(
                id: "clean-demo",
                name: "Clean Demo (No Mic)",
                videoSources: [
                    VideoSourceSpec(id: "main-screen", label: "Primary Display", kind: .primaryDisplay)
                ],
                audioBuses: [
                    AudioBusSpec(id: "sys-audio", label: "System Audio", kind: .systemAudio)
                ],
                separateAudioTracksOverride: false
            ),
            SceneSpec(
                id: "pip-studio",
                name: "Display + Camera PiP",
                videoSources: [
                    VideoSourceSpec(id: "main-screen", label: "Primary Display", kind: .primaryDisplay, zIndex: 0),
                    VideoSourceSpec(
                        id: "cam-pip",
                        label: "Camera PiP",
                        kind: .camera(deviceUniqueID: nil),
                        layoutFrame: .bottomRightPiP,
                        zIndex: 10,
                        cornerRadiusPoints: 24
                    ),
                ],
                audioBuses: [
                    AudioBusSpec(id: "sys-audio", label: "System Audio", kind: .systemAudio),
                    AudioBusSpec(id: "mic-audio", label: "Default Microphone", kind: .microphone(deviceUniqueID: nil)),
                ],
                filters: [
                    VideoFilterSpec(
                        id: "frame-polish",
                        label: "Rounded Shadow",
                        kind: .roundedShadow(cornerRadius: 18, padding: 24)
                    )
                ]
            ),
        ]
    }
}

public enum ExecutionGear: String, Codable, Sendable, Equatable {
    case directRecordingOutput
    case metalCompositor
}

public struct GearDecision: Codable, Sendable, Equatable {
    public let gear: ExecutionGear
    public let reasons: [String]

    public init(gear: ExecutionGear, reasons: [String]) {
        self.gear = gear
        self.reasons = reasons
    }
}

public enum SceneGearRouter {
    /// Deterministically picks Gear 1 (`SCRecordingOutput`) vs. Gear 2 (`MetalCompositor` + `AVAssetWriter`).
    public static func evaluate(_ scene: SceneSpec) -> GearDecision {
        var compositorReasons: [String] = []
        let enabledSources = scene.videoSources.filter(\.isEnabled)
        let enabledFilters = scene.filters.filter(\.isEnabled)
        let activeAudio = scene.audioBuses.filter { !$0.isMuted }

        if enabledSources.count != 1 {
            compositorReasons.append("Scene has \(enabledSources.count) enabled visual sources (requires multi-layer composition).")
        }
        for source in enabledSources {
            if !source.kind.isDirectScreenCaptureCompatible {
                compositorReasons.append("Source '\(source.label)' requires Metal composition.")
            }
            if source.layoutFrame != .fullCanvas || source.cornerRadiusPoints > 0 {
                compositorReasons.append("Source '\(source.label)' applies custom canvas transform or corner mask.")
            }
        }
        if !enabledFilters.isEmpty {
            compositorReasons.append("Scene enables \(enabledFilters.count) GPU filter pass(es).")
        }
        if scene.codec.requiresCustomAssetWriter {
            compositorReasons.append("Codec '\(scene.codec.rawValue)' requires custom AVAssetWriter output.")
        }
        for bus in activeAudio {
            if bus.kind.requiresCustomAudioGraph || abs(bus.gainDB) > 0.001 {
                compositorReasons.append("Audio bus '\(bus.label)' uses per-process CoreAudio tap or custom gain.")
            }
        }

        if compositorReasons.isEmpty {
            return GearDecision(
                gear: .directRecordingOutput,
                reasons: ["Single ScreenCaptureKit source with zero pixel shaders and standard system/mic audio."]
            )
        }
        return GearDecision(gear: .metalCompositor, reasons: compositorReasons)
    }
}
