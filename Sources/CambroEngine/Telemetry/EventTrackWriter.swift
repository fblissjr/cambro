import CambroCore
import CoreMedia
import Foundation

public actor EventTrackWriter {
    public let fileURL: URL
    private let startHostTime: CMTime
    private var fileHandle: FileHandle?
    private var recordedMarkers: [String] = []
    private var isClosed = false

    public init(fileURL: URL) throws {
        self.fileURL = fileURL
        self.startHostTime = CMClockGetTime(CMClock.hostTimeClock)
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        self.fileHandle = try FileHandle(forWritingTo: fileURL)
    }

    public var markerCount: Int { recordedMarkers.count }
    public var markers: [String] { recordedMarkers }

    public func currentOffsetSeconds() -> Double {
        let now = CMClockGetTime(CMClock.hostTimeClock)
        let delta = CMTimeSubtract(now, startHostTime)
        let secs = CMTimeGetSeconds(delta)
        return secs.isFinite ? max(0, secs) : 0
    }

    public func append(
        kind: CaptureEventKind,
        label: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        appBundleID: String? = nil,
        metadata: [String: String]? = nil
    ) throws {
        guard !isClosed, let fileHandle else { return }
        if kind == .chapterMarker, let label, !label.isEmpty {
            recordedMarkers.append(label)
        }
        let event = CaptureEvent(
            offsetSeconds: currentOffsetSeconds(),
            kind: kind,
            label: label,
            x: x,
            y: y,
            appBundleID: appBundleID,
            metadata: metadata
        )
        let line = try EventTrackCodec.encodeLine(event) + "\n"
        if let data = line.data(using: .utf8) {
            try fileHandle.write(contentsOf: data)
        }
    }

    public func close() throws {
        guard !isClosed else { return }
        isClosed = true
        try fileHandle?.synchronize()
        try fileHandle?.close()
        fileHandle = nil
    }
}
