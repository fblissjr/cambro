import CambroCore
import Foundation
import FoundationModels

public struct SmartSluggerHook: PostCaptureHook {
    public let id = "builtin.smart_slugger"

    public init() {}

    public func process(record: RecordingRecord, config: CambroConfig) async throws -> RecordingRecord {
        guard config.post.smartSlugFilename else {
            return record
        }
        let contextHints = ([record.sceneID] + record.markers).joined(separator: "; ")
        guard !record.markers.isEmpty else {
            return record
        }

        let model = SystemLanguageModel.default
        guard model.isAvailable else {
            return record
        }

        let session = LanguageModelSession(model: model)
        let response = try await session.respond(
            to: "Generate a 3 to 5 word lowercase hyphenated slug summarizing these screen recording markers: \(contextHints). Output ONLY the slug."
        )
        let slug = Self.sanitizeSlug(response.content)
        guard !slug.isEmpty else { return record }

        var updated = record
        updated.title = "\(record.title)-\(slug)"
        return updated
    }

    public static func sanitizeSlug(_ raw: String) -> String {
        let lower = raw.lowercased()
        var out = ""
        var prevDash = false
        for ch in lower {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                out.append(ch)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
            if out.count >= 48 { break }
        }
        while out.hasSuffix("-") {
            out.removeLast()
        }
        return out
    }
}

public struct HookExecutionReport: Codable, Sendable, Equatable {
    public var hookName: String
    public var exitCode: Int32
    public var stdout: String
    public var stderr: String

    public init(hookName: String, exitCode: Int32, stdout: String, stderr: String) {
        self.hookName = hookName
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public struct UserExecutableHooksRunner: PostCaptureHook {
    public let id = "user.executable_hooks"
    public let hooksDirectory: URL

    public init(hooksDirectory: URL = CambroPaths.hooksDirectory) {
        self.hooksDirectory = hooksDirectory
    }

    public func process(record: RecordingRecord, config: CambroConfig) async throws -> RecordingRecord {
        guard config.post.runUserHooks else { return record }
        _ = await executeAll(for: record)
        return record
    }

    public func executeAll(for record: RecordingRecord) async -> [HookExecutionReport] {
        #if !os(macOS)
        return []
        #else
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: hooksDirectory,
            includingPropertiesForKeys: [.isExecutableKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let executables = entries
            .filter { fm.isExecutableFile(atPath: $0.path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !executables.isEmpty,
              let jsonPayload = try? JSONEncoder().encode(record) else {
            return []
        }

        var reports: [HookExecutionReport] = []
        for scriptURL in executables {
            if let report = runSingleHook(at: scriptURL, stdinPayload: jsonPayload) {
                reports.append(report)
            }
        }
        return reports
        #endif
    }

    #if os(macOS)
    private func runSingleHook(at scriptURL: URL, stdinPayload: Data) -> HookExecutionReport? {
        let proc = Process()
        proc.executableURL = scriptURL
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
            try? inPipe.fileHandleForWriting.write(contentsOf: stdinPayload)
            try? inPipe.fileHandleForWriting.close()
            proc.waitUntilExit()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            return HookExecutionReport(
                hookName: scriptURL.lastPathComponent,
                exitCode: proc.terminationStatus,
                stdout: String(data: outData, encoding: .utf8) ?? "",
                stderr: String(data: errData, encoding: .utf8) ?? ""
            )
        } catch {
            return HookExecutionReport(
                hookName: scriptURL.lastPathComponent,
                exitCode: -1,
                stdout: "",
                stderr: error.localizedDescription
            )
        }
    }
    #endif
}
