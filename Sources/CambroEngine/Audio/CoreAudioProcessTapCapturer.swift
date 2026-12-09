import CoreMedia
import Foundation

#if os(macOS)
import CoreAudio
#endif

/// Cross-platform CoreMedia helper for constructing concurrency-safe `CMReadySampleBuffer` audio buffers.
public enum PCMReadySampleBufferBuilder {
    public static func makePCMReadySampleBuffer(
        asbd: inout AudioStreamBasicDescription,
        interleavedData: Data,
        frameCount: CMItemCount,
        pts: CMTime
    ) -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? {
        guard frameCount > 0, !interleavedData.isEmpty else { return nil }
        var fmtDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &fmtDesc
        ) == noErr, let fmtDesc else { return nil }

        var blockBuf: CMBlockBuffer?
        let byteCount = interleavedData.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuf
        ) == kCMBlockBufferNoErr, let blockBuf else { return nil }

        let copyRC = interleavedData.withUnsafeBytes { rawPtr -> OSStatus in
            guard let base = rawPtr.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuf,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyRC == kCMBlockBufferNoErr else { return nil }

        var sbuf: CMSampleBuffer?
        let createRC = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuf,
            formatDescription: fmtDesc,
            sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sbuf
        )
        guard createRC == noErr, let sbuf else { return nil }
        return CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: sbuf)
    }

    public static func makeInterleavedFloat32Stereo(
        frames: [Float],
        sampleRate: Double = 48_000,
        pts: CMTime
    ) -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? {
        guard frames.count >= 2, frames.count % 2 == 0 else { return nil }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let data = frames.withUnsafeBufferPointer { Data(buffer: $0) }
        return makePCMReadySampleBuffer(
            asbd: &asbd,
            interleavedData: data,
            frameCount: frames.count / 2,
            pts: pts
        )
    }

    public static func computeFloat32RMSDBFS(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return -96.0 }
        var sumSq: Double = 0
        for s in samples {
            let v = Double(s)
            sumSq += v * v
        }
        let rms = sqrt(sumSq / Double(samples.count))
        return Float(max(-96.0, 20.0 * log10(max(rms, 1e-6))))
    }
}

#if os(macOS)
public enum CoreAudioProcessTapError: LocalizedError, Sendable {
    case tapCreationFailed(String)
    case aggregateDeviceFailed(String)
    case ioProcRegistrationFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .tapCreationFailed(let detail):
            return "CoreAudio CATapDescription creation failed: \(detail)"
        case .aggregateDeviceFailed(let detail):
            return "CoreAudio aggregate tap device failed: \(detail)"
        case .ioProcRegistrationFailed(let status):
            return "AudioDeviceCreateIOProcIDWithBlock failed with OSStatus \(status)."
        }
    }
}

/// Native macOS 26/27 zero-driver per-application CoreAudio process tap (`CATapDescription` + private `AudioHardwareAggregateDevice`).
public final class CoreAudioProcessTapCapturer: AudioSourceNode, @unchecked Sendable {
    public typealias SampleCallback = @Sendable (CMReadySampleBuffer<CMSampleBuffer.DynamicContent>, Float) -> Void
    public typealias NormalizedPacketCallback = @Sendable (NormalizedAudioPacket) -> Void

    public let id: String
    public let label: String
    public let bundleIDs: [String]
    public let isExclusive: Bool
    public let gainDB: Double
    private let onAudioSample: SampleCallback
    private let onNormalizedPacket: NormalizedPacketCallback?

    private let lock = NSLock()
    private let ioQueue: DispatchQueue
    private var tap: AudioHardwareTap?
    private var aggregateDevice: AudioHardwareAggregateDevice?
    private var ioProcID: AudioDeviceIOProcID?

    public init(
        id: String,
        label: String,
        bundleIDs: [String],
        isExclusive: Bool,
        gainDB: Double = 0.0,
        onAudioSample: @escaping SampleCallback,
        onNormalizedPacket: NormalizedPacketCallback? = nil
    ) {
        self.id = id
        self.label = label
        self.bundleIDs = bundleIDs
        self.isExclusive = isExclusive
        self.gainDB = gainDB
        self.onAudioSample = onAudioSample
        self.onNormalizedPacket = onNormalizedPacket
        self.ioQueue = DispatchQueue(label: "com.cambro.coreaudio.tap.\(id)", qos: .userInteractive)
    }

    public func start() async throws {
        try startSync()
    }

    public func startSync() throws {
        let tapDesc: CATapDescription
        if isExclusive {
            tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        } else {
            tapDesc = CATapDescription(stereoMixdownOfProcesses: [])
        }
        tapDesc.name = "Cambro-\(id)"
        tapDesc.bundleIDs = bundleIDs
        tapDesc.isExclusive = isExclusive
        tapDesc.isPrivate = true
        tapDesc.isProcessRestoreEnabled = true
        tapDesc.muteBehavior = .unmuted

        guard let createdTap = try AudioHardwareSystem.shared.makeProcessTap(description: tapDesc) else {
            throw CoreAudioProcessTapError.tapCreationFailed("makeProcessTap returned nil for '\(label)'.")
        }

        let tapUID: String
        let tapFormat: AudioStreamBasicDescription
        do {
            tapUID = try createdTap.uid
            tapFormat = try createdTap.format
        } catch {
            try? AudioHardwareSystem.shared.destroyProcessTap(createdTap)
            throw CoreAudioProcessTapError.tapCreationFailed(error.localizedDescription)
        }

        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "CambroTap-\(id)",
            kAudioAggregateDeviceUIDKey: "com.cambro.tap.\(UUID().uuidString.lowercased())",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]

        guard let createdAgg = try AudioHardwareSystem.shared.makeAggregateDevice(description: aggDesc) else {
            try? AudioHardwareSystem.shared.destroyProcessTap(createdTap)
            throw CoreAudioProcessTapError.aggregateDeviceFailed("makeAggregateDevice returned nil.")
        }

        let linearGain = Float(pow(10.0, gainDB / 20.0))
        let callback = onAudioSample
        let packetCallback = onNormalizedPacket
        let capturedFormat = tapFormat
        var procID: AudioDeviceIOProcID?

        let rc = AudioDeviceCreateIOProcIDWithBlock(&procID, createdAgg.id, ioQueue) { _, inInputData, inInputTime, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            let hostTime = inInputTime.pointee.mHostTime
            let pts = hostTime > 0
                ? CMClock.convertSystemUnitsToHostTime(hostTime)
                : CMClockGetTime(CMClock.hostTimeClock)

            guard let packet = AudioPCMNormalizer.extractInterleavedFloat32Stereo(
                from: abl,
                asbd: capturedFormat,
                frameCountHint: nil,
                pts: pts,
                targetSampleRate: 48_000,
                linearGain: linearGain
            ) else {
                return
            }

            packetCallback?(packet)
            if let readyBuf = packet.makeReadySampleBuffer() {
                callback(readyBuf, packet.rmsDBFS)
            }
        }

        guard rc == noErr, let validProcID = procID else {
            try? AudioHardwareSystem.shared.destroyAggregateDevice(createdAgg)
            try? AudioHardwareSystem.shared.destroyProcessTap(createdTap)
            throw CoreAudioProcessTapError.ioProcRegistrationFailed(rc)
        }

        do {
            try createdAgg.start(IOProcID: validProcID)
        } catch {
            _ = AudioDeviceDestroyIOProcID(createdAgg.id, validProcID)
            try? AudioHardwareSystem.shared.destroyAggregateDevice(createdAgg)
            try? AudioHardwareSystem.shared.destroyProcessTap(createdTap)
            throw error
        }

        lock.withLock {
            self.tap = createdTap
            self.aggregateDevice = createdAgg
            self.ioProcID = validProcID
        }
    }

    public func stop() async {
        stopSync()
    }

    public func stopSync() {
        let state = lock.withLock { () -> (AudioHardwareAggregateDevice?, AudioDeviceIOProcID?, AudioHardwareTap?) in
            let s = (aggregateDevice, ioProcID, tap)
            aggregateDevice = nil
            ioProcID = nil
            tap = nil
            return s
        }

        if let agg = state.0 {
            if let pid = state.1 {
                try? agg.stop(IOProcID: pid)
                _ = AudioDeviceDestroyIOProcID(agg.id, pid)
            }
            try? AudioHardwareSystem.shared.destroyAggregateDevice(agg)
        }
        if let tap = state.2 {
            try? AudioHardwareSystem.shared.destroyProcessTap(tap)
        }
    }
}
#endif
