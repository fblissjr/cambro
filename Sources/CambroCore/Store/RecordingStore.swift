import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum RecordingStoreError: LocalizedError, Sendable {
    case openFailed(String)
    case sqlFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "Failed to open SQLite store: \(msg)"
        case .sqlFailed(let msg): return "SQLite query failed: \(msg)"
        }
    }
}

public actor RecordingStore {
    private let dbURL: URL
    private nonisolated(unsafe) var db: OpaquePointer?

    public init(databaseURL: URL = CambroPaths.databaseFile) throws {
        self.dbURL = databaseURL
        let parentDir = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "rc=\(rc)"
            if let handle { sqlite3_close(handle) }
            throw RecordingStoreError.openFailed(msg)
        }
        self.db = opened

        try Self.exec(opened, sql: "PRAGMA journal_mode=WAL;")
        try Self.exec(opened, sql: "PRAGMA synchronous=NORMAL;")
        try Self.exec(
            opened,
            sql: """
            CREATE TABLE IF NOT EXISTS recordings (
                id TEXT PRIMARY KEY,
                created_at_unix_ms INTEGER NOT NULL,
                title TEXT NOT NULL,
                scene_id TEXT NOT NULL,
                gear TEXT NOT NULL,
                media_path TEXT NOT NULL,
                events_path TEXT,
                captions_path TEXT,
                duration_seconds REAL NOT NULL,
                byte_size INTEGER NOT NULL,
                width INTEGER NOT NULL,
                height INTEGER NOT NULL,
                audio_track_count INTEGER NOT NULL,
                markers_json TEXT NOT NULL DEFAULT '[]'
            );
            CREATE INDEX IF NOT EXISTS idx_recordings_created_at
                ON recordings(created_at_unix_ms DESC);
            """
        )
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    public func upsert(_ record: RecordingRecord) throws {
        guard let db else { throw RecordingStoreError.openFailed("Database closed") }
        let sql = """
        INSERT INTO recordings (
            id, created_at_unix_ms, title, scene_id, gear,
            media_path, events_path, captions_path, duration_seconds,
            byte_size, width, height, audio_track_count, markers_json
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            title = excluded.title,
            media_path = excluded.media_path,
            events_path = excluded.events_path,
            captions_path = excluded.captions_path,
            duration_seconds = excluded.duration_seconds,
            byte_size = excluded.byte_size,
            width = excluded.width,
            height = excluded.height,
            audio_track_count = excluded.audio_track_count,
            markers_json = excluded.markers_json;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw RecordingStoreError.sqlFailed(Self.lastError(db))
        }
        defer { sqlite3_finalize(stmt) }

        let markersData = try JSONEncoder().encode(record.markers)
        let markersJSON = String(data: markersData, encoding: .utf8) ?? "[]"

        sqlite3_bind_text(stmt, 1, record.id, -1, sqliteTransient)
        sqlite3_bind_int64(stmt, 2, record.createdAtUnixMs)
        sqlite3_bind_text(stmt, 3, record.title, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 4, record.sceneID, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 5, record.gear.rawValue, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 6, record.mediaPath, -1, sqliteTransient)
        Self.bindOptionalText(stmt, index: 7, value: record.eventsPath)
        Self.bindOptionalText(stmt, index: 8, value: record.captionsPath)
        sqlite3_bind_double(stmt, 9, record.durationSeconds)
        sqlite3_bind_int64(stmt, 10, record.byteSize)
        sqlite3_bind_int(stmt, 11, Int32(record.width))
        sqlite3_bind_int(stmt, 12, Int32(record.height))
        sqlite3_bind_int(stmt, 13, Int32(record.audioTrackCount))
        sqlite3_bind_text(stmt, 14, markersJSON, -1, sqliteTransient)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw RecordingStoreError.sqlFailed(Self.lastError(db))
        }
    }

    public func listRecent(limit: Int = 50) throws -> [RecordingRecord] {
        guard let db else { throw RecordingStoreError.openFailed("Database closed") }
        let sql = """
        SELECT id, created_at_unix_ms, title, scene_id, gear,
               media_path, events_path, captions_path, duration_seconds,
               byte_size, width, height, audio_track_count, markers_json
        FROM recordings
        ORDER BY created_at_unix_ms DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw RecordingStoreError.sqlFailed(Self.lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))

        var rows: [RecordingRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(Self.readRow(stmt))
        }
        return rows
    }

    public func get(id: String) throws -> RecordingRecord? {
        guard let db else { throw RecordingStoreError.openFailed("Database closed") }
        let sql = """
        SELECT id, created_at_unix_ms, title, scene_id, gear,
               media_path, events_path, captions_path, duration_seconds,
               byte_size, width, height, audio_track_count, markers_json
        FROM recordings
        WHERE id = ?
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw RecordingStoreError.sqlFailed(Self.lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, sqliteTransient)

        if sqlite3_step(stmt) == SQLITE_ROW {
            return Self.readRow(stmt)
        }
        return nil
    }

    public func updateCaptionsPath(id: String, captionsPath: String) throws {
        guard var existing = try get(id: id) else { return }
        existing.captionsPath = captionsPath
        try upsert(existing)
    }

    public func delete(id: String) throws {
        guard let db else { throw RecordingStoreError.openFailed("Database closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM recordings WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw RecordingStoreError.sqlFailed(Self.lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw RecordingStoreError.sqlFailed(Self.lastError(db))
        }
    }

    private static func exec(_ db: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "rc=\(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw RecordingStoreError.sqlFailed(msg)
        }
    }

    private static func lastError(_ db: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(db))
    }

    private static func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private static func columnString(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    private static func readRow(_ stmt: OpaquePointer) -> RecordingRecord {
        let id = columnString(stmt, index: 0) ?? UUID().uuidString.lowercased()
        let createdAt = sqlite3_column_int64(stmt, 1)
        let title = columnString(stmt, index: 2) ?? "Untitled"
        let sceneID = columnString(stmt, index: 3) ?? "quick-display"
        let gearRaw = columnString(stmt, index: 4) ?? ExecutionGear.directRecordingOutput.rawValue
        let gear = ExecutionGear(rawValue: gearRaw) ?? .directRecordingOutput
        let mediaPath = columnString(stmt, index: 5) ?? ""
        let eventsPath = columnString(stmt, index: 6)
        let captionsPath = columnString(stmt, index: 7)
        let duration = sqlite3_column_double(stmt, 8)
        let byteSize = sqlite3_column_int64(stmt, 9)
        let width = Int(sqlite3_column_int(stmt, 10))
        let height = Int(sqlite3_column_int(stmt, 11))
        let audioTracks = Int(sqlite3_column_int(stmt, 12))
        let markersJSON = columnString(stmt, index: 13) ?? "[]"
        let markers = (markersJSON.data(using: .utf8).flatMap {
            try? JSONDecoder().decode([String].self, from: $0)
        }) ?? []

        return RecordingRecord(
            id: id,
            createdAtUnixMs: createdAt,
            title: title,
            sceneID: sceneID,
            gear: gear,
            mediaPath: mediaPath,
            eventsPath: eventsPath,
            captionsPath: captionsPath,
            durationSeconds: duration,
            byteSize: byteSize,
            width: width,
            height: height,
            audioTrackCount: audioTracks,
            markers: markers
        )
    }
}
