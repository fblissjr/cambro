import CambroCore
import Foundation

/// Optional post-capture hook that summarizes a recording's markers, telemetry, and transcript
/// via a local `heylook` (`POST /v1/messages`) server, writing `<recording>.summary.md`.
public struct HeylookSummaryHook: PostCaptureHook {
    public let id = "builtin.heylook_summary"
    private let urlSession: URLSession

    public init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    public static func summaryURL(for mediaURL: URL) -> URL {
        let base = mediaURL.deletingPathExtension().path
        return URL(fileURLWithPath: "\(base).summary.md")
    }

    public func process(record: RecordingRecord, config: CambroConfig) async throws -> RecordingRecord {
        let rawEndpoint = config.post.heylookEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawEndpoint.isEmpty else { return record }

        let normalizedBase = rawEndpoint.hasSuffix("/") ? String(rawEndpoint.dropLast()) : rawEndpoint
        guard let modelsURL = URL(string: "\(normalizedBase)/v1/models"),
              let messagesURL = URL(string: "\(normalizedBase)/v1/messages") else {
            return record
        }

        let apiKey = resolveAPIKey()

        // 1. Discover install-local model IDs and gate on `"chat"` capability.
        guard let chatModelID = try await discoverChatModelID(at: modelsURL, apiKey: apiKey) else {
            return record
        }

        // 2. Build concise context from record metadata, markers, events sidecar, and captions.
        let promptText = buildPromptContext(for: record)

        // 3. Call POST /v1/messages (omitting max_tokens so heylook's sampler cascade applies).
        var req = URLRequest(url: messagesURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "X-Request-ID")
        if let apiKey, !apiKey.isEmpty {
            req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        }

        let bodyObj: [String: Any] = [
            "model": chatModelID,
            "system": "You summarize developer screen recordings concisely with timestamps, key actions, and reproduction steps.",
            "messages": [
                [
                    "role": "user",
                    "content": promptText,
                ]
            ],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (data, response) = try await urlSession.data(for: req)
        guard let httpResp = response as? HTTPURLResponse, (200..<300).contains(httpResp.statusCode) else {
            return record
        }

        guard let summaryText = extractReplyText(from: data), !summaryText.isEmpty else {
            return record
        }

        let outURL = Self.summaryURL(for: record.mediaURL)
        try summaryText.write(to: outURL, atomically: true, encoding: .utf8)
        return record
    }

    private func discoverChatModelID(at url: URL, apiKey: String?) async throws -> String? {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        if let apiKey, !apiKey.isEmpty {
            req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        }

        let (data, response) = try await urlSession.data(for: req)
        guard let httpResp = response as? HTTPURLResponse, (200..<300).contains(httpResp.statusCode) else {
            return nil
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let rows: [[String: Any]]
        if let dict = json as? [String: Any], let dataArr = dict["data"] as? [[String: Any]] {
            rows = dataArr
        } else if let arr = json as? [[String: Any]] {
            rows = arr
        } else {
            return nil
        }

        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty else { continue }
            if let caps = row["capabilities"] as? [String], caps.contains("chat") {
                return id
            }
        }
        return nil
    }

    private func extractReplyText(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = obj["content"] as? [[String: Any]] else {
            return nil
        }
        let parts: [String] = content.compactMap { block in
            guard (block["type"] as? String) == "text",
                  let text = block["text"] as? String else {
                return nil
            }
            return text
        }
        let joined = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    private func buildPromptContext(for record: RecordingRecord) -> String {
        var sections: [String] = [
            "Recording: \(record.title)",
            String(format: "Duration: %.1f seconds (%dx%d, %d audio track(s))", record.durationSeconds, record.width, record.height, record.audioTrackCount),
        ]
        if !record.markers.isEmpty {
            sections.append("Chapter Markers:\n" + record.markers.map { "- \($0)" }.joined(separator: "\n"))
        }
        if let eventsPath = record.eventsPath,
           let rawEvents = try? String(contentsOfFile: eventsPath, encoding: .utf8),
           let events = try? EventTrackCodec.decodeLines(rawEvents) {
            let clickCount = events.filter { $0.kind == .mouseClicked }.count
            let apps = Array(Set(events.compactMap { $0.kind == .activeWindowChanged ? $0.label : nil })).sorted()
            sections.append("Telemetry: \(clickCount) click(s), apps observed: \(apps.isEmpty ? "none" : apps.joined(separator: ", "))")
        }
        if let captionsPath = record.captionsPath,
           let captions = try? String(contentsOfFile: captionsPath, encoding: .utf8),
           !captions.isEmpty {
            let trimmed = String(captions.prefix(6000))
            sections.append("Transcript:\n\(trimmed)")
        }
        return sections.joined(separator: "\n\n")
    }

    private func resolveAPIKey() -> String? {
        if let envKey = ProcessInfo.processInfo.environment["HEYLOOK_API_KEY"], !envKey.isEmpty {
            return envKey.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let keyFile = CambroPaths.userHomeDirectory
            .appendingPathComponent(".heylook", isDirectory: true)
            .appendingPathComponent("api_key")
        if let raw = try? String(contentsOf: keyFile, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }
}
