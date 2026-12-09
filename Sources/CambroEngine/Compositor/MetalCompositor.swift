import CambroCore
import CoreVideo
import Foundation
import Metal

public enum MetalCompositorError: LocalizedError, Sendable {
    case metalUnavailable
    case textureCacheCreationFailed(CVReturn)
    case pixelBufferPoolCreationFailed(CVReturn)
    case pixelBufferAllocationFailed(CVReturn)
    case textureWrapFailed(CVReturn)
    case shaderCompilationFailed(String)
    case commandEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .metalUnavailable:
            return "No Metal GPU device is available on this system."
        case .textureCacheCreationFailed(let rc):
            return "CVMetalTextureCacheCreate failed with status \(rc)."
        case .pixelBufferPoolCreationFailed(let rc):
            return "CVPixelBufferPoolCreate failed with status \(rc)."
        case .pixelBufferAllocationFailed(let rc):
            return "CVPixelBufferPoolCreatePixelBuffer failed with status \(rc)."
        case .textureWrapFailed(let rc):
            return "CVMetalTextureCacheCreateTextureFromImage failed with status \(rc)."
        case .shaderCompilationFailed(let reason):
            return "Metal shader compilation failed: \(reason)"
        case .commandEncodingFailed:
            return "Failed to encode Metal compute command buffer."
        }
    }
}

public struct CompositorLayer {
    public var pixelBuffer: CVPixelBuffer
    public var layoutFrame: NormalizedRect
    public var zIndex: Int
    public var cornerRadiusPoints: Double

    public init(
        pixelBuffer: CVPixelBuffer,
        layoutFrame: NormalizedRect = .fullCanvas,
        zIndex: Int = 0,
        cornerRadiusPoints: Double = 0
    ) {
        self.pixelBuffer = pixelBuffer
        self.layoutFrame = layoutFrame
        self.zIndex = zIndex
        self.cornerRadiusPoints = cornerRadiusPoints
    }
}

private struct BuiltinShaderParams {
    var intensity: Float
    var cornerRadius: Float
    var padding: Float
    var reserved: Float
}

private struct LayerCompositeParams {
    var rectX: Float
    var rectY: Float
    var rectW: Float
    var rectH: Float
    var cornerRadiusPx: Float
    var featherPx: Float
    var shadowAlpha: Float
    var reserved: Float
}

/// Zero-copy `IOSurface` + `CVMetalTextureCache` GPU compositor and hot-loaded `.metal` filter engine.
public final class MetalCompositor: @unchecked Sendable {
    private let lock = NSLock()
    public let device: any MTLDevice
    private let commandQueue: any MTLCommandQueue
    private var textureCache: CVMetalTextureCache?
    private let builtinPipelines: [String: any MTLComputePipelineState]
    private var userPipelines: [String: any MTLComputePipelineState] = [:]
    private var poolsByDimension: [String: CVPixelBufferPool] = [:]

    public init(device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()) throws {
        guard let dev = device ?? MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            throw MetalCompositorError.metalUnavailable
        }
        self.device = dev
        self.commandQueue = queue

        var cache: CVMetalTextureCache?
        let rc = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        guard rc == kCVReturnSuccess, let createdCache = cache else {
            throw MetalCompositorError.textureCacheCreationFailed(rc)
        }
        self.textureCache = createdCache

        let library: any MTLLibrary
        do {
            library = try dev.makeLibrary(source: Self.builtinMetalSource, options: nil)
        } catch {
            throw MetalCompositorError.shaderCompilationFailed(error.localizedDescription)
        }

        var compiled: [String: any MTLComputePipelineState] = [:]
        let names = [
            "cambro_passthrough",
            "cambro_vignette",
            "cambro_rounded_shadow",
            "cambro_color_controls",
            "cambro_clear_black",
            "cambro_composite_layer",
        ]
        for kernelName in names {
            guard let fn = library.makeFunction(name: kernelName) else {
                throw MetalCompositorError.shaderCompilationFailed("Missing builtin kernel '\(kernelName)'.")
            }
            compiled[kernelName] = try dev.makeComputePipelineState(function: fn)
        }
        self.builtinPipelines = compiled
    }

    public func makeIOSurfacePixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        let evenW = max(2, width & ~1)
        let evenH = max(2, height & ~1)
        let pool = try pixelBufferPool(width: evenW, height: evenH)
        var buffer: CVPixelBuffer?
        let rc = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard rc == kCVReturnSuccess, let buffer else {
            throw MetalCompositorError.pixelBufferAllocationFailed(rc)
        }
        return buffer
    }

    /// Compiles or reloads a custom `.metal` file expecting `kernel void cambro_filter(...)`.
    public func loadUserShader(
        named shaderName: String,
        directory: URL = CambroPaths.shadersDirectory
    ) throws -> any MTLComputePipelineState {
        let fileURL = directory.appendingPathComponent("\(shaderName).metal")
        let source = try String(contentsOf: fileURL, encoding: .utf8)
        return try compileCustomShaderSource(source, cacheName: shaderName)
    }

    public func compileCustomShaderSource(
        _ source: String,
        cacheName: String
    ) throws -> any MTLComputePipelineState {
        let lib: any MTLLibrary
        do {
            lib = try device.makeLibrary(source: source, options: nil)
        } catch {
            throw MetalCompositorError.shaderCompilationFailed(error.localizedDescription)
        }
        guard let fn = lib.makeFunction(name: "cambro_filter") else {
            throw MetalCompositorError.shaderCompilationFailed("Custom shader '\(cacheName)' must define `kernel void cambro_filter(...)`.")
        }
        let pipeline = try device.makeComputePipelineState(function: fn)
        lock.withLock {
            userPipelines[cacheName] = pipeline
        }
        return pipeline
    }

    /// Multi-layer zero-copy `IOSurface` scene compositor + filter chain (consulting `registeredNodes` and `.metal` shaders).
    public func compositeScene(
        canvasWidth: Int,
        canvasHeight: Int,
        layers: [CompositorLayer],
        filters: [VideoFilterSpec],
        registeredNodes: [String: any VideoFilterNode] = [:],
        timestampSeconds: Double = 0,
        shadersDirectory: URL = CambroPaths.shadersDirectory
    ) throws -> CVPixelBuffer {
        let evenW = max(2, canvasWidth & ~1)
        let evenH = max(2, canvasHeight & ~1)
        let sortedLayers = layers.sorted { $0.zIndex < $1.zIndex }

        var currentBuffer: CVPixelBuffer
        if sortedLayers.isEmpty {
            let blank = try makeIOSurfacePixelBuffer(width: evenW, height: evenH)
            try dispatchClearBlack(outputBuffer: blank)
            currentBuffer = blank
        } else if sortedLayers.count == 1,
                  sortedLayers[0].layoutFrame == .fullCanvas,
                  sortedLayers[0].cornerRadiusPoints <= 0,
                  CVPixelBufferGetWidth(sortedLayers[0].pixelBuffer) == evenW,
                  CVPixelBufferGetHeight(sortedLayers[0].pixelBuffer) == evenH {
            currentBuffer = sortedLayers[0].pixelBuffer
        } else {
            let baseCanvas = try makeIOSurfacePixelBuffer(width: evenW, height: evenH)
            try dispatchClearBlack(outputBuffer: baseCanvas)
            var canvas = baseCanvas
            for layer in sortedLayers {
                let nextCanvas = try makeIOSurfacePixelBuffer(width: evenW, height: evenH)
                try dispatchLayerComposite(
                    baseBuffer: canvas,
                    overlayBuffer: layer.pixelBuffer,
                    outputBuffer: nextCanvas,
                    layoutFrame: layer.layoutFrame,
                    cornerRadiusPx: Float(layer.cornerRadiusPoints),
                    shadowAlpha: layer.zIndex > 0 ? 0.35 : 0.0
                )
                canvas = nextCanvas
            }
            currentBuffer = canvas
        }

        let activeFilters = filters.filter(\.isEnabled)
        if activeFilters.isEmpty {
            if sortedLayers.count == 1 && currentBuffer === sortedLayers[0].pixelBuffer {
                let copyOut = try makeIOSurfacePixelBuffer(width: evenW, height: evenH)
                try dispatchKernel(
                    pipeline: builtinPipelines["cambro_passthrough"]!,
                    params: BuiltinShaderParams(intensity: 1, cornerRadius: 0, padding: 0, reserved: 0),
                    inputBuffer: currentBuffer,
                    outputBuffer: copyOut
                )
                return copyOut
            }
            return currentBuffer
        }

        for filter in activeFilters {
            let nextOutput = try makeIOSurfacePixelBuffer(width: evenW, height: evenH)
            switch filter.kind {
            case .roundedShadow(let radius, let padding):
                try dispatchKernel(
                    pipeline: builtinPipelines["cambro_rounded_shadow"]!,
                    params: BuiltinShaderParams(
                        intensity: 1,
                        cornerRadius: Float(radius),
                        padding: Float(padding),
                        reserved: 0
                    ),
                    inputBuffer: currentBuffer,
                    outputBuffer: nextOutput
                )
            case .vignette(let intensity):
                try dispatchKernel(
                    pipeline: builtinPipelines["cambro_vignette"]!,
                    params: BuiltinShaderParams(intensity: Float(intensity), cornerRadius: 0, padding: 0, reserved: 0),
                    inputBuffer: currentBuffer,
                    outputBuffer: nextOutput
                )
            case .colorControls(let exposureEV, let saturation):
                try dispatchKernel(
                    pipeline: builtinPipelines["cambro_color_controls"]!,
                    params: BuiltinShaderParams(
                        intensity: Float(exposureEV),
                        cornerRadius: 0,
                        padding: 0,
                        reserved: Float(saturation)
                    ),
                    inputBuffer: currentBuffer,
                    outputBuffer: nextOutput
                )
            case .customMetalShader(let shaderName, let intensity):
                if let customNode = registeredNodes[shaderName] {
                    try dispatchCustomFilterNode(
                        customNode,
                        inputBuffer: currentBuffer,
                        outputBuffer: nextOutput,
                        context: FilterRenderContext(
                            timestampSeconds: timestampSeconds,
                            canvasWidth: evenW,
                            canvasHeight: evenH,
                            intensity: Float(intensity)
                        )
                    )
                } else {
                    let cached = lock.withLock { userPipelines[shaderName] }
                    let pipeline = try cached ?? loadUserShader(named: shaderName, directory: shadersDirectory)
                    try dispatchKernel(
                        pipeline: pipeline,
                        params: BuiltinShaderParams(intensity: Float(intensity), cornerRadius: 0, padding: 0, reserved: 0),
                        inputBuffer: currentBuffer,
                        outputBuffer: nextOutput
                    )
                }
            }
            currentBuffer = nextOutput
        }
        return currentBuffer
    }

    /// Zero-copy `IOSurface` filter pipeline over a single BGRA `CVPixelBuffer`.
    public func processPixelBuffer(
        _ inputBuffer: CVPixelBuffer,
        filters: [VideoFilterSpec],
        registeredNodes: [String: any VideoFilterNode] = [:],
        timestampSeconds: Double = 0,
        shadersDirectory: URL = CambroPaths.shadersDirectory
    ) throws -> CVPixelBuffer {
        try compositeScene(
            canvasWidth: CVPixelBufferGetWidth(inputBuffer),
            canvasHeight: CVPixelBufferGetHeight(inputBuffer),
            layers: [CompositorLayer(pixelBuffer: inputBuffer)],
            filters: filters,
            registeredNodes: registeredNodes,
            timestampSeconds: timestampSeconds,
            shadersDirectory: shadersDirectory
        )
    }

    private func pixelBufferPool(width: Int, height: Int) throws -> CVPixelBufferPool {
        let key = "\(width)x\(height)"
        if let existing = lock.withLock({ poolsByDimension[key] }) {
            return existing
        }

        let pixelBufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pool: CVPixelBufferPool?
        let rc = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, pixelBufferAttrs as CFDictionary, &pool)
        guard rc == kCVReturnSuccess, let created = pool else {
            throw MetalCompositorError.pixelBufferPoolCreationFailed(rc)
        }
        lock.withLock {
            poolsByDimension[key] = created
        }
        return created
    }

    private func wrapTexture(_ pixelBuffer: CVPixelBuffer) throws -> (CVMetalTexture, any MTLTexture) {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let result: (CVReturn, CVMetalTexture?) = try lock.withLock {
            guard let cache = textureCache else {
                throw MetalCompositorError.metalUnavailable
            }
            var cvTex: CVMetalTexture?
            let rc = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                cache,
                pixelBuffer,
                nil,
                .bgra8Unorm,
                width,
                height,
                0,
                &cvTex
            )
            return (rc, cvTex)
        }

        guard result.0 == kCVReturnSuccess, let cvTex = result.1, let mtlTex = CVMetalTextureGetTexture(cvTex) else {
            throw MetalCompositorError.textureWrapFailed(result.0)
        }
        return (cvTex, mtlTex)
    }

    private func dispatchClearBlack(outputBuffer: CVPixelBuffer) throws {
        let (outHolder, outTex) = try wrapTexture(outputBuffer)
        guard let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeComputeCommandEncoder() else {
            throw MetalCompositorError.commandEncodingFailed
        }
        let pipeline = builtinPipelines["cambro_clear_black"]!
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(outTex, index: 0)
        dispatchGrid(encoder: encoder, pipeline: pipeline, width: outTex.width, height: outTex.height)
        encoder.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        _ = outHolder
    }

    private func dispatchLayerComposite(
        baseBuffer: CVPixelBuffer,
        overlayBuffer: CVPixelBuffer,
        outputBuffer: CVPixelBuffer,
        layoutFrame: NormalizedRect,
        cornerRadiusPx: Float,
        shadowAlpha: Float
    ) throws {
        let (baseHolder, baseTex) = try wrapTexture(baseBuffer)
        let (ovHolder, ovTex) = try wrapTexture(overlayBuffer)
        let (outHolder, outTex) = try wrapTexture(outputBuffer)
        guard let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeComputeCommandEncoder() else {
            throw MetalCompositorError.commandEncodingFailed
        }
        let pipeline = builtinPipelines["cambro_composite_layer"]!
        var params = LayerCompositeParams(
            rectX: Float(layoutFrame.x),
            rectY: Float(layoutFrame.y),
            rectW: Float(layoutFrame.width),
            rectH: Float(layoutFrame.height),
            cornerRadiusPx: cornerRadiusPx,
            featherPx: 1.0,
            shadowAlpha: shadowAlpha,
            reserved: 0
        )
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(baseTex, index: 0)
        encoder.setTexture(ovTex, index: 1)
        encoder.setTexture(outTex, index: 2)
        encoder.setBytes(&params, length: MemoryLayout<LayerCompositeParams>.stride, index: 0)
        dispatchGrid(encoder: encoder, pipeline: pipeline, width: outTex.width, height: outTex.height)
        encoder.endEncoding()
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        _ = (baseHolder, ovHolder, outHolder)
    }

    private func dispatchCustomFilterNode(
        _ node: any VideoFilterNode,
        inputBuffer: CVPixelBuffer,
        outputBuffer: CVPixelBuffer,
        context: FilterRenderContext
    ) throws {
        let (inHolder, inTex) = try wrapTexture(inputBuffer)
        let (outHolder, outTex) = try wrapTexture(outputBuffer)
        guard let cmdBuf = commandQueue.makeCommandBuffer() else {
            throw MetalCompositorError.commandEncodingFailed
        }
        try node.encode(
            commandBuffer: cmdBuf,
            sourceTexture: inTex,
            destinationTexture: outTex,
            context: context
        )
        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        _ = (inHolder, outHolder)
    }

    private func dispatchKernel(
        pipeline: any MTLComputePipelineState,
        params: BuiltinShaderParams,
        inputBuffer: CVPixelBuffer,
        outputBuffer: CVPixelBuffer
    ) throws {
        let (inHolder, inTex) = try wrapTexture(inputBuffer)
        let (outHolder, outTex) = try wrapTexture(outputBuffer)
        guard let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeComputeCommandEncoder() else {
            throw MetalCompositorError.commandEncodingFailed
        }

        var mutableParams = params
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(inTex, index: 0)
        encoder.setTexture(outTex, index: 1)
        encoder.setBytes(&mutableParams, length: MemoryLayout<BuiltinShaderParams>.stride, index: 0)
        dispatchGrid(encoder: encoder, pipeline: pipeline, width: outTex.width, height: outTex.height)
        encoder.endEncoding()

        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        _ = (inHolder, outHolder)
    }

    private func dispatchGrid(
        encoder: any MTLComputeCommandEncoder,
        pipeline: any MTLComputePipelineState,
        width: Int,
        height: Int
    ) {
        let w = max(1, min(16, pipeline.threadExecutionWidth))
        let h = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / w))
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        let gridSize = MTLSize(width: width, height: height, depth: 1)
        encoder.dispatchThreads(gridSize, threadsPerThreadgroup: threadsPerGroup)
    }

    private static let builtinMetalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct CambroParams {
        float intensity;
        float cornerRadius;
        float padding;
        float reserved;
    };

    struct LayerCompositeParams {
        float rectX;
        float rectY;
        float rectW;
        float rectH;
        float cornerRadiusPx;
        float featherPx;
        float shadowAlpha;
        float reserved;
    };

    kernel void cambro_clear_black(
        texture2d<float, access::write> outTex [[texture(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }
        outTex.write(float4(0.0, 0.0, 0.0, 1.0), gid);
    }

    kernel void cambro_composite_layer(
        texture2d<float, access::read> baseTex [[texture(0)]],
        texture2d<float, access::read> overlayTex [[texture(1)]],
        texture2d<float, access::write> outTex [[texture(2)]],
        constant LayerCompositeParams &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = outTex.get_width();
        uint h = outTex.get_height();
        if (gid.x >= w || gid.y >= h) { return; }

        float4 basePx = baseTex.read(gid);
        float2 pos = float2(gid) + 0.5;
        float2 canvasSize = float2(w, h);
        float2 rMin = float2(p.rectX, p.rectY) * canvasSize;
        float2 rSize = max(float2(p.rectW, p.rectH) * canvasSize, float2(2.0));
        float2 halfSize = rSize * 0.5;
        float2 center = rMin + halfSize;
        float radius = clamp(p.cornerRadiusPx, 0.0, min(halfSize.x, halfSize.y));

        float2 q = abs(pos - center) - (halfSize - float2(radius));
        float sdf = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;

        if (sdf <= 0.5) {
            float2 uv = clamp((pos - rMin) / rSize, 0.0, 0.9999);
            uint2 ovCoord = uint2(uv * float2(overlayTex.get_width(), overlayTex.get_height()));
            ovCoord.x = min(ovCoord.x, overlayTex.get_width() - 1);
            ovCoord.y = min(ovCoord.y, overlayTex.get_height() - 1);
            float4 ovPx = overlayTex.read(ovCoord);
            float alpha = clamp((0.5 - sdf) / max(p.featherPx, 0.5), 0.0, 1.0) * ovPx.a;
            float3 blended = mix(basePx.rgb, ovPx.rgb, alpha);
            outTex.write(float4(blended, 1.0), gid);
        } else if (p.shadowAlpha > 0.001 && sdf < 24.0) {
            float shadow = 1.0 - p.shadowAlpha * exp(-sdf * 0.14);
            outTex.write(float4(basePx.rgb * shadow, basePx.a), gid);
        } else {
            outTex.write(basePx, gid);
        }
    }

    kernel void cambro_passthrough(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant CambroParams &params [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }
        outTex.write(inTex.read(gid), gid);
    }

    kernel void cambro_vignette(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant CambroParams &params [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = outTex.get_width();
        uint h = outTex.get_height();
        if (gid.x >= w || gid.y >= h) { return; }
        float2 uv = (float2(gid) + 0.5) / float2(w, h);
        float2 centered = uv - 0.5;
        float dist = length(centered) * 1.4142;
        float factor = clamp(1.0 - params.intensity * dist * dist * 0.65, 0.15, 1.0);
        float4 px = inTex.read(gid);
        outTex.write(float4(px.rgb * factor, px.a), gid);
    }

    kernel void cambro_rounded_shadow(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant CambroParams &params [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = outTex.get_width();
        uint h = outTex.get_height();
        if (gid.x >= w || gid.y >= h) { return; }

        float2 pos = float2(gid);
        float2 size = float2(w, h);
        float pad = clamp(params.padding, 0.0, min(size.x, size.y) * 0.25);
        float radius = max(params.cornerRadius, 2.0);

        float2 innerMin = float2(pad, pad);
        float2 innerMax = size - float2(pad, pad);
        float2 innerSize = max(innerMax - innerMin, float2(2.0));

        float2 halfInner = innerSize * 0.5;
        float2 center = innerMin + halfInner;
        float2 q = abs(pos - center) - (halfInner - float2(radius));
        float sdf = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;

        float3 backdropTop = float3(0.09, 0.11, 0.15);
        float3 backdropBottom = float3(0.04, 0.05, 0.08);
        float3 bg = mix(backdropTop, backdropBottom, pos.y / max(size.y, 1.0));
        float shadow = 1.0 - 0.45 * exp(-max(sdf, 0.0) * 0.08);
        bg *= shadow;

        if (sdf <= 0.0) {
            float2 srcUV = clamp((pos - innerMin) / innerSize, 0.0, 0.9999);
            uint2 srcCoord = uint2(srcUV * size);
            float4 fg = inTex.read(srcCoord);
            float edgeAlpha = clamp(0.5 - sdf, 0.0, 1.0);
            float3 blended = mix(bg, fg.rgb, edgeAlpha);
            outTex.write(float4(blended, 1.0), gid);
        } else {
            outTex.write(float4(bg, 1.0), gid);
        }
    }

    kernel void cambro_color_controls(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant CambroParams &params [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }
        float4 px = inTex.read(gid);
        float exposureScale = exp2(params.intensity);
        float3 rgb = px.rgb * exposureScale;
        float luma = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        float sat = params.reserved <= 0.0 ? 1.0 : params.reserved;
        rgb = clamp(mix(float3(luma), rgb, sat), 0.0, 1.0);
        outTex.write(float4(rgb, px.a), gid);
    }
    """
}
