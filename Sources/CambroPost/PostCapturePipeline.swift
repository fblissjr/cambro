import CambroCore
import Foundation

public protocol PostCaptureHook: Sendable {
    var id: String { get }
    func process(record: RecordingRecord, config: CambroConfig) async throws -> RecordingRecord
}

public actor PostCaptureOrchestrator {
    private var hooks: [any PostCaptureHook]

    public init(hooks: [any PostCaptureHook] = [
        SpeechAnalyzerTranscriberHook(),
        SmartSluggerHook(),
        HeylookSummaryHook(),
        UserExecutableHooksRunner(),
    ]) {
        self.hooks = hooks
    }

    public func register(_ hook: any PostCaptureHook) {
        hooks.append(hook)
    }

    public func runAll(record: RecordingRecord, config: CambroConfig) async -> RecordingRecord {
        var current = record
        for hook in hooks {
            if let updated = try? await hook.process(record: current, config: config) {
                current = updated
            }
        }
        return current
    }
}
