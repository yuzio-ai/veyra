import SwiftUI

struct TaskRow: View {
    let task: TaskSnapshot
    let isSubagent: Bool
    @Binding var expanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TaskIdentityHeader(title: task.title, path: task.agentPath,
                               source: isSubagent ? TaskText.subagentBadge(nickname: task.agentNickname) : task.sourceLabel,
                               sourceDetail: isSubagent ? TaskText.subagentDetail(nickname: task.agentNickname) : task.sourceDetail,
                               model: task.model,
                               activity: task.activity, startedAt: task.startedAt)
            if let progress = task.progress, !progress.inlineText.isEmpty {
                TaskProgressSection(progress: progress)
            }
            TaskContextUsageView(taskID: task.id, usage: task.contextUsage)
            TaskTokenSummary(taskID: task.id, title: task.title, tokens: task.tokens,
                             isSubagent: isSubagent, expanded: $expanded)
            if expanded {
                TaskTokenDetails(task: task)
            }
        }
    }
}

private struct TaskIdentityHeader: View {
    let title: String
    let path: String?
    let source: String
    let sourceDetail: String
    let model: String?
    let activity: TaskActivity
    let startedAt: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(TaskText.titleHelp(title, path: path))
                    .accessibilityHint(TaskText.pathAccessibilityDescription(path))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Circle().fill(activity == .running ? monitorAccent : .orange)
                    .frame(width: 6, height: 6).padding(.top, 5)
                    .accessibilityLabel(activity == .running ? L10n.text("Running") : L10n.text("Unconfirmed status"))
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    badges.fixedSize()
                    Spacer(minLength: 0)
                    TaskElapsedTime(activity: activity, startedAt: startedAt).fixedSize()
                }
                VStack(alignment: .leading, spacing: 5) {
                    badges
                    TaskElapsedTime(activity: activity, startedAt: startedAt)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
    }

    private var badges: some View {
        TaskIdentityBadges(source: source, sourceDetail: sourceDetail,
                           model: model)
    }
}

private struct TaskIdentityBadges: View {
    let source: String
    let sourceDetail: String
    let model: String?

    var body: some View {
        HStack(spacing: 6) {
            TaskBadge(source)
                .lineLimit(1).truncationMode(.tail).help(sourceDetail)
                .accessibilityLabel(sourceDetail)
            TaskBadge(model ?? L10n.text("Unknown model"))
                .lineLimit(1).truncationMode(.tail).help(model ?? L10n.text("Unknown model"))
                .accessibilityLabel(model ?? L10n.text("Unknown model"))
        }
    }
}

private struct TaskElapsedTime: View {
    let activity: TaskActivity
    let startedAt: Date?
    @Environment(\.monitorReferenceDate) private var referenceDate

    var body: some View {
        Group {
            if activity == .running {
                MonitorTimeline(interval: 1) { now in
                    Label(L10n.text("This turn \(DisplayFormat.duration(since: startedAt, now: referenceDate ?? now))"), systemImage: "clock")
                }
            } else { Label("Unknown status", systemImage: "clock") }
        }
        .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
    }
}

private struct TaskProgressSection: View {
    let progress: TaskProgress

    var body: some View {
        Text("\(Text(progress.label).fontWeight(.medium)): \(Text(progress.inlineText).foregroundStyle(.secondary))")
        .font(.system(size: 11))
        .lineLimit(2).truncationMode(.tail)
        .fixedSize(horizontal: false, vertical: true)
        .help(progress.fullDescription)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(progress.fullDescription)
    }
}

private struct TaskBadge: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
        .font(.system(size: 10, weight: .semibold, design: .rounded))
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(.primary.opacity(0.08), in: Capsule())
        .foregroundStyle(.secondary)
    }
}
