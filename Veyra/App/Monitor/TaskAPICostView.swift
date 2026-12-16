import SwiftUI

/// Mounted only inside an expanded token disclosure. Calculations and history
/// I/O stay off the main actor; a result is shown only for its exact request.
struct TaskAPICostView: View {
    let task: TaskSnapshot
    var readEstimate: @Sendable (URL, TokenUsage) async throws -> TaskAPICostEstimate = {
        try await TaskAPICostReader.shared.estimate(url: $0, expected: $1, pinned: true)
    }

    private var supplied: TaskAPICostEstimate? {
        switch task.historySource {
        case .recorded(let value): value
        case nil: TaskAPICostEstimate(issues: [.missingUsage])
        default: nil
        }
    }

    private func status(_ estimate: TaskAPICostEstimate?) -> String? {
        guard let estimate else { return nil }
        if estimate.total == nil { return L10n.text("Estimate unavailable") }
        return estimate.isPartial ? L10n.text("Partial estimate") : nil
    }

    private func explanation(_ displayed: TaskAPICostEstimate?, updating: Bool) -> TaskInfoContent {
        var paragraphs = [L10n.text("Converted at official base prices. Not an actual bill or subscription deduction; additional charges excluded."),
                          L10n.text("Standard base prices in USD. Prices checked on \(TaskAPICostCatalog.checkedOn).")]
        var details: [TaskInfoDetail] = []
        if let estimate = displayed {
            paragraphs += estimate.issues.map(\.text)
            details.append(TaskInfoDetail(label: L10n.text("Total"), value: TaskAPICostText.amount(estimate.total)))
            details += estimate.lines.map { TaskInfoDetail(label: $0.model, value: TaskAPICostText.amount($0)) }
        } else {
            paragraphs.append(L10n.text("Calculating…"))
        }
        return TaskInfoContent(title: L10n.text("API cost (reference)"), paragraphs: paragraphs, details: details,
                               isUpdating: updating)
    }

    var body: some View {
        TaskHistoryField(task: task, revision: task.updatedAt, model: task.model,
                         supplied: supplied, unreadable: TaskAPICostEstimate(issues: [.historyUnreadable]),
                         read: { try await readEstimate($0, task.tokens) }) { estimate, displayed, updating in
            TaskStatisticLine(label: L10n.text("API cost (reference)"),
                value: estimate.map { TaskAPICostText.summaryAmount($0.total) } ?? L10n.text("Calculating…"),
                suffix: status(estimate), infoIdentifier: "monitor.info.api-cost.\(task.id)",
                info: explanation(displayed, updating: updating))
            .accessibilityIdentifier("monitor.api-cost.\(task.id)")
        }
    }
}
