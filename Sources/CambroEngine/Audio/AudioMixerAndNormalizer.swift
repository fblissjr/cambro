import CoreMedia
import Foundation

/// Normalized interleaved 32-bit float stereo PCM packet ready for mixing or `AVAssetWriter` ingestion.
public struct NormalizedAudioPacket: Sendable {
    public let interleavedStereoFloat32: [Float]
    public let frameCount: Int
    public let sampleRate: Double
    public let pts: CMTime
    public let rmsDBFS: Float

    public init(
        interleavedStereoFloat32: [Float],
        frameCount: Int,
        sampleRate: Double,
        pts: CMTime,
        rmsDBFS: Float
    ) {
        self.interleavedStereoFloat32 = interleavedStereoFloat32
        self.frameCount = frameCount
        self.sampleRate = sampleRate
        self.pts = pts
        self.rmsDBFS = rmsDBFS
    }

    public func makeReadySampleBuffer() -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>? {
        PCMReadySampleBufferBuilder.makeInterleavedFloat32Stereo(
            frames: interleavedStereoFloat32,
            sampleRate: sampleRate,
            pts: pts
        )
    }
}

/// Converts planar or interleaved Float32 / signed Int16 audio buffers into normalized 48 kHz interleaved Float32 stereo.
public enum AudioPCMNormalizer {
    public static func extractInterleavedFloat32Stereo(
        from sampleBuffer: CMSampleBuffer,
        targetSampleRate: Double = 48_000,
        linearGain: Float = 1.0
    ) -> NormalizedAudioPacket? {
        guard CMSampleBufferIsValid(sampleBuffer),
              let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else {
            return nil
        }

        let asbd = asbdPtr.pointee
        var neededSize = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: nil
        )
        guard (sizeStatus == noErr || sizeStatus == kCMSampleBufferError_BufferHasNoSampleSizes),
              neededSize >= MemoryLayout<AudioBufferList>.size else {
            return nil
        }

        let rawMem = UnsafeMutableRawPointer.allocate(
            byteCount: neededSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawMem.deallocate() }
        let ablPtr = rawMem.bindMemory(to: AudioBufferList.self, capacity: 1)

        var retainedBlock: CMBlockBuffer?
        let fillStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &retainedBlock
        )
        guard fillStatus == noErr else { return nil }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        let abl = UnsafeMutableAudioBufferListPointer(ablPtr)
        let result = extractInterleavedFloat32Stereo(
            from: abl,
            asbd: asbd,
            frameCountHint: numSamples > 0 ? Int(numSamples) : nil,
            pts: pts,
            targetSampleRate: targetSampleRate,
            linearGain: linearGain
        )
        _ = retainedBlock
        return result
    }

    public static func extractInterleavedFloat32Stereo(
        from abl: UnsafeMutableAudioBufferListPointer,
        asbd: AudioStreamBasicDescription,
        frameCountHint: Int? = nil,
        pts: CMTime,
        targetSampleRate: Double = 48_000,
        linearGain: Float = 1.0
    ) -> NormalizedAudioPacket? {
        guard !abl.isEmpty else { return nil }

        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt16 = !isFloat
            && (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
            && asbd.mBitsPerChannel == 16

        guard isFloat || isSignedInt16 else { return nil }

        let sampleByteSize = isFloat ? MemoryLayout<Float>.size : MemoryLayout<Int16>.size
        var stereoSource: [Float] = []
        let sourceFrameCount: Int

        if isNonInterleaved {
            let leftBuf = abl[0]
            guard let leftData = leftBuf.mData, leftBuf.mDataByteSize >= sampleByteSize else { return nil }
            let rightBuf = abl.count > 1 ? abl[1] : leftBuf
            let rightData = rightBuf.mData ?? leftData

            let leftAvail = Int(leftBuf.mDataByteSize) / sampleByteSize
            let rightAvail = Int(rightBuf.mDataByteSize) / sampleByteSize
            var count = min(leftAvail, rightAvail)
            if let hint = frameCountHint, hint > 0 {
                count = min(count, hint)
            }
            guard count > 0 else { return nil }
            sourceFrameCount = count
            stereoSource = [Float](repeating: 0, count: count * 2)

            if isFloat {
                let lPtr = leftData.assumingMemoryBound(to: Float.self)
                let rPtr = rightData.assumingMemoryBound(to: Float.self)
                for i in 0..<count {
                    stereoSource[i * 2] = lPtr[i]
                    stereoSource[i * 2 + 1] = rPtr[i]
                }
            } else {
                let lPtr = leftData.assumingMemoryBound(to: Int16.self)
                let rPtr = rightData.assumingMemoryBound(to: Int16.self)
                let scale: Float = 1.0 / 32768.0
                for i in 0..<count {
                    stereoSource[i * 2] = Float(lPtr[i]) * scale
                    stereoSource[i * 2 + 1] = Float(rPtr[i]) * scale
                }
            }
        } else {
            let buf = abl[0]
            guard let rawData = buf.mData, buf.mDataByteSize >= sampleByteSize else { return nil }
            let channels = max(1, Int(asbd.mChannelsPerFrame))
            let bytesPerFrame = max(sampleByteSize * channels, Int(asbd.mBytesPerFrame))
            var count = Int(buf.mDataByteSize) / bytesPerFrame
            if let hint = frameCountHint, hint > 0 {
                count = min(count, hint)
            }
            guard count > 0 else { return nil }
            sourceFrameCount = count
            stereoSource = [Float](repeating: 0, count: count * 2)

            if isFloat {
                let ptr = rawData.assumingMemoryBound(to: Float.self)
                if channels == 1 {
                    for i in 0..<count {
                        let s = ptr[i]
                        stereoSource[i * 2] = s
                        stereoSource[i * 2 + 1] = s
                    }
                } else {
                    for i in 0..<count {
                        let base = i * channels
                        stereoSource[i * 2] = ptr[base]
                        stereoSource[i * 2 + 1] = ptr[base + 1]
                    }
                }
            } else {
                let ptr = rawData.assumingMemoryBound(to: Int16.self)
                let scale: Float = 1.0 / 32768.0
                if channels == 1 {
                    for i in 0..<count {
                        let s = Float(ptr[i]) * scale
                        stereoSource[i * 2] = s
                        stereoSource[i * 2 + 1] = s
                    }
                } else {
                    for i in 0..<count {
                        let base = i * channels
                        stereoSource[i * 2] = Float(ptr[base]) * scale
                        stereoSource[i * 2 + 1] = Float(ptr[base + 1]) * scale
                    }
                }
            }
        }

        let srcRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : targetSampleRate
        var outputStereo: [Float]
        let outputFrames: Int

        if abs(srcRate - targetSampleRate) > 1.0 {
            let resampledFrames = max(1, Int((Double(sourceFrameCount) * targetSampleRate / srcRate).rounded()))
            outputStereo = [Float](repeating: 0, count: resampledFrames * 2)
            let ratio = srcRate / targetSampleRate
            for outIdx in 0..<resampledFrames {
                let srcPos = Double(outIdx) * ratio
                let idx0 = min(sourceFrameCount - 1, Int(floor(srcPos)))
                let idx1 = min(sourceFrameCount - 1, idx0 + 1)
                let frac = Float(srcPos - Double(idx0))
                let invFrac = 1.0 - frac
                outputStereo[outIdx * 2] = stereoSource[idx0 * 2] * invFrac + stereoSource[idx1 * 2] * frac
                outputStereo[outIdx * 2 + 1] = stereoSource[idx0 * 2 + 1] * invFrac + stereoSource[idx1 * 2 + 1] * frac
            }
            outputFrames = resampledFrames
        } else {
            outputStereo = stereoSource
            outputFrames = sourceFrameCount
        }

        let applyGain = abs(linearGain - 1.0) > 0.0005
        for i in 0..<outputStereo.count {
            let scaled = applyGain ? outputStereo[i] * linearGain : outputStereo[i]
            outputStereo[i] = max(-1.0, min(1.0, scaled))
        }

        let dbFS = outputStereo.withUnsafeBufferPointer {
            PCMReadySampleBufferBuilder.computeFloat32RMSDBFS($0)
        }

        return NormalizedAudioPacket(
            interleavedStereoFloat32: outputStereo,
            frameCount: outputFrames,
            sampleRate: targetSampleRate,
            pts: pts,
            rmsDBFS: dbFS
        )
    }
}

/// Thread-safe time-indexed 48 kHz stereo Float32 summing mixer for Gear 2 Track 0 Master Mix.
/// Prevents timestamp collisions when multiple audio sources (system, mic, CoreAudio process taps)
/// target a single master mix track, while using a configurable holdoff so silent taps never stall emission.
public final class Gear2AudioMasterMixer: @unchecked Sendable {
    private let lock = NSLock()
    public let sourceCount: Int
    public let sampleRate: Double
    public let holdoffSeconds: Double
    public let packetFrames: Int

    private var buffers: [[Float]]
    private var lastIngestUptime: [TimeInterval]
    private var hasEverReceived: [Bool]
    private var firstIngestUptime: TimeInterval?
    private var basePTS: CMTime = .invalid
    private var emittedFrames: Int64 = 0

    public init(
        sourceCount: Int,
        sampleRate: Double = 48_000,
        holdoffSeconds: Double = 0.05,
        packetFrames: Int = 1024
    ) {
        let safeSources = max(1, sourceCount)
        self.sourceCount = safeSources
        self.sampleRate = sampleRate
        self.holdoffSeconds = max(0, holdoffSeconds)
        self.packetFrames = max(64, packetFrames)
        self.buffers = Array(repeating: [], count: safeSources)
        self.lastIngestUptime = Array(repeating: 0, count: safeSources)
        self.hasEverReceived = Array(repeating: false, count: safeSources)
    }

    public func ingest(
        sourceIndex: Int,
        stereoSamples: [Float],
        frameCount: Int,
        pts: CMTime,
        nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> [CMReadySampleBuffer<CMSampleBuffer.DynamicContent>] {
        lock.withLock {
            guard sourceIndex >= 0, sourceIndex < sourceCount, frameCount > 0 else {
                return []
            }
            let sampleCount = min(stereoSamples.count, frameCount * 2)
            guard sampleCount >= 2 else { return [] }

            if !basePTS.isValid && pts.isValid {
                basePTS = pts
            }
            if firstIngestUptime == nil {
                firstIngestUptime = nowUptime
            }

            buffers[sourceIndex].append(contentsOf: stereoSamples.prefix(sampleCount))
            // Bound per-source queue to 2 seconds of stereo audio to prevent runaway latency.
            let maxQueueSamples = Int(sampleRate) * 2 * 2
            if buffers[sourceIndex].count > maxQueueSamples {
                buffers[sourceIndex].removeFirst(buffers[sourceIndex].count - maxQueueSamples)
            }
            lastIngestUptime[sourceIndex] = nowUptime
            hasEverReceived[sourceIndex] = true

            return drainReadyPacketsLocked(nowUptime: nowUptime)
        }
    }

    public func flushRemaining() -> [CMReadySampleBuffer<CMSampleBuffer.DynamicContent>] {
        lock.withLock {
            var emitted: [CMReadySampleBuffer<CMSampleBuffer.DynamicContent>] = []
            let packetSamples = packetFrames * 2
            let effectiveBase = basePTS.isValid ? basePTS : .zero

            while true {
                let maxSamples = buffers.map(\.count).max() ?? 0
                let framesToEmit = min(packetFrames, maxSamples / 2)
                guard framesToEmit > 0 else { break }
                let samplesToEmit = min(packetSamples, framesToEmit * 2)
                var mixed = [Float](repeating: 0, count: samplesToEmit)

                for i in 0..<sourceCount {
                    let avail = min(buffers[i].count, samplesToEmit)
                    if avail > 0 {
                        for j in 0..<avail {
                            mixed[j] += buffers[i][j]
                        }
                        buffers[i].removeFirst(avail)
                    }
                }

                for j in 0..<samplesToEmit {
                    mixed[j] = max(-1.0, min(1.0, mixed[j]))
                }

                let pts = CMTimeAdd(
                    effectiveBase,
                    CMTime(value: emittedFrames, timescale: CMTimeScale(sampleRate))
                )
                emittedFrames += Int64(framesToEmit)
                if let buf = PCMReadySampleBufferBuilder.makeInterleavedFloat32Stereo(
                    frames: mixed,
                    sampleRate: sampleRate,
                    pts: pts
                ) {
                    emitted.append(buf)
                }
            }
            return emitted
        }
    }

    private func drainReadyPacketsLocked(
        nowUptime: TimeInterval
    ) -> [CMReadySampleBuffer<CMSampleBuffer.DynamicContent>] {
        var emitted: [CMReadySampleBuffer<CMSampleBuffer.DynamicContent>] = []
        let packetSamples = packetFrames * 2
        let effectiveBase = basePTS.isValid ? basePTS : .zero
        let firstUptime = firstIngestUptime ?? nowUptime

        while true {
            let anyHasFullPacket = buffers.contains { $0.count >= packetSamples }
            guard anyHasFullPacket else { break }

            // Check if another active (non-silent) source is still within the holdoff window.
            var waitingOnPeer = false
            for i in 0..<sourceCount where buffers[i].count < packetSamples {
                if hasEverReceived[i] {
                    if (nowUptime - lastIngestUptime[i]) < holdoffSeconds {
                        waitingOnPeer = true
                        break
                    }
                } else if sourceCount > 1 && (nowUptime - firstUptime) < holdoffSeconds {
                    waitingOnPeer = true
                    break
                }
            }
            if waitingOnPeer {
                break
            }

            var mixed = [Float](repeating: 0, count: packetSamples)
            for i in 0..<sourceCount {
                let avail = min(buffers[i].count, packetSamples)
                if avail > 0 {
                    for j in 0..<avail {
                        mixed[j] += buffers[i][j]
                    }
                    buffers[i].removeFirst(avail)
                }
            }

            for j in 0..<packetSamples {
                mixed[j] = max(-1.0, min(1.0, mixed[j]))
            }

            let pts = CMTimeAdd(
                effectiveBase,
                CMTime(value: emittedFrames, timescale: CMTimeScale(sampleRate))
            )
            emittedFrames += Int64(packetFrames)
            if let buf = PCMReadySampleBufferBuilder.makeInterleavedFloat32Stereo(
                frames: mixed,
                sampleRate: sampleRate,
                pts: pts
            ) {
                emitted.append(buf)
            }
        }
        return emitted
    }
}
