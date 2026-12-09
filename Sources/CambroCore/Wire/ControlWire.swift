import Foundation

public enum CambroDiscoveryConstants {
    public static let bonjourServiceType = "_cambro._tcp"
    public static let protocolVersion = 1
}

public enum RecordingLifecycleState: String, Codable, Sendable, Equatable {
    case idle
    case starting
    case standbyReplay
    case recording
    case stopping
}

public struct DaemonStatusSnapshot: Codable, Sendable, Equatable {
    public var state: RecordingLifecycleState
    public var pid: Int32
    public var activeSceneID: String?
    public var activeGear: ExecutionGear?
    public var outputPath: String?
    public var eventsSidecarPath: String?
    public var elapsedSeconds: Double
    public var recordedBytes: Int64
    public var replayBufferActive: Bool
    public var markerCount: Int
    public var audioPeakDB: Double?

    public init(
        state: RecordingLifecycleState = .idle,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        activeSceneID: String? = nil,
        activeGear: ExecutionGear? = nil,
        outputPath: String? = nil,
        eventsSidecarPath: String? = nil,
        elapsedSeconds: Double = 0,
        recordedBytes: Int64 = 0,
        replayBufferActive: Bool = false,
        markerCount: Int = 0,
        audioPeakDB: Double? = nil
    ) {
        self.state = state
        self.pid = pid
        self.activeSceneID = activeSceneID
        self.activeGear = activeGear
        self.outputPath = outputPath
        self.eventsSidecarPath = eventsSidecarPath
        self.elapsedSeconds = elapsedSeconds
        self.recordedBytes = recordedBytes
        self.replayBufferActive = replayBufferActive
        self.markerCount = markerCount
        self.audioPeakDB = audioPeakDB
    }
}

public struct RecordingRecord: Identifiable, Codable, Sendable, Equatable {
    public var id: String
    public var createdAtUnixMs: Int64
    public var title: String
    public var sceneID: String
    public var gear: ExecutionGear
    public var mediaPath: String
    public var eventsPath: String?
    public var captionsPath: String?
    public var durationSeconds: Double
    public var byteSize: Int64
    public var width: Int
    public var height: Int
    public var audioTrackCount: Int
    public var markers: [String]

    public init(
        id: String = UUID().uuidString.lowercased(),
        createdAtUnixMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        title: String,
        sceneID: String,
        gear: ExecutionGear,
        mediaPath: String,
        eventsPath: String? = nil,
        captionsPath: String? = nil,
        durationSeconds: Double,
        byteSize: Int64,
        width: Int,
        height: Int,
        audioTrackCount: Int,
        markers: [String] = []
    ) {
        self.id = id
        self.createdAtUnixMs = createdAtUnixMs
        self.title = title
        self.sceneID = sceneID
        self.gear = gear
        self.mediaPath = mediaPath
        self.eventsPath = eventsPath
        self.captionsPath = captionsPath
        self.durationSeconds = durationSeconds
        self.byteSize = byteSize
        self.width = width
        self.height = height
        self.audioTrackCount = audioTrackCount
        self.markers = markers
    }

    public var mediaURL: URL { URL(fileURLWithPath: mediaPath) }
}

public enum ControlAction: String, Codable, Sendable, Equatable {
    case ping
    case status
    case listScenes
    case listRecordings
    case startRecording
    case stopRecording
    case addMarker
    case saveReplay
    case startStandbyReplay
    case stopStandbyReplay
}

public struct StartRecordingParams: Codable, Sendable, Equatable {
    public var sceneID: String?
    public var adhocScene: SceneSpec?
    public var outputPath: String?
    public var durationSeconds: Double?

    public init(
        sceneID: String? = nil,
        adhocScene: SceneSpec? = nil,
        outputPath: String? = nil,
        durationSeconds: Double? = nil
    ) {
        self.sceneID = sceneID
        self.adhocScene = adhocScene
        self.outputPath = outputPath
        self.durationSeconds = durationSeconds
    }
}

public struct ControlRequest: Codable, Sendable, Equatable {
    public var action: ControlAction
    public var startParams: StartRecordingParams?
    public var markerLabel: String?
    public var replaySeconds: Double?
    public var replayOutputPath: String?
    public var limit: Int?

    public init(
        action: ControlAction,
        startParams: StartRecordingParams? = nil,
        markerLabel: String? = nil,
        replaySeconds: Double? = nil,
        replayOutputPath: String? = nil,
        limit: Int? = nil
    ) {
        self.action = action
        self.startParams = startParams
        self.markerLabel = markerLabel
        self.replaySeconds = replaySeconds
        self.replayOutputPath = replayOutputPath
        self.limit = limit
    }
}

public struct ControlResponse: Codable, Sendable, Equatable {
    public var ok: Bool
    public var error: String?
    public var status: DaemonStatusSnapshot?
    public var scenes: [SceneSpec]?
    public var recordings: [RecordingRecord]?
    public var completedRecording: RecordingRecord?
    public var savedReplayRecord: RecordingRecord?
    public var exportedClipPath: String?

    public init(
        ok: Bool,
        error: String? = nil,
        status: DaemonStatusSnapshot? = nil,
        scenes: [SceneSpec]? = nil,
        recordings: [RecordingRecord]? = nil,
        completedRecording: RecordingRecord? = nil,
        savedReplayRecord: RecordingRecord? = nil,
        exportedClipPath: String? = nil
    ) {
        self.ok = ok
        self.error = error
        self.status = status
        self.scenes = scenes
        self.recordings = recordings
        self.completedRecording = completedRecording
        self.savedReplayRecord = savedReplayRecord
        self.exportedClipPath = exportedClipPath
    }
}
