#if DEBUG
import Foundation
import AppKit

@MainActor
enum Diagnostics {
    /// Opt-in, local integration check. Omits credentials, email, titles and transcript content.
    static func run(network: Bool) {
        Task {
            let location = MonitorStore.shared.location
            let reader = LocalTaskReader()
            let clock = ContinuousClock(), start = clock.now
            do {
                let initial = try await reader.fetch(home: location.home)
                let firstDuration = start.duration(to: clock.now)
                let secondStart = clock.now
                let incremental = try await reader.fetch(home: location.home)
                let secondDuration = secondStart.duration(to: clock.now)
                let quota = network
                    ? await AppServerClient().fetch(location: location) : QuotaRefresh()
                let result: [String: JSONValue] = [
                    "quotaError": quota.error.map { .string($0.message) } ?? .null,
                    "quotaErrorCode": quota.error.map { .string($0.rawValue) } ?? .null,
                    "taskWarning": initial.warning.map { .string($0.message) } ?? .null,
                    "initialRead": .string(String(describing: firstDuration)),
                    "incrementalRead": .string(String(describing: secondDuration)),
                    "quotaSource": quota.snapshot.map { _ in .string("network") } ?? .null,
                    "metadataQueries": .number(Double(incremental.metrics.metadataQueries)),
                    "historyQueries": .number(Double(incremental.metrics.historyQueries)),
                    "rolloutBytes": .number(Double(incremental.metrics.rolloutBytes)),
                    "rolloutOpens": .number(Double(incremental.metrics.rolloutOpens)),
                    "quotaHTTPStatus": quota.failureDetails?.httpStatus.map { .number(Double($0)) } ?? .null,
                    "quotaRetryAfterSeconds": quota.failureDetails?.retryAfter.map(JSONValue.number) ?? .null,
                    "windows": .array((quota.snapshot?.windows ?? []).map { .object([
                        "bucket": .string($0.bucketID), "window": .string($0.durationLabel),
                        "remainingPercent": $0.remainingPercent.map(JSONValue.number) ?? .null
                    ]) }),
                    "tasks": .array(incremental.tasks.map { .object([
                        "id": .string($0.id), "activity": .string($0.activity.rawValue),
                        "model": $0.model.map(JSONValue.string) ?? .null,
                        "totalTokens": $0.tokens.total.map { .number(Double($0)) } ?? .null,
                        "inputTokens": $0.tokens.input.map { .number(Double($0)) } ?? .null,
                        "outputTokens": $0.tokens.output.map { .number(Double($0)) } ?? .null
                    ]) })
                ]
                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                let data = try encoder.encode(JSONValue.object(result))
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
            } catch { print(L10n.text("Diagnostics failed: unable to complete local diagnostics.")) }
            NSApp.terminate(nil)
        }
    }
}
#endif
