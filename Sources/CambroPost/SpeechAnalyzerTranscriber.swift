import AVFoundation
import CambroCore
import CoreMedia
import Foundation
import Speech

public struct CaptionCue: Codable, Sendable, Equatable {
    public var startSeconds: Double
    public var endSeconds: Double
    public var text: String

    public init(startSeconds: Double, endSeconds: Double, text: String) {
        self.startSeconds = max(0, startSeconds)
        self.endSeconds = max(self.startSeconds + 0.05, endSeconds)
        self.text = text
    }
}

public enum CaptionFormatter {
    public static func format(_ cues: [CaptionCue], as format: CaptionOutputFormat) -> String {
        switch format {
        case .srt:
            var blocks: [String] = []
            for (idx, cue) in cues.enumerated() {
                let start = formatTimestamp(cue.startSeconds, decimalSeparator: ",")
                let end = formatTimestamp(cue.endSeconds, decimalSeparator: ",")
                blocks.append("\(idx + 1)\n\(start) --> \(end)\n\(cue.text)")
            }
            return blocks.joined(separator: "\n\n") + (blocks.isEmpty ? "" : "\n")

        case .vtt:
            var lines: [String] = ["WEBVTT", ""]
            for cue in cues {
                let start = formatTimestamp(cue.startSeconds, decimalSeparator: ".")
                let end = formatTimestamp(cue.endSeconds, decimalSeparator: ".")
                lines.append("\(start) --> \(end)\n\(cue.text)\n")
            }
            return lines.joined(separator: "\n")
        }
    }

    private static func formatTimestamp(_ seconds: Double, decimalSeparator: String) -> String {
        let totalMs = max(0, Int((seconds * 1000.0).rounded()))
        let hrs = totalMs / 3_600_000
        let mins = (totalMs % 3_600_000) / 60_000
        let secs = (totalMs % 60_000) / 1000
        let ms = totalMs % 1000
        return String(format: "%02d:%02d:%02d%@%03d", hrs, mins, secs, decimalSeparator, ms)
    }
}

public enum SpeechTranscriptionError: LocalizedError, Sendable {
    case speechTranscriberUnavailable
    case localeNotSupported(String)
    case noAudioTracksFound(String)
    case audioExtractionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .speechTranscriberUnavailable:
            return "On-device SpeechTranscriber is unavailable on this machine."
        case .localeNotSupported(let id):
            return "SpeechTranscriber does not support locale '\(id)'."
        case .noAudioTracksFound(let path):
            return "Media file contains no audio tracks to transcribe: \(path)"
        case .audioExtractionFailed(let detail):
            return "Failed to decode audio track for transcription: \(detail)"
        }
    }
}

public enum SpeechAnalyzerTranscriber {
    /// Runs Apple's native ANE `SpeechAnalyzer` + `SpeechTranscriber` over a video or audio file.
    public static func transcribeMedia(
        at mediaURL: URL,
        locale: Locale = .current,
        preferredTrackIndex: Int? = nil,
        format: CaptionOutputFormat = .srt
    ) async throws -> (cues: [CaptionCue], captionText: String, outputURL: URL) {
        guard SpeechTranscriber.isAvailable else {
            throw SpeechTranscriptionError.speechTranscriberUnavailable
        }
        let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) ?? locale

        let tempCAF = FileManager.default.temporaryDirectory
            .appendingPathComponent("cambro-stt-\(UUID().uuidString.lowercased()).caf")
        defer { try? FileManager.default.removeItem(at: tempCAF) }

        let audioURLToRead = try await prepareReadableAudioFile(
            from: mediaURL,
            tempCAF: tempCAF,
            preferredTrackIndex: preferredTrackIndex
        )
        let audioFile = try AVAudioFile(forReading: audioURLToRead)

        let transcriber = SpeechTranscriber(
            locale: resolvedLocale,
            preset: .timeIndexedTranscriptionWithAlternatives
        )
        let analyzer = SpeechAnalyzer(modules: [transcriber])

        let collectTask = Task<[CaptionCue], any Error> {
            var collected: [CaptionCue] = []
            for try await result in transcriber.results {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                let start = CMTimeGetSeconds(result.range.start)
                let dur = CMTimeGetSeconds(result.range.duration)
                let safeStart = start.isFinite ? max(0, start) : 0
                let safeEnd = (dur.isFinite && dur > 0) ? (safeStart + dur) : (safeStart + 1.5)
                collected.append(CaptionCue(startSeconds: safeStart, endSeconds: safeEnd, text: text))
            }
            return collected
        }

        try await analyzer.start(inputAudioFile: audioFile, finishAfterFile: true)
        let cues = try await collectTask.value
        let formatted = CaptionFormatter.format(cues, as: format)
        let outURL = mediaURL.deletingPathExtension().appendingPathExtension(format.rawValue)
        try formatted.write(to: outURL, atomically: true, encoding: .utf8)
        return (cues, formatted, outURL)
    }

    private static func prepareReadableAudioFile(
        from mediaURL: URL,
        tempCAF: URL,
        preferredTrackIndex: Int?
    ) async throws -> URL {
        let ext = mediaURL.pathExtension.lowercased()
        if ["wav", "caf", "aiff", "m4a"].contains(ext),
           (try? AVAudioFile(forReading: mediaURL)) != nil {
            return mediaURL
        }

        let asset = AVURLAsset(url: mediaURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else {
            throw SpeechTranscriptionError.noAudioTracksFound(mediaURL.path)
        }

        // When separateAudioTracks = true, Track index 1 is typically the isolated microphone stem.
        let chosenTrack: AVAssetTrack
        if let idx = preferredTrackIndex, tracks.indices.contains(idx) {
            chosenTrack = tracks[idx]
        } else if tracks.count >= 2 {
            chosenTrack = tracks[tracks.count - 1]
        } else {
            chosenTrack = tracks[0]
        }

        let reader = try AVAssetReader(asset: asset)
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let trackOutput = AVAssetReaderTrackOutput(track: chosenTrack, outputSettings: pcmSettings)
        let provider = reader.outputProvider(for: trackOutput)

        let writer = try AVAssetWriter(outputURL: tempCAF, fileType: .caf)
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: pcmSettings)
        let receiver = writer.inputReceiver(for: writerInput)

        try reader.start()
        try writer.start()
        writer.startSession(atSourceTime: .zero)

        while let readyBuffer = try await provider.next() {
            try await receiver.append(readyBuffer)
        }
        receiver.finish()

        await writer.finishWriting()
        if writer.status == .failed {
            throw SpeechTranscriptionError.audioExtractionFailed(writer.error?.localizedDescription ?? "CAF writer failed.")
        }
        return tempCAF
    }
}

public struct SpeechAnalyzerTranscriberHook: PostCaptureHook {
    public let id = "builtin.speech_analyzer_transcriber"

    public init() {}

    public func process(record: RecordingRecord, config: CambroConfig) async throws -> RecordingRecord {
        guard config.post.autoTranscribe, record.audioTrackCount > 0 else {
            return record
        }
        let (_, _, captionURL) = try await SpeechAnalyzerTranscriber.transcribeMedia(
            at: record.mediaURL,
            format: config.post.captionFormat
        )
        var updated = record
        updated.captionsPath = captionURL.path
        return updated
    }
}
