import AVFoundation
import CambroCore
import CoreMedia
import CoreVideo
import Foundation

#if os(macOS)
import CoreAudio
import ScreenCaptureKit
#endif

public enum CompositedWriterError: LocalizedError, Sendable {
    case invalidDimensions
    case writerFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidDimensions:
            return "CompositedAssetWriter requires even pixel dimensions >= 2x2."
        case .writerFailed(let msg):
            return "AVAssetWriter failed: \(msg)"
        }
    }
}

public struct CompositedRecordingSummary: Sendable, Equatable {
    public var durationSeconds: Double
    public var byteSize: Int64
    public var frameCount: Int
    public var width: Int
    public var height: Int
    public var audioTrackCount: Int

    public init(
        durationSeconds: Double,
        byteSize: Int64,
        frameCount: Int,
        width: Int,
        height: Int,
        audioTrackCount: Int
    ) {
        self.durationSeconds = durationSeconds
        self.byteSize = byteSize
        self.frameCount = frameCount
        self.width = width
        self.height = height
        self.audioTrackCount = audioTrackCount
    }
}

/// Cross-platform zero-deprecation macOS/iOS 27 `AVAssetWriter` supporting HEVC, H.264, ProRes 422/4444,
/// and multiple isolated audio tracks via `PixelBufferReceiver` and `SampleBufferReceiver`.
public final class CompositedAssetWriter: @unchecked Sendable {
    private let lock = NSLock()
    public let outputURL: URL
    public let width: Int
    public let height: Int
    public let audioTrackCount: Int

    private let writer: AVAssetWriter
    private let videoReceiver: AVAssetWriterInput.PixelBufferReceiver
    private let audioReceivers: [AVAssetWriterInput.SampleBufferReceiver]

    private var sessionStarted = false
    private var firstPTS: CMTime = .invalid
    private var lastPTS: CMTime = .invalid
    private var writtenFrames: Int = 0
    private var isFinalized = false

    public init(
        outputURL: URL,
        width: Int,
        height: Int,
        codec: VideoCodecKind,
        container: VideoContainerFormat,
        audioTrackCount: Int
    ) throws {
        let evenW = max(2, width & ~1)
        let evenH = max(2, height & ~1)
        guard evenW >= 2, evenH >= 2 else {
            throw CompositedWriterError.invalidDimensions
        }

        self.outputURL = outputURL
        self.width = evenW
        self.height = evenH
        self.audioTrackCount = max(0, audioTrackCount)

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let fileType: AVFileType = (container == .mov || codec.requiresCustomAssetWriter) ? .mov : .mp4
        let avWriter = try AVAssetWriter(outputURL: outputURL, fileType: fileType)

        let avCodec: AVVideoCodecType
        switch codec {
        case .hevc: avCodec = .hevc
        case .h264: avCodec = .h264
        case .proRes422: avCodec = .proRes422
        case .proRes4444: avCodec = .proRes4444
        }

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: avCodec,
            AVVideoWidthKey: evenW,
            AVVideoHeightKey: evenH,
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        let pxReceiver = avWriter.inputPixelBufferReceiver(for: videoInput, pixelBufferAttributes: nil)

        var aReceivers: [AVAssetWriterInput.SampleBufferReceiver] = []
        if self.audioTrackCount > 0 {
            let audioSettings: [String: Any]
            if codec.requiresCustomAssetWriter {
                audioSettings = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ]
            } else {
                audioSettings = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 192_000,
                ]
            }
            for _ in 0..<self.audioTrackCount {
                let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                aReceivers.append(avWriter.inputReceiver(for: aInput))
            }
        }

        try avWriter.start()

        self.writer = avWriter
        self.videoReceiver = pxReceiver
        self.audioReceivers = aReceivers
    }

    @discardableResult
    public func appendVideo(_ pixelBuffer: sending CVPixelBuffer, presentationTime pts: CMTime) throws -> Bool {
        let roBuffer = CVReadOnlyPixelBuffer(unsafeBuffer: pixelBuffer)
        return try appendReadOnlyVideo(roBuffer, presentationTime: pts)
    }

    @discardableResult
    public func appendReadOnlyVideo(_ pixelBuffer: CVReadOnlyPixelBuffer, presentationTime pts: CMTime) throws -> Bool {
        try lock.withLock {
            guard !isFinalized else { return false }
            if !sessionStarted {
                writer.startSession(atSourceTime: pts)
                sessionStarted = true
                firstPTS = pts
            }
            let accepted = try videoReceiver.appendImmediately(pixelBuffer, with: pts)
            if accepted {
                writtenFrames += 1
                lastPTS = pts
            }
            return accepted
        }
    }

    @discardableResult
    public func appendAudio(
        _ sampleBuffer: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>,
        trackIndex: Int
    ) throws -> Bool {
        try lock.withLock {
            guard !isFinalized, sessionStarted, audioReceivers.indices.contains(trackIndex) else {
                return false
            }
            return try audioReceivers[trackIndex].appendImmediately(sampleBuffer)
        }
    }

    public func appendReadOnlyVideoAsync(_ pixelBuffer: CVReadOnlyPixelBuffer, presentationTime pts: CMTime) async throws {
        let shouldAppend = lock.withLock { () -> Bool in
            guard !isFinalized else { return false }
            if !sessionStarted {
                writer.startSession(atSourceTime: pts)
                sessionStarted = true
                firstPTS = pts
            }
            return true
        }
        guard shouldAppend else { return }
        try await videoReceiver.append(pixelBuffer, with: pts)
        lock.withLock {
            writtenFrames += 1
            lastPTS = pts
        }
    }

    public func appendAudioAsync(
        _ sampleBuffer: CMReadySampleBuffer<CMSampleBuffer.DynamicContent>,
        trackIndex: Int
    ) async throws {
        let receiver: AVAssetWriterInput.SampleBufferReceiver? = lock.withLock {
            guard !isFinalized, sessionStarted, audioReceivers.indices.contains(trackIndex) else {
                return nil
            }
            return audioReceivers[trackIndex]
        }
        guard let receiver else { return }
        try await receiver.append(sampleBuffer)
    }

    public func currentElapsedSeconds() -> Double {
        lock.withLock {
            guard firstPTS.isValid, lastPTS.isValid else { return 0 }
            let delta = CMTimeGetSeconds(CMTimeSubtract(lastPTS, firstPTS))
            return delta.isFinite ? max(0, delta) : 0
        }
    }

    public func currentByteSize() -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: outputURL.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    public func finalize() async throws -> CompositedRecordingSummary {
        let snapshot: (Bool, Double, Int) = lock.withLock {
            if isFinalized {
                let dur = (firstPTS.isValid && lastPTS.isValid)
                    ? max(0, CMTimeGetSeconds(CMTimeSubtract(lastPTS, firstPTS)))
                    : 0
                return (true, dur, writtenFrames)
            }
            isFinalized = true
            videoReceiver.finish()
            for r in audioReceivers {
                r.finish()
            }
            let dur = (firstPTS.isValid && lastPTS.isValid)
                ? max(0, CMTimeGetSeconds(CMTimeSubtract(lastPTS, firstPTS)))
                : 0
            return (false, dur, writtenFrames)
        }

        if !snapshot.0 {
            await writer.finishWriting()
            if writer.status == .failed {
                throw CompositedWriterError.writerFailed(writer.error?.localizedDescription ?? "Unknown writer error")
            }
        }

        let finalBytes = currentByteSize()
        return CompositedRecordingSummary(
            durationSeconds: max(0.01, snapshot.1),
            byteSize: finalBytes,
            frameCount: snapshot.2,
            width: width,
            height: height,
            audioTrackCount: audioTrackCount
        )
    }
}

#if os(macOS)
private final class CameraLayerCapturer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let spec: VideoSourceSpec
    private let session = AVCaptureSession()
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var latestFrame: CVReadOnlyPixelBuffer?

    init(spec: VideoSourceSpec) throws {
        self.spec = spec
        self.queue = DispatchQueue(label: "com.cambro.camera.\(spec.id)", qos: .userInteractive)
        super.init()

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.continuityCamera, .builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        let device: AVCaptureDevice?
        if case .camera(let explicitID) = spec.kind, let explicitID, !explicitID.isEmpty {
            device = discovery.devices.first(where: { $0.uniqueID == explicitID }) ?? discovery.devices.first
        } else {
            device = discovery.devices.first
        }

        guard let camDevice = device else {
            throw CaptureEngineError.streamFailed("Camera source '\(spec.label)' requested, but no camera device is available.")
        }

        let input = try AVCaptureDeviceInput(device: camDevice)
        guard session.canAddInput(input) else {
            throw CaptureEngineError.streamFailed("Cannot attach camera input '\(camDevice.localizedName)'.")
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else {
            throw CaptureEngineError.streamFailed("Cannot attach camera video output.")
        }
        session.addOutput(output)
    }

    func start() {
        session.startRunning()
    }

    func stop() {
        session.stopRunning()
        lock.withLock { latestFrame = nil }
    }

    func snapshotLatestFrame() -> CVReadOnlyPixelBuffer? {
        lock.withLock { latestFrame }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let rawPx = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        nonisolated(unsafe) let px = rawPx
        let ro = CVReadOnlyPixelBuffer(unsafeBuffer: px)
        lock.withLock {
            latestFrame = ro
        }
    }
}

private final class Gear2StreamOutputReceiver: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let compositor: MetalCompositor
    private let assetWriter: CompositedAssetWriter
    private let scene: SceneSpec
    private let canvasWidth: Int
    private let canvasHeight: Int
    private let cameraCapturers: [CameraLayerCapturer]
    private let registeredNodes: [String: any VideoFilterNode]
    private let systemAudioTrackIndex: Int?
    private let micAudioTrackIndex: Int?
    private let eventWriter: EventTrackWriter?
    private let onAudioPeakDB: @Sendable (Double) -> Void

    private let lock = NSLock()
    private var lastPeakEventUptime: TimeInterval = 0

    init(
        compositor: MetalCompositor,
        assetWriter: CompositedAssetWriter,
        scene: SceneSpec,
        canvasWidth: Int,
        canvasHeight: Int,
        cameraCapturers: [CameraLayerCapturer],
        registeredNodes: [String: any VideoFilterNode],
        systemAudioTrackIndex: Int?,
        micAudioTrackIndex: Int?,
        eventWriter: EventTrackWriter?,
        onAudioPeakDB: @escaping @Sendable (Double) -> Void
    ) {
        self.compositor = compositor
        self.assetWriter = assetWriter
        self.scene = scene
        self.canvasWidth = canvasWidth
        self.canvasHeight = canvasHeight
        self.cameraCapturers = cameraCapturers
        self.registeredNodes = registeredNodes
        self.systemAudioTrackIndex = systemAudioTrackIndex
        self.micAudioTrackIndex = micAudioTrackIndex
        self.eventWriter = eventWriter
        self.onAudioPeakDB = onAudioPeakDB
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        switch type {
        case .screen:
            handleScreenSample(sampleBuffer)
        case .audio:
            if let idx = systemAudioTrackIndex {
                handleAudioSample(sampleBuffer, trackIndex: idx)
            }
        case .microphone:
            if let idx = micAudioTrackIndex {
                handleAudioSample(sampleBuffer, trackIndex: idx)
            }
        @unknown default:
            break
        }
    }

    private func handleScreenSample(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let first = attachments.first,
           let statusRaw = first[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete && status != .started {
            return
        }
        guard let screenBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid else { return }

        let primarySpec = scene.videoSources.first(where: { $0.isEnabled && $0.kind.isDirectScreenCaptureCompatible })
        var layers: [CompositorLayer] = [
            CompositorLayer(
                pixelBuffer: screenBuffer,
                layoutFrame: primarySpec?.layoutFrame ?? .fullCanvas,
                zIndex: primarySpec?.zIndex ?? 0,
                cornerRadiusPoints: primarySpec?.cornerRadiusPoints ?? 0
            )
        ]

        var cameraHolders: [CVReadOnlyPixelBuffer] = []
        for cam in cameraCapturers {
            if let roCam = cam.snapshotLatestFrame() {
                cameraHolders.append(roCam)
                roCam.withUnsafeBuffer { rawCamPx in
                    layers.append(
                        CompositorLayer(
                            pixelBuffer: rawCamPx,
                            layoutFrame: cam.spec.layoutFrame,
                            zIndex: cam.spec.zIndex,
                            cornerRadiusPoints: cam.spec.cornerRadiusPoints
                        )
                    )
                }
            }
        }

        do {
            let composited = try compositor.compositeScene(
                canvasWidth: canvasWidth,
                canvasHeight: canvasHeight,
                layers: layers,
                filters: scene.filters,
                registeredNodes: registeredNodes,
                timestampSeconds: CMTimeGetSeconds(pts)
            )
            _ = try assetWriter.appendVideo(composited, presentationTime: pts)
        } catch {
            // Frame dropped truthfully if Metal or writer backpressures.
        }
        _ = cameraHolders
    }

    private func handleAudioSample(_ sampleBuffer: CMSampleBuffer, trackIndex: Int) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }
        let db = estimateAudioDBFS(sampleBuffer)
        onAudioPeakDB(db)
        maybeRecordAudioPeakEvent(db: db)
        nonisolated(unsafe) let sbuf = sampleBuffer
        let ready = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: sbuf)
        _ = try? assetWriter.appendAudio(ready, trackIndex: trackIndex)
    }

    private func estimateAudioDBFS(_ sampleBuffer: CMSampleBuffer) -> Double {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return -96.0 }
        var length = 0
        var ptr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &length,
            dataPointerOut: &ptr
        ) == kCMBlockBufferNoErr, let ptr, length >= MemoryLayout<Float>.size else {
            return -96.0
        }
        let floatCount = min(length / MemoryLayout<Float>.size, 1024)
        let floatPtr = UnsafeRawPointer(ptr).assumingMemoryBound(to: Float.self)
        let db = PCMReadySampleBufferBuilder.computeFloat32RMSDBFS(
            UnsafeBufferPointer(start: floatPtr, count: floatCount)
        )
        return Double(db)
    }

    private func maybeRecordAudioPeakEvent(db: Double) {
        guard let eventWriter else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let shouldEmit = lock.withLock { () -> Bool in
            guard now - lastPeakEventUptime >= 0.5 else { return false }
            lastPeakEventUptime = now
            return true
        }
        guard shouldEmit else { return }
        Task {
            try? await eventWriter.append(
                kind: .audioPeak,
                metadata: ["dbfs": String(format: "%.1f", db)]
            )
        }
    }
}

/// Full live Gear 2 capture session: `SCStreamOutput` + Continuity/Mac Camera PiP + `CoreAudio` `CATapDescription` stems
/// composited zero-copy on `MetalCompositor` and muxed through `CompositedAssetWriter`.
final class LiveGear2Session: @unchecked Sendable {
    let scene: SceneSpec
    let outputURL: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let audioTrackCount: Int
    let startedAtDate: Date

    private let stream: SCStream
    private let assetWriter: CompositedAssetWriter
    private let outputReceiver: Gear2StreamOutputReceiver
    private let cameraCapturers: [CameraLayerCapturer]
    private let processTapCapturers: [CoreAudioProcessTapCapturer]
    private let peakLock = NSLock()
    private var latestPeakDB: Double = -96.0

    nonisolated(nonsending) init(
        scene: SceneSpec,
        outputURL: URL,
        filter: SCContentFilter,
        streamConfig: SCStreamConfiguration,
        pixelWidth: Int,
        pixelHeight: Int,
        registeredNodes: [String: any VideoFilterNode],
        eventWriter: EventTrackWriter?
    ) async throws {
        // Truthful Runtime: reject unimplemented remote iOS peer sources rather than silently dropping them.
        for src in scene.videoSources where src.isEnabled {
            if case .remoteIOSPeer(let peer) = src.kind {
                throw CaptureEngineError.streamFailed("Remote iOS video source '\(peer)' is not connected.")
            }
        }

        let compositor = try MetalCompositor()

        // Plan audio stems: optional System Audio, optional Mic, plus 1 discrete track per CoreAudio Process Tap.
        var nextTrack = 0
        let sysTrack: Int?
        if scene.capturesSystemAudio {
            sysTrack = nextTrack
            nextTrack += 1
        } else {
            sysTrack = nil
        }

        let micTrack: Int?
        if scene.capturesMicrophone {
            if scene.separateAudioTracks || sysTrack == nil {
                micTrack = nextTrack
                nextTrack += 1
            } else {
                micTrack = sysTrack
            }
        } else {
            micTrack = nil
        }

        let tapBuses = scene.audioBuses.filter { !$0.isMuted && $0.kind.requiresCustomAudioGraph }
        var tapTrackMap: [(AudioBusSpec, Int)] = []
        for bus in tapBuses {
            tapTrackMap.append((bus, nextTrack))
            nextTrack += 1
        }

        let totalTracks = nextTrack
        let writer = try CompositedAssetWriter(
            outputURL: outputURL,
            width: pixelWidth,
            height: pixelHeight,
            codec: scene.codec,
            container: scene.container,
            audioTrackCount: totalTracks
        )

        var camCapturers: [CameraLayerCapturer] = []
        for src in scene.videoSources where src.isEnabled {
            if case .camera = src.kind {
                camCapturers.append(try CameraLayerCapturer(spec: src))
            }
        }

        self.scene = scene
        self.outputURL = outputURL
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.audioTrackCount = totalTracks
        self.startedAtDate = Date()
        self.assetWriter = writer
        self.cameraCapturers = camCapturers

        let peakBox = NSLock()
        let sharedPeakPtr = UnsafeMutablePointer<Double>.allocate(capacity: 1)
        sharedPeakPtr.initialize(to: -96.0)

        // Note: store latestPeakDB via weak self callback after super/init, so we use a small Sendable box.
        final class PeakBox: @unchecked Sendable {
            let lock = NSLock()
            var db: Double = -96.0
            func update(_ v: Double) { lock.withLock { db = v } }
            func read() -> Double { lock.withLock { db } }
        }
        sharedPeakPtr.deinitialize(count: 1)
        sharedPeakPtr.deallocate()
        _ = peakBox

        let peakState = PeakBox()

        let receiver = Gear2StreamOutputReceiver(
            compositor: compositor,
            assetWriter: writer,
            scene: scene,
            canvasWidth: pixelWidth,
            canvasHeight: pixelHeight,
            cameraCapturers: camCapturers,
            registeredNodes: registeredNodes,
            systemAudioTrackIndex: sysTrack,
            micAudioTrackIndex: micTrack,
            eventWriter: eventWriter,
            onAudioPeakDB: { db in
                peakState.update(db)
            }
        )
        self.outputReceiver = receiver

        var taps: [CoreAudioProcessTapCapturer] = []
        for (bus, trackIdx) in tapTrackMap {
            let bundleIDs: [String]
            let isExclusive: Bool
            switch bus.kind {
            case .processTapInclude(let ids):
                bundleIDs = ids
                isExclusive = false
            case .processTapExclude(let ids):
                bundleIDs = ids
                isExclusive = true
            default:
                continue
            }
            let capturer = CoreAudioProcessTapCapturer(
                id: bus.id,
                label: bus.label,
                bundleIDs: bundleIDs,
                isExclusive: isExclusive,
                gainDB: bus.gainDB,
                onAudioSample: { readyBuf, dbFS in
                    peakState.update(Double(dbFS))
                    _ = try? writer.appendAudio(readyBuf, trackIndex: trackIdx)
                }
            )
            taps.append(capturer)
        }
        self.processTapCapturers = taps

        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        let scStream = SCStream(filter: filter, configuration: streamConfig, delegate: receiver)
        let videoQueue = DispatchQueue(label: "com.cambro.gear2.video", qos: .userInteractive)
        let audioQueue = DispatchQueue(label: "com.cambro.gear2.audio", qos: .userInteractive)

        try scStream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: videoQueue)
        if sysTrack != nil {
            try scStream.addStreamOutput(receiver, type: .audio, sampleHandlerQueue: audioQueue)
        }
        if micTrack != nil {
            try scStream.addStreamOutput(receiver, type: .microphone, sampleHandlerQueue: audioQueue)
        }
        self.stream = scStream

        // Start cameras, process taps, and ScreenCaptureKit stream.
        for cam in camCapturers { cam.start() }
        for tap in taps { try await tap.start() }

        do {
            try await scStream.startCapture()
        } catch {
            for cam in camCapturers { cam.stop() }
            for tap in taps { await tap.stop() }
            throw error
        }

        // Link peak box polling into latestPeakDB helper
        self.peakReader = { peakState.read() }
    }

    private var peakReader: (@Sendable () -> Double)?

    func currentPeakDB() -> Double {
        peakReader?() ?? peakLock.withLock { latestPeakDB }
    }

    func currentElapsedSeconds() -> Double {
        let writerDur = assetWriter.currentElapsedSeconds()
        return writerDur > 0 ? writerDur : Date().timeIntervalSince(startedAtDate)
    }

    func currentByteSize() -> Int64 {
        assetWriter.currentByteSize()
    }

    func stop() async throws -> CompositedRecordingSummary {
        try? await stream.stopCapture()
        for cam in cameraCapturers { cam.stop() }
        for tap in processTapCapturers { await tap.stop() }
        return try await assetWriter.finalize()
    }
}
#endif
