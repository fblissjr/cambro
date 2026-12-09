import AVFoundation
import CambroCore
import CambroEngine
import CambroPost
import CoreMedia
import CoreVideo
import Foundation
import Metal
import Testing

private final class TintSwiftFilterNode: VideoFilterNode, @unchecked Sendable {
    let id = "swift-tint-node"
    let label = "Swift Tint Node"
    private let pipeline: any MTLComputePipelineState

    init(device: any MTLDevice) throws {
        let src = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void tint_green(
            texture2d<float, access::read> inTex [[texture(0)]],
            texture2d<float, access::write> outTex [[texture(1)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }
            float4 px = inTex.read(gid);
            outTex.write(float4(px.r, 1.0, px.b, 1.0), gid);
        }
        """
        let lib = try device.makeLibrary(source: src, options: nil)
        let fn = lib.makeFunction(name: "tint_green")!
        self.pipeline = try device.makeComputePipelineState(function: fn)
    }

    func encode(
        commandBuffer: any MTLCommandBuffer,
        sourceTexture: any MTLTexture,
        destinationTexture: any MTLTexture,
        context: FilterRenderContext
    ) throws {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else { return }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(sourceTexture, index: 0)
        encoder.setTexture(destinationTexture, index: 1)
        let w = max(1, min(16, pipeline.threadExecutionWidth))
        let h = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / w))
        encoder.dispatchThreads(
            MTLSize(width: destinationTexture.width, height: destinationTexture.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1)
        )
        encoder.endEncoding()
    }
}

private final class MockHeylookURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var capturedMessagesBody: [String: Any]?
    nonisolated(unsafe) static var capturedRequestID: String?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let responseData: Data
        if url.path.hasSuffix("/v1/models") {
            let payload: [String: Any] = [
                "data": [
                    ["id": "embed-gemma", "capabilities": ["embedding"]],
                    ["id": "qwen-local-chat", "capabilities": ["chat", "tools"]],
                ]
            ]
            responseData = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        } else if url.path.hasSuffix("/v1/messages") {
            Self.capturedRequestID = request.value(forHTTPHeaderField: "X-Request-ID")
            let bodyData: Data?
            if let httpBody = request.httpBody {
                bodyData = httpBody
            } else if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = Data()
                var tmp = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&tmp, maxLength: tmp.count)
                    if n <= 0 { break }
                    buf.append(contentsOf: tmp[0..<n])
                }
                bodyData = buf
            } else {
                bodyData = nil
            }
            if let bodyData {
                Self.capturedMessagesBody = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            }
            let reply: [String: Any] = [
                "id": "msg_test",
                "content": [
                    ["type": "text", "text": "## Summary\n- Reproduced auth redirect bug."]
                ],
            ]
            responseData = (try? JSONSerialization.data(withJSONObject: reply)) ?? Data()
        } else {
            responseData = Data()
        }

        let httpResp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: httpResp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseData)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func isMetalAccessibleInCurrentEnvironment() -> Bool {
    MTLCreateSystemDefaultDevice() != nil
}

private func isUnixSocketConnectAllowedInCurrentEnvironment() -> Bool {
    let probePath = "/tmp/cambro-probe-\(UUID().uuidString.lowercased().prefix(8)).sock"
    defer { _ = Darwin.unlink(probePath) }
    let server = UnixSocketControlServer(socketPath: probePath) { _ in
        ControlResponse(ok: true)
    }
    guard (try? server.start()) != nil else { return false }
    defer { server.stop() }
    do {
        _ = try UnixSocketControlClient.send(ControlRequest(action: .ping), socketPath: probePath, timeoutSeconds: 1.0)
        return true
    } catch let UnixSocketControlError.connectFailed(_, code) where code == EPERM {
        return false
    } catch {
        return true
    }
}

@Suite("Cambro Core, Metal Compositor & Control Plane Tests")
struct CambroCoreAndEngineTests {
    @Test("SceneGearRouter selects Gear 1 for single screen and Gear 2 for PiP, shaders, ProRes, or CATap")
    func gearRoutingDecisions() {
        let defaults = SceneSpec.defaultScenes
        let quick = defaults.first { $0.id == "quick-display" }!
        let quickDecision = SceneGearRouter.evaluate(quick)
        #expect(quickDecision.gear == .directRecordingOutput)

        let pip = defaults.first { $0.id == "pip-studio" }!
        let pipDecision = SceneGearRouter.evaluate(pip)
        #expect(pipDecision.gear == .metalCompositor)

        var proResScene = quick
        proResScene.codec = .proRes4444
        #expect(SceneGearRouter.evaluate(proResScene).gear == .metalCompositor)

        var processTapScene = quick
        processTapScene.audioBuses.append(
            AudioBusSpec(
                id: "zoom-only",
                label: "Zoom Tap",
                kind: .processTapInclude(bundleIDs: ["us.zoom.xos"])
            )
        )
        #expect(SceneGearRouter.evaluate(processTapScene).gear == .metalCompositor)
    }

    @Test("DisplayPointRect clamps Retina pixel dimensions to even VideoToolbox-safe integers")
    func evenPixelDimensions() {
        let oddPoints = DisplayPointRect(x: 15, y: 25, width: 333, height: 217)
        let px1x = oddPoints.evenPixelDimensions(pointPixelScale: 1.0)
        #expect(px1x.width == 332)
        #expect(px1x.height == 216)
        #expect(px1x.width % 2 == 0)
        #expect(px1x.height % 2 == 0)

        let px2x = oddPoints.evenPixelDimensions(pointPixelScale: 2.0)
        #expect(px2x.width == 666)
        #expect(px2x.height == 434)

        let parsed = DisplayPointRect.parseCSV("10, 20, 640, 360")
        #expect(parsed == DisplayPointRect(x: 10, y: 20, width: 640, height: 360))
    }

    @Test("CambroTOMLCodec round-trips configuration and scenes cleanly")
    func tomlRoundTrip() throws {
        var cfg = CambroConfig()
        cfg.general.outputDir = "recordings/custom"
        cfg.general.container = .mov
        cfg.general.codec = .hevc
        cfg.general.fps = 60
        cfg.post.autoTranscribe = true
        cfg.post.captionFormat = .vtt

        let encoded = CambroTOMLCodec.encode(cfg)
        let decoded = try CambroTOMLCodec.parse(encoded)

        #expect(decoded.general.outputDir == "recordings/custom")
        #expect(decoded.general.container == .mov)
        #expect(decoded.post.autoTranscribe == true)
        #expect(decoded.post.captionFormat == .vtt)
        #expect(decoded.scenes.count == cfg.scenes.count)
        #expect(SceneGearRouter.evaluate(decoded.scene(id: "quick-display")).gear == .directRecordingOutput)
        #expect(SceneGearRouter.evaluate(decoded.scene(id: "pip-studio")).gear == .metalCompositor)
    }

    @Test("EventTrackWriter writes CMClock-synchronized JSONL events and chapter markers")
    func eventTrackJSONLRoundTrip() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cambro-events-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let mediaURL = tmpDir.appendingPathComponent("demo.mp4")
        let sidecarURL = EventTrackCodec.sidecarURL(for: mediaURL)
        #expect(sidecarURL.lastPathComponent == "demo.events.jsonl")

        let writer = try EventTrackWriter(fileURL: sidecarURL)
        try await writer.append(kind: .sessionStarted, label: "Quick Display")
        try await writer.append(kind: .chapterMarker, label: "Reproduced 500 error")
        try await writer.append(kind: .mouseClicked, x: 0.42, y: 0.75)
        try await writer.append(kind: .sessionStopped)
        #expect(await writer.markerCount == 1)
        try await writer.close()

        let text = try String(contentsOf: sidecarURL, encoding: .utf8)
        let decoded = try EventTrackCodec.decodeLines(text)
        #expect(decoded.count == 4)
        #expect(decoded[0].kind == .sessionStarted)
        #expect(decoded[1].kind == .chapterMarker)
        #expect(decoded[1].label == "Reproduced 500 error")
        #expect(decoded[2].x == 0.42)
    }

    @Test("RecordingStore persists, updates, and queries records in SQLite WAL mode")
    func sqliteRecordingStoreCRUD() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cambro-db-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = try RecordingStore(databaseURL: tmpDir.appendingPathComponent("test.sqlite3"))
        let rec = RecordingRecord(
            id: "rec-001",
            title: "2026-12-09-quick-display",
            sceneID: "quick-display",
            gear: .directRecordingOutput,
            mediaPath: "/tmp/demo.mp4",
            eventsPath: "/tmp/demo.events.jsonl",
            durationSeconds: 12.4,
            byteSize: 4_200_000,
            width: 2560,
            height: 1440,
            audioTrackCount: 2,
            markers: ["Auth redirect bug"]
        )
        try await store.upsert(rec)
        try await store.updateCaptionsPath(id: "rec-001", captionsPath: "/tmp/demo.srt")

        let fetched = try await store.get(id: "rec-001")
        let unwrapped = try #require(fetched)
        #expect(unwrapped.captionsPath == "/tmp/demo.srt")
        #expect(unwrapped.markers == ["Auth redirect bug"])
        #expect(unwrapped.audioTrackCount == 2)

        let recent = try await store.listRecent(limit: 10)
        #expect(recent.count == 1)

        try await store.delete(id: "rec-001")
        #expect(try await store.get(id: "rec-001") == nil)
    }

    @Test(
        "MetalCompositor runs zero-copy IOSurface builtin and custom runtime .metal shaders",
        .enabled(if: isMetalAccessibleInCurrentEnvironment(), "Requires IOKit Metal GPU access outside Seatbelt sandbox")
    )
    func metalCompositorZeroCopyAndRuntimeShader() throws {
        let compositor = try MetalCompositor()
        let input = try compositor.makeIOSurfacePixelBuffer(width: 64, height: 64)
        #expect(CVPixelBufferGetIOSurface(input) != nil)

        CVPixelBufferLockBaseAddress(input, [])
        if let base = CVPixelBufferGetBaseAddress(input) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(input)
            for y in 0..<64 {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                for x in 0..<64 {
                    row[x * 4 + 0] = 200 // B
                    row[x * 4 + 1] = 100 // G
                    row[x * 4 + 2] = 50  // R
                    row[x * 4 + 3] = 255 // A
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(input, [])

        // 1. Built-in roundedShadow + vignette passes
        let builtinOut = try compositor.processPixelBuffer(
            input,
            filters: [
                VideoFilterSpec(id: "f1", label: "Rounded", kind: .roundedShadow(cornerRadius: 8, padding: 6)),
                VideoFilterSpec(id: "f2", label: "Vignette", kind: .vignette(intensity: 0.5)),
            ]
        )
        #expect(CVPixelBufferGetWidth(builtinOut) == 64)
        #expect(CVPixelBufferGetHeight(builtinOut) == 64)
        #expect(CVPixelBufferGetIOSurface(builtinOut) != nil)

        // 2. Runtime user .metal shader hot-loaded from disk
        let shaderDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cambro-shaders-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: shaderDir) }
        try FileManager.default.createDirectory(at: shaderDir, withIntermediateDirectories: true)

        let customMetal = """
        #include <metal_stdlib>
        using namespace metal;
        struct CambroParams { float intensity; float cornerRadius; float padding; float reserved; };
        kernel void cambro_filter(
            texture2d<float, access::read> inTex [[texture(0)]],
            texture2d<float, access::write> outTex [[texture(1)]],
            constant CambroParams &params [[buffer(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) { return; }
            float4 px = inTex.read(gid);
            outTex.write(float4(1.0 - px.rgb, px.a), gid);
        }
        """
        try customMetal.write(to: shaderDir.appendingPathComponent("invert_test.metal"), atomically: true, encoding: .utf8)

        let customOut = try compositor.processPixelBuffer(
            input,
            filters: [
                VideoFilterSpec(
                    id: "u1",
                    label: "Invert",
                    kind: .customMetalShader(shaderName: "invert_test", intensity: 1.0)
                )
            ],
            shadersDirectory: shaderDir
        )
        CVPixelBufferLockBaseAddress(customOut, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(customOut, .readOnly) }
        let outBase = try #require(CVPixelBufferGetBaseAddress(customOut)).assumingMemoryBound(to: UInt8.self)
        // Original B=200 -> inverted ~55
        #expect(abs(Int(outBase[0]) - 55) <= 2)
        // Original G=100 -> inverted ~155
        #expect(abs(Int(outBase[1]) - 155) <= 2)
    }

    @Test("Control wire JSON and CaptureSessionActor handleControlRequest dispatch cleanly")
    func controlWireAndActorDispatch() async throws {
        let shortID = String(UUID().uuidString.lowercased().prefix(8))
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("cambro-wire-\(shortID)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dbDir) }

        let store = try RecordingStore(databaseURL: dbDir.appendingPathComponent("db.sqlite3"))
        let actor = CaptureSessionActor(store: store, configProvider: { CambroConfig() })

        let reqData = try JSONEncoder().encode(ControlRequest(action: .listScenes))
        let decodedReq = try JSONDecoder().decode(ControlRequest.self, from: reqData)
        let resp = await actor.handleControlRequest(decodedReq)
        #expect(resp.ok == true)
        #expect((resp.scenes?.count ?? 0) >= 3)
        #expect(resp.status?.state == .idle)
    }

    @Test(
        "UnixSocketControlServer and Client round-trip control commands with 0600 permissions",
        .enabled(if: isUnixSocketConnectAllowedInCurrentEnvironment(), "Requires AF_UNIX connect permission outside Seatbelt sandbox")
    )
    func unixSocketControlRoundTrip() async throws {
        let shortID = String(UUID().uuidString.lowercased().prefix(8))
        let sockPath = "/tmp/cambro-t-\(shortID).sock"
        let dbDir = FileManager.default.temporaryDirectory.appendingPathComponent("cambro-sockdb-\(shortID)", isDirectory: true)
        defer {
            _ = Darwin.unlink(sockPath)
            try? FileManager.default.removeItem(at: dbDir)
        }

        let store = try RecordingStore(databaseURL: dbDir.appendingPathComponent("db.sqlite3"))
        let actor = CaptureSessionActor(store: store, configProvider: { CambroConfig() })
        let server = UnixSocketControlServer(socketPath: sockPath) { req in
            await actor.handleControlRequest(req)
        }
        try server.start()
        defer { server.stop() }

        #expect(UnixSocketControlClient.isDaemonReachable(socketPath: sockPath))

        let attrs = try FileManager.default.attributesOfItem(atPath: sockPath)
        let posixPerms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((posixPerms & 0o777) == 0o600)

        let scenesResp = try UnixSocketControlClient.send(
            ControlRequest(action: .listScenes),
            socketPath: sockPath
        )
        #expect(scenesResp.ok == true)
        #expect((scenesResp.scenes?.count ?? 0) >= 3)
    }

    @Test("CaptionFormatter, SmartSlugger sanitizer, and UserExecutableHooksRunner work end-to-end")
    func postCaptureFormattingAndHookExecution() async throws {
        let cues = [
            CaptionCue(startSeconds: 0.5, endSeconds: 2.25, text: "First reproduction step"),
            CaptionCue(startSeconds: 62.0, endSeconds: 65.1, text: "Auth token refresh failed"),
        ]
        let srt = CaptionFormatter.format(cues, as: .srt)
        #expect(srt.contains("00:00:00,500 --> 00:00:02,250"))
        #expect(srt.contains("00:01:02,000 --> 00:01:05,100"))

        let vtt = CaptionFormatter.format(cues, as: .vtt)
        #expect(vtt.hasPrefix("WEBVTT"))
        #expect(vtt.contains("00:01:02.000 --> 00:01:05.100"))

        #expect(SmartSluggerHook.sanitizeSlug("  Fix Auth 500 Error!! ") == "fix-auth-500-error")

        #if os(macOS)
        let hooksDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cambro-hooks-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: hooksDir) }
        try FileManager.default.createDirectory(at: hooksDir, withIntermediateDirectories: true)

        let markerOut = hooksDir.appendingPathComponent("hook_received.json")
        let hookScript = hooksDir.appendingPathComponent("01-capture-json.sh")
        let scriptText = """
        #!/usr/bin/env bash
        cat > "\(markerOut.path)"
        echo "hook-ok"
        """
        try scriptText.write(to: hookScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookScript.path)

        let rec = RecordingRecord(
            id: "hook-rec-1",
            title: "hook-test",
            sceneID: "quick-display",
            gear: .directRecordingOutput,
            mediaPath: "/tmp/hook-test.mp4",
            durationSeconds: 3.0,
            byteSize: 1024,
            width: 1920,
            height: 1080,
            audioTrackCount: 2
        )
        let runner = UserExecutableHooksRunner(hooksDirectory: hooksDir)
        let reports = await runner.executeAll(for: rec)
        #expect(reports.count == 1)
        #expect(reports[0].exitCode == 0)
        #expect(reports[0].stdout.contains("hook-ok"))

        let echoedData = try Data(contentsOf: markerOut)
        let decodedRec = try JSONDecoder().decode(RecordingRecord.self, from: echoedData)
        #expect(decodedRec.id == "hook-rec-1")
        #endif
    }

    @Test("SceneSpec Null-Means-Cascade inherits [general], preserves overrides, and coerces ProRes to .mov")
    func sceneCascadeAndProResCoercion() {
        var general = GeneralSettings()
        general.codec = .proRes4444
        general.container = .mp4
        general.fps = 30
        general.separateAudioTracks = false

        let quick = SceneSpec.defaultScenes.first { $0.id == "quick-display" }!
        let resolvedQuick = quick.applyingCascade(from: general)
        #expect(resolvedQuick.codec == .proRes4444)
        #expect(resolvedQuick.container == .mov)
        #expect(resolvedQuick.fps == 30)
        #expect(resolvedQuick.separateAudioTracks == false)
        #expect(SceneGearRouter.evaluate(resolvedQuick).gear == .metalCompositor)

        var custom = quick
        custom.codecOverride = .h264
        custom.separateAudioTracksOverride = true
        let resolvedCustom = custom.applyingCascade(from: general)
        #expect(resolvedCustom.codec == .h264)
        #expect(resolvedCustom.container == .mp4)
        #expect(resolvedCustom.separateAudioTracks == true)
    }

    @Test("CambroTOMLCodec preserves leading comments and round-trips full Gear 2 scenes losslessly")
    func losslessCommentPreservingTOMLRoundTrip() throws {
        let richScene = SceneSpec(
            id: "obs-studio",
            name: "OBS Studio Graph",
            videoSources: [
                VideoSourceSpec(id: "disp", label: "Display", kind: .primaryDisplay, zIndex: 0),
                VideoSourceSpec(
                    id: "cam",
                    label: "Continuity Cam",
                    kind: .camera(deviceUniqueID: "cam-uid-1"),
                    layoutFrame: .bottomRightPiP,
                    zIndex: 10,
                    cornerRadiusPoints: 24
                ),
            ],
            audioBuses: [
                AudioBusSpec(
                    id: "no-music",
                    label: "System No Music",
                    kind: .processTapExclude(bundleIDs: ["com.spotify.client", "com.apple.Music"]),
                    gainDB: -3.0
                ),
                AudioBusSpec(id: "mic", label: "Shure Mic", kind: .microphone(deviceUniqueID: "mic-1")),
            ],
            filters: [
                VideoFilterSpec(id: "f1", label: "Rounded", kind: .roundedShadow(cornerRadius: 16, padding: 20)),
                VideoFilterSpec(id: "f2", label: "Custom", kind: .customMetalShader(shaderName: "crt_scan", intensity: 0.75)),
            ],
            fpsOverride: 60
        )

        let cfg = CambroConfig(general: GeneralSettings(), post: PostProcessingSettings(), scenes: [richScene])
        let header = "# Custom user header comment\n# Keep me intact\n"
        let encoded = CambroTOMLCodec.encode(cfg, existingText: header)
        #expect(encoded.contains("# Custom user header comment"))
        #expect(encoded.contains("# Keep me intact"))

        let decoded = try CambroTOMLCodec.parse(encoded)
        #expect(decoded.scenes.count == 1)
        let roundTripped = decoded.scenes[0]
        #expect(roundTripped.id == "obs-studio")
        #expect(roundTripped.fpsOverride == 60)
        #expect(roundTripped.codecOverride == nil)
        #expect(roundTripped.videoSources.count == 2)
        #expect(roundTripped.videoSources[1].layoutFrame == .bottomRightPiP)
        #expect(roundTripped.videoSources[1].cornerRadiusPoints == 24)
        #expect(roundTripped.audioBuses.count == 2)
        #expect(roundTripped.audioBuses[0].kind == .processTapExclude(bundleIDs: ["com.spotify.client", "com.apple.Music"]))
        #expect(abs(roundTripped.audioBuses[0].gainDB - (-3.0)) < 0.01)
        #expect(roundTripped.filters.count == 2)
    }

    @Test(
        "MetalCompositor composites multi-layer PiP and executes NodeRegistry Swift VideoFilterNode",
        .enabled(if: isMetalAccessibleInCurrentEnvironment(), "Requires IOKit Metal GPU access outside Seatbelt sandbox")
    )
    func multiLayerMetalCompositorAndNodeRegistry() async throws {
        let compositor = try MetalCompositor()
        let base = try compositor.makeIOSurfacePixelBuffer(width: 64, height: 64)
        let pip = try compositor.makeIOSurfacePixelBuffer(width: 32, height: 32)

        func fillBGRA(_ pb: CVPixelBuffer, b: UInt8, g: UInt8, r: UInt8) {
            CVPixelBufferLockBaseAddress(pb, [])
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }
            guard let ptr = CVPixelBufferGetBaseAddress(pb) else { return }
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            for y in 0..<h {
                let row = ptr.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self)
                for x in 0..<w {
                    row[x * 4 + 0] = b
                    row[x * 4 + 1] = g
                    row[x * 4 + 2] = r
                    row[x * 4 + 3] = 255
                }
            }
        }

        fillBGRA(base, b: 220, g: 20, r: 10) // Blue base
        fillBGRA(pip, b: 10, g: 20, r: 230)  // Red PiP

        let tintNode = try TintSwiftFilterNode(device: compositor.device)
        await NodeRegistry.shared.registerFilter(tintNode)
        let registered = await NodeRegistry.shared.snapshotFilters()

        let out = try compositor.compositeScene(
            canvasWidth: 64,
            canvasHeight: 64,
            layers: [
                CompositorLayer(pixelBuffer: base, layoutFrame: .fullCanvas, zIndex: 0),
                CompositorLayer(pixelBuffer: pip, layoutFrame: .bottomRightPiP, zIndex: 10, cornerRadiusPoints: 2),
            ],
            filters: [
                VideoFilterSpec(id: "t1", label: "Tint", kind: .customMetalShader(shaderName: tintNode.id, intensity: 1.0))
            ],
            registeredNodes: registered
        )

        CVPixelBufferLockBaseAddress(out, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
        let outPtr = try #require(CVPixelBufferGetBaseAddress(out)).assumingMemoryBound(to: UInt8.self)
        let bpr = CVPixelBufferGetBytesPerRow(out)

        // Top-left (4, 4) should be Blue base + green=255 from Swift VideoFilterNode
        let tl = outPtr.advanced(by: 4 * bpr + 4 * 4)
        #expect(tl[0] > 200)
        #expect(tl[1] > 250)
        #expect(tl[2] < 30)

        // Bottom-right inside PiP (54, 54) should be Red PiP + green=255 from Swift VideoFilterNode
        let br = outPtr.advanced(by: 54 * bpr + 54 * 4)
        #expect(br[0] < 30)
        #expect(br[1] > 250)
        #expect(br[2] > 200)
    }

    @Test(
        "CompositedAssetWriter muxes multi-track video and 2 discrete audio stems cleanly",
        .enabled(if: isMetalAccessibleInCurrentEnvironment(), "Requires VideoToolbox / IOKit media encoder access outside Seatbelt sandbox")
    )
    func compositedAssetWriterMultiTrackMuxing() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cambro-mux-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let outURL = tmpDir.appendingPathComponent("multi_stem.mov")
        let writer = try CompositedAssetWriter(
            outputURL: outURL,
            width: 128,
            height: 72,
            codec: .h264,
            container: .mov,
            audioTrackCount: 2
        )

        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        let rc = CVPixelBufferCreate(kCFAllocatorDefault, 128, 72, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        #expect(rc == kCVReturnSuccess)
        let pixelBuffer = try #require(pb)
        let roPixelBuffer = CVReadOnlyPixelBuffer(unsafeBuffer: pixelBuffer)

        for i in 0..<10 {
            let pts = CMTime(value: CMTimeValue(i), timescale: 30)
            try await writer.appendReadOnlyVideoAsync(roPixelBuffer, presentationTime: pts)

            let silenceStereo = [Float](repeating: 0.01, count: 1600 * 2)
            if let stem0 = PCMReadySampleBufferBuilder.makeInterleavedFloat32Stereo(frames: silenceStereo, sampleRate: 48_000, pts: pts) {
                try await writer.appendAudioAsync(stem0, trackIndex: 0)
            }
            if let stem1 = PCMReadySampleBufferBuilder.makeInterleavedFloat32Stereo(frames: silenceStereo, sampleRate: 48_000, pts: pts) {
                try await writer.appendAudioAsync(stem1, trackIndex: 1)
            }
        }

        let summary = try await writer.finalize()
        #expect(summary.frameCount == 10)
        #expect(summary.byteSize > 0)

        let asset = AVURLAsset(url: outURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(videoTracks.count == 1)
        #expect(audioTracks.count == 2)
    }

    @Test("HeylookSummaryHook discovers chat model, omits max_tokens, sends X-Request-ID, and writes .summary.md")
    func heylookSummaryHookContract() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cambro-heylook-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let mediaURL = tmpDir.appendingPathComponent("bug-demo.mp4")
        let rec = RecordingRecord(
            id: "hl-1",
            title: "bug-demo",
            sceneID: "quick-display",
            gear: .directRecordingOutput,
            mediaPath: mediaURL.path,
            durationSeconds: 18.0,
            byteSize: 2048,
            width: 1920,
            height: 1080,
            audioTrackCount: 2,
            markers: ["Auth redirect fails with 500"]
        )

        var cfg = CambroConfig()
        cfg.post.heylookEndpoint = "http://localhost:8000"

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [MockHeylookURLProtocol.self]
        let mockSession = URLSession(configuration: sessionCfg)

        MockHeylookURLProtocol.capturedMessagesBody = nil
        MockHeylookURLProtocol.capturedRequestID = nil

        let hook = HeylookSummaryHook(urlSession: mockSession)
        _ = try await hook.process(record: rec, config: cfg)

        let body = try #require(MockHeylookURLProtocol.capturedMessagesBody)
        #expect((body["model"] as? String) == "qwen-local-chat")
        #expect(body["max_tokens"] == nil)
        #expect((MockHeylookURLProtocol.capturedRequestID?.isEmpty == false))

        let summaryURL = HeylookSummaryHook.summaryURL(for: mediaURL)
        let written = try String(contentsOf: summaryURL, encoding: .utf8)
        #expect(written.contains("Reproduced auth redirect bug."))
    }

    @Test("AudioPCMNormalizer handles planar stereo 44.1kHz resampling, gain clamping, and interleaved Int16")
    func planarAndResampledAudioNormalization() throws {
        // 1) Planar Float32 stereo @ 44.1 kHz (441 frames -> resampled to 480 frames @ 48 kHz) with 2x gain
        var left = [Float](repeating: 0.25, count: 441)
        var right = [Float](repeating: -0.50, count: 441)

        let planarASBD = AudioStreamBasicDescription(
            mSampleRate: 44_100,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        let ablMem = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(ablMem.unsafeMutablePointer) }

        let packet: NormalizedAudioPacket? = left.withUnsafeMutableBytes { lRaw in
            right.withUnsafeMutableBytes { rRaw in
                ablMem[0] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(lRaw.count),
                    mData: lRaw.baseAddress
                )
                ablMem[1] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(rRaw.count),
                    mData: rRaw.baseAddress
                )
                return AudioPCMNormalizer.extractInterleavedFloat32Stereo(
                    from: ablMem,
                    asbd: planarASBD,
                    frameCountHint: 441,
                    pts: .zero,
                    targetSampleRate: 48_000,
                    linearGain: 2.0
                )
            }
        }

        let normalized = try #require(packet)
        #expect(normalized.frameCount == 480)
        #expect(normalized.interleavedStereoFloat32.count == 960)
        #expect(abs(normalized.interleavedStereoFloat32[0] - 0.50) < 0.005)
        #expect(abs(normalized.interleavedStereoFloat32[1] - (-1.0)) < 0.005)
        #expect(normalized.rmsDBFS > -10.0)

        // 2) Interleaved signed Int16 mono @ 48 kHz -> stereo Float32
        var monoInt16 = [Int16](repeating: 16_384, count: 128) // +0.5
        let int16ASBD = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        let monoABL = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(monoABL.unsafeMutablePointer) }

        let monoPacket: NormalizedAudioPacket? = monoInt16.withUnsafeMutableBytes { raw in
            monoABL[0] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(raw.count),
                mData: raw.baseAddress
            )
            return AudioPCMNormalizer.extractInterleavedFloat32Stereo(
                from: monoABL,
                asbd: int16ASBD,
                frameCountHint: 128,
                pts: .zero,
                targetSampleRate: 48_000,
                linearGain: 1.0
            )
        }
        let monoNorm = try #require(monoPacket)
        #expect(monoNorm.frameCount == 128)
        #expect(abs(monoNorm.interleavedStereoFloat32[0] - 0.5) < 0.005)
        #expect(abs(monoNorm.interleavedStereoFloat32[1] - 0.5) < 0.005)
    }

    @Test("Gear2AudioMasterMixer sums dual active sources and never stalls on silent process taps")
    func gear2MasterAudioMixerSummingAndSilentHoldoff() throws {
        let mixer = Gear2AudioMasterMixer(
            sourceCount: 2,
            sampleRate: 48_000,
            holdoffSeconds: 0.05,
            packetFrames: 1024
        )
        let src0Samples = [Float](repeating: 0.25, count: 1024 * 2)
        let src1Samples = [Float](repeating: 0.50, count: 1024 * 2)

        // First source arrives within holdoff: waits briefly for peer source 1.
        let beforePeer = mixer.ingest(
            sourceIndex: 0,
            stereoSamples: src0Samples,
            frameCount: 1024,
            pts: .zero,
            nowUptime: 1.00
        )
        #expect(beforePeer.isEmpty)

        // Peer source 1 arrives 10ms later: emits 1 summed packet (0.25 + 0.50 = 0.75).
        let afterPeer = mixer.ingest(
            sourceIndex: 1,
            stereoSamples: src1Samples,
            frameCount: 1024,
            pts: .zero,
            nowUptime: 1.01
        )
        #expect(afterPeer.count == 1)
        let summedPacket = try #require(
            afterPeer[0].withUnsafeSampleBuffer { AudioPCMNormalizer.extractInterleavedFloat32Stereo(from: $0) }
        )
        #expect(summedPacket.frameCount == 1024)
        #expect(abs(summedPacket.interleavedStereoFloat32[0] - 0.75) < 0.005)

        // Source 1 goes silent for > 0.05s: source 0 emits immediately without stalling.
        let soloSamples = [Float](repeating: 0.40, count: 1024 * 2)
        let afterHoldoff = mixer.ingest(
            sourceIndex: 0,
            stereoSamples: soloSamples,
            frameCount: 1024,
            pts: CMTime(value: 1024, timescale: 48_000),
            nowUptime: 1.20
        )
        #expect(afterHoldoff.count == 1)
        let soloPacket = try #require(
            afterHoldoff[0].withUnsafeSampleBuffer { AudioPCMNormalizer.extractInterleavedFloat32Stereo(from: $0) }
        )
        #expect(abs(soloPacket.interleavedStereoFloat32[0] - 0.40) < 0.005)

        // Trailing partial buffer flushes cleanly on stop().
        let tail = [Float](repeating: 0.20, count: 256 * 2)
        _ = mixer.ingest(
            sourceIndex: 0,
            stereoSamples: tail,
            frameCount: 256,
            pts: CMTime(value: 2048, timescale: 48_000),
            nowUptime: 1.25
        )
        let flushed = mixer.flushRemaining()
        #expect(flushed.count == 1)
        let flushedPacket = try #require(
            flushed[0].withUnsafeSampleBuffer { AudioPCMNormalizer.extractInterleavedFloat32Stereo(from: $0) }
        )
        #expect(flushedPacket.frameCount == 256)
    }

    @Test("PiP presets match bottomRightPiP and GeneralSettings.countdown_seconds round-trips in TOML")
    func pipPresetsAndCountdownTOMLRoundTrip() throws {
        #expect(NormalizedRect.pipRect(corner: .bottomRight, size: .medium) == .bottomRightPiP)

        for corner in PiPCornerPreset.allCases {
            for size in PiPSizePreset.allCases {
                let rect = NormalizedRect.pipRect(corner: corner, size: size)
                let inferred = NormalizedRect.inferPiPPreset(from: rect)
                #expect(inferred.corner == corner)
                #expect(inferred.size == size)
            }
        }

        var cfg = CambroConfig()
        cfg.general.countdownSeconds = 3
        let encoded = CambroTOMLCodec.encode(cfg)
        #expect(encoded.contains("countdown_seconds = 3"))
        let decoded = try CambroTOMLCodec.parse(encoded)
        #expect(decoded.general.countdownSeconds == 3)
    }

    @Test("cambro.example.toml parses cleanly and routes expected gears")
    func exampleTOMLConfigContract() throws {
        let exampleURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("cambro.example.toml")
        let rawText = try String(contentsOf: exampleURL, encoding: .utf8)
        let parsed = try CambroTOMLCodec.parse(rawText)

        #expect(parsed.scenes.count == 3)
        #expect(parsed.general.countdownSeconds == 0)

        let quick = parsed.scene(id: "quick-display").applyingCascade(from: parsed.general)
        #expect(SceneGearRouter.evaluate(quick).gear == .directRecordingOutput)

        let clean = parsed.scene(id: "clean-demo").applyingCascade(from: parsed.general)
        #expect(SceneGearRouter.evaluate(clean).gear == .directRecordingOutput)
        #expect(clean.separateAudioTracks == false)

        let pip = parsed.scene(id: "pip-studio").applyingCascade(from: parsed.general)
        #expect(SceneGearRouter.evaluate(pip).gear == .metalCompositor)
        #expect(pip.videoSources.count == 2)
        #expect(pip.audioBuses.contains {
            if case .processTapExclude(let ids) = $0.kind {
                return ids.contains("com.spotify.client")
            }
            return false
        })
    }
}
