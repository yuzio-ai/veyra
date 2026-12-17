import SwiftUI

/// Mounted only inside an expanded token disclosure.
struct TaskAPICostView: View {
    let taskID: String
    let estimate: TaskAPICostEstimate?
    let displayedEstimate: TaskAPICostEstimate?
    let isUpdating: Bool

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
        TaskStatisticLine(label: L10n.text("API cost (reference)"),
            value: estimate.map { TaskAPICostText.summaryAmount($0.total) } ?? L10n.text("Calculating…"),
            suffix: status(estimate), infoIdentifier: "monitor.info.api-cost.\(taskID)",
            info: explanation(displayedEstimate, updating: isUpdating))
        .accessibilityIdentifier("monitor.api-cost.\(taskID)")
    }
}
