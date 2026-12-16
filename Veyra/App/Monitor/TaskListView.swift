import SwiftUI

struct TaskListView: View {
    let store: MonitorStore
    @Binding var showUnknown: Bool
    @Binding var expandedTaskIDs: Set<String>

    private func expandedBinding(for id: String) -> Binding<Bool> {
        Binding(get: { expandedTaskIDs.contains(id) }, set: { expanded in
            if expanded { expandedTaskIDs.insert(id) } else { expandedTaskIDs.remove(id) }
        })
    }

    var body: some View {
        let list = store.taskList
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                MonitorSectionTitle(title: "Running tasks")
                    .help(L10n.text("Checks every \(store.pollingSeconds) seconds"))
                    .accessibilityValue(L10n.text("Checks every \(store.pollingSeconds) seconds"))
                Text("\(store.runningCount)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.primary).padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.primary.opacity(0.08), in: Capsule())
                if store.tasksBusy {
                    ProgressView().controlSize(.small).scaleEffect(0.8)
                        .frame(width: 14, height: 14)
                        .accessibilityLabel("Refreshing running tasks")
                        .accessibilityIdentifier("monitor.tasksProgress")
                }
                Spacer()
                MonitorTaskSourceStatus(
                    hasTaskError: store.hasSourceWarning,
                    detecting: store.noSourcesFound || (!store.hasTaskSnapshot && !store.sourceDetectionFinished)
                )
            }
            .zIndex(1)
            if store.runningCount == 0 {
                VStack(spacing: 6) {
                    Image(systemName: !store.sourceDetectionFinished ? "ellipsis" : "checkmark.circle")
                        .font(.system(size: 20, weight: .light)).foregroundStyle(.tertiary)
                    Text(store.noSourcesFound
                         ? L10n.text("No local Codex data found. Choose a data directory in Settings.")
                         : (!store.sourceDetectionFinished && !store.hasSourceWarning ? L10n.text("Reading local tasks…") : L10n.text("No confirmed running tasks")))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity).padding(.vertical, 16).monitorCard()
            } else {
                projectCards(list.running, unknown: false)
            }
            if !list.unconfirmed.isEmpty {
                DisclosureGroup(isExpanded: $showUnknown) {
                    VStack(spacing: 10) {
                        Text("These sessions have not ended, but no running process could be confirmed. They are excluded from the running count.")
                            .font(.system(size: 11)).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        projectCards(list.unconfirmed, unknown: true)
                    }.padding(.top, 10)
                } label: {
                    Label(L10n.text("Unconfirmed status · \(list.unconfirmedCount)"), systemImage: "questionmark.circle")
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if store.hasNoTaskData {
                Text("Codex has no task data yet.").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if let summary = store.taskSourceWarningSummary {
                TaskSourceNotice(summary: summary, codexError: store.taskError,
                                 codexWarning: store.taskWarning?.message)
            }
        }
    }

    private func projectCards(_ projects: [TaskProjectGroup], unknown: Bool) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(projects) { project in
                VStack(alignment: .leading, spacing: 8) {
                    TaskProjectHeader(project: project, unknown: unknown)
                    VStack(spacing: 12) {
                        ForEach(project.groups) { group in TaskGroupCard(group: group, expansion: expandedBinding) }
                    }
                }
            }
        }
    }
}

private struct TaskSourceNotice: View {
    let summary: String
    let codexError: String?
    let codexWarning: String?

    private var explanation: TaskInfoContent {
        var details: [TaskInfoDetail] = []
        let codexMessages = [codexError, codexWarning].compactMap { $0 }
        if !codexMessages.isEmpty {
            details.append(TaskInfoDetail(label: "Codex", value: codexMessages.joined(separator: "\n")))
        }
        return TaskInfoContent(title: L10n.text("Task data status"), details: details)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Label(summary, systemImage: "exclamationmark.circle")
                .font(.system(size: 11)).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            TaskInfoButton(identifier: "monitor.info.taskSources", content: explanation)
                .frame(width: 18, height: 18)
        }
        .accessibilityIdentifier("monitor.taskSourceWarning")
    }
}

private struct TaskProjectHeader: View {
    let project: TaskProjectGroup
    let unknown: Bool

    var body: some View {
        let summary = project.counts(for: unknown ? .unknown : .running).summary
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: project.title)
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(.primary)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 2) {
                if unknown { Text("Unconfirmed") }
                Text(verbatim: summary).monospacedDigit()
            }
            .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
        }
        .help(([project.title] + (project.project?.roots ?? [])).joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(unknown
            ? L10n.text("\(project.title) · \(project.unknownCount) unconfirmed tasks")
            : L10n.text("\(project.title) · \(project.runningCount) running tasks"))
        .accessibilityValue(summary)
        .accessibilityIdentifier("monitor.project.\(project.id).\(unknown ? "unknown" : "running")")
    }
}

private struct MonitorTaskSourceStatus: View {
    let hasTaskError: Bool
    let detecting: Bool

    var body: some View {
        HStack(spacing: 5) {
            Text("This Mac").foregroundStyle(.secondary)
            Circle().fill(hasTaskError ? .orange : (detecting ? .secondary : monitorAccent))
                .frame(width: 5, height: 5)
                .accessibilityHidden(true)
        }
        .font(.system(size: 11)).fixedSize()
        .help("Only tasks on this Mac are shown. Cloud tasks and tasks on other devices are not included.")
        .accessibilityElement(children: .combine)
        .accessibilityHint("Only tasks on this Mac are shown. Cloud tasks and tasks on other devices are not included.")
        .accessibilityIdentifier("monitor.taskSource")
    }
}

private struct TaskGroupCard: View {
    let group: TaskGroup
    let expansion: (String) -> Binding<Bool>

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(group.rows) { row in
                let indent = CGFloat(min(row.depth, 3)) * 10
                if row.id != group.rows.first?.id {
                    Divider().padding(.leading, 14 + indent).padding(.trailing, 14)
                }
                Group {
                    if let task = row.task {
                        TaskRow(task: task, isSubagent: row.isSubagent,
                                expanded: expansion(task.id))
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.reference.title).font(.system(size: 13, weight: .semibold))
                                .lineLimit(2).fixedSize(horizontal: false, vertical: true).help(row.reference.title)
                            Text("Parent task")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(14).padding(.leading, indent)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(row.parentTitle.map { L10n.text("\(row.reference.title), from \($0)") } ?? row.reference.title)
                .accessibilityIdentifier("monitor.task.\(row.id)")
            }
        }
        .monitorCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("monitor.task-group.\(group.id)")
    }
}
