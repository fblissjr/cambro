import CambroCore
import Foundation
import Metal

public struct FilterRenderContext: Sendable, Equatable {
    public var timestampSeconds: Double
    public var canvasWidth: Int
    public var canvasHeight: Int
    public var intensity: Float
    public var cornerRadius: Float
    public var padding: Float

    public init(
        timestampSeconds: Double,
        canvasWidth: Int,
        canvasHeight: Int,
        intensity: Float = 1.0,
        cornerRadius: Float = 0,
        padding: Float = 0
    ) {
        self.timestampSeconds = timestampSeconds
        self.canvasWidth = canvasWidth
        self.canvasHeight = canvasHeight
        self.intensity = intensity
        self.cornerRadius = cornerRadius
        self.padding = padding
    }
}

public protocol VideoSourceNode: Sendable {
    var id: String { get }
    var label: String { get }
    func start() async throws
    func stop() async
}

public protocol VideoFilterNode: Sendable {
    var id: String { get }
    var label: String { get }
    func encode(
        commandBuffer: any MTLCommandBuffer,
        sourceTexture: any MTLTexture,
        destinationTexture: any MTLTexture,
        context: FilterRenderContext
    ) throws
}

public protocol AudioSourceNode: Sendable {
    var id: String { get }
    var label: String { get }
    func start() async throws
    func stop() async
}

public protocol OutputSink: Sendable {
    var id: String { get }
    var outputURL: URL { get }
    func finalize() async throws
}

public actor NodeRegistry {
    public static let shared = NodeRegistry()

    private var customFilters: [String: any VideoFilterNode] = [:]

    public init() {}

    public func registerFilter(_ node: any VideoFilterNode) {
        customFilters[node.id] = node
    }

    public func filter(id: String) -> (any VideoFilterNode)? {
        customFilters[id]
    }

    public func registeredFilterIDs() -> [String] {
        customFilters.keys.sorted()
    }

    public func snapshotFilters() -> [String: any VideoFilterNode] {
        customFilters
    }

    /// Lists drop-in `.metal` shaders under `~/.config/cambro/shaders/`.
    public nonisolated func discoverUserShaderNames(in directory: URL = CambroPaths.shadersDirectory) -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries
            .filter { $0.pathExtension.lowercased() == "metal" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
    }
}
