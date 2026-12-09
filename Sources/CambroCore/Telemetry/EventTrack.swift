import Foundation

public enum CaptureEventKind: String, Codable, Sendable, Equatable {
    case sessionStarted = "session.started"
    case chapterMarker = "chapter.marker"
    case mouseClicked = "input.mouse_clicked"
    case cursorMoved = "input.cursor_moved"
    case activeWindowChanged = "window.active_changed"
    case audioPeak = "audio.peak"
    case replayExported = "replay.exported"
    case sessionStopped = "session.stopped"
}

public struct CaptureEvent: Codable, Sendable, Equatable {
    public var timestampUnixMs: Int64
    public var offsetSeconds: Double
    public var kind: CaptureEventKind
    public var label: String?
    public var x: Double?
    public var y: Double?
    public var appBundleID: String?
    public var metadata: [String: String]?

    public init(
        timestampUnixMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        offsetSeconds: Double,
        kind: CaptureEventKind,
        label: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        appBundleID: String? = nil,
        metadata: [String: String]? = nil
    ) {
        self.timestampUnixMs = timestampUnixMs
        self.offsetSeconds = max(0.0, offsetSeconds)
        self.kind = kind
        self.label = label
        self.x = x
        self.y = y
        self.appBundleID = appBundleID
        self.metadata = metadata
    }
}

public enum EventTrackCodec {
    public static func sidecarURL(for mediaURL: URL) -> URL {
        let base = mediaURL.deletingPathExtension().path
        return URL(fileURLWithPath: "\(base).events.jsonl")
    }

    public static func encodeLine(_ event: CaptureEvent) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(event)
        guard let str = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        return str
    }

    public static func decodeLines(_ content: String) throws -> [CaptureEvent] {
        let decoder = JSONDecoder()
        var events: [CaptureEvent] = []
        for rawLine in content.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let data = trimmed.data(using: .utf8) else { continue }
            events.append(try decoder.decode(CaptureEvent.self, from: data))
        }
        return events
    }
}
