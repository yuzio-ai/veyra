import SwiftUI

struct QuotaSection: View {
    let store: MonitorStore

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                MonitorSectionTitle(title: "Codex quota")
                    .help(store.runningCount == 0 ? L10n.text("Auto sync every hour while idle") : L10n.text("Auto sync every minute while tasks run"))
                if let plan = store.quota.account?.planDisplayName {
                    Text(plan).font(.system(size: 9, weight: .semibold, design: .rounded))
                        .tracking(0.5).lineLimit(1).help(plan)
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(.primary.opacity(0.08), in: Capsule()).foregroundStyle(.secondary)
                }
                if store.quotaBusy {
                    ProgressView().controlSize(.small).scaleEffect(0.8)
                        .frame(width: 14, height: 14)
                        .accessibilityLabel("Syncing quota online")
                        .accessibilityIdentifier("monitor.quotaProgress")
                }
                Spacer()
                MonitorTimeline(interval: 1, enabled: store.nextCalibrationAt != nil, deadline: store.nextCalibrationAt) { now in
                    HStack(spacing: 7) {
                        if let next = store.nextCalibrationAt, next > now {
                            Text(L10n.text("Sync after \(next.formatted(date: .omitted, time: .standard))"))
                                .font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary)
                        }
                        MonitorActionButton(systemName: "arrow.clockwise", label: L10n.text("Sync quota"),
                                            help: L10n.text("Sync quota online"), identifier: "monitor.calibrate") {
                            Task { await store.calibrateQuota() }
                        }
                        .disabled(store.quotaBusy || store.nextCalibrationAt.map { now < $0 } == true)
                    }
                }
            }
            if let snapshot = store.quota.snapshot, !snapshot.windows.isEmpty {
                let bucketIDs = snapshot.windows.reduce(into: [String]()) { ids, window in
                    if !ids.contains(window.bucketID) { ids.append(window.bucketID) }
                }
                ForEach(bucketIDs, id: \.self) { id in
                    let windows = snapshot.windows.filter { $0.bucketID == id }
                    VStack(alignment: .leading, spacing: 10) {
                        if id != "codex" {
                            Text(windows.first?.bucketName ?? id)
                                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.primary)
                        }
                        VStack(spacing: 12) {
                            ForEach(windows) { window in
                                if window.id != windows.first?.id {
                                    Divider().accessibilityHidden(true)
                                }
                                QuotaWindowView(window: window)
                            }
                        }
                    }
                    .padding(14).monitorCard()
                }
            } else if store.quotaBusy {
                HStack(spacing: 9) {
                    ProgressView().controlSize(.small)
                    Text("Syncing quota online…").font(.system(size: 12)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 56).monitorCard()
            } else {
                Text("No online quota data").font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44).monitorCard()
            }
            ResetCreditsCard(snapshot: store.quota.resetCredits, isLoading: store.quotaBusy)
        }
    }
}

private struct QuotaWindowView: View {
    let window: QuotaWindow
    @Environment(\.locale) private var locale
    @Environment(\.monitorReferenceDate) private var referenceDate

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 0) {
                Text(window.durationTitle)
                    .font(.system(size: 13, weight: .medium)).monospacedDigit()
                Spacer(minLength: 8)
                resetLabel
            }
            .frame(minHeight: 56, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            QuotaRingView(remainingPercent: window.remainingPercent)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("monitor.quota.\(window.id)")
    }

    private var resetLabel: some View {
        Group {
            if let reset = window.resetsAt {
                MonitorTimeline(interval: 30) { now in
                    Text(reset > (referenceDate ?? now) ? L10n.text("Resets \(reset.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)))") : L10n.text("Reset due · Awaiting update"))
                }
            } else {
                Text("Reset time unavailable")
            }
        }
        .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
    }
}

private struct QuotaRingView: View {
    let remainingPercent: Double?

    private var tint: Color {
        guard let remaining = remainingPercent else { return .secondary }
        return remaining < 10 ? .red : remaining < 30 ? .orange : monitorAccent
    }

    var body: some View {
        ZStack {
            Circle().strokeBorder(tint.opacity(0.12), lineWidth: 5)
            if let remaining = remainingPercent, remaining > 0 {
                Circle().inset(by: 2.5)
                    .trim(from: 0, to: remaining / 100)
                    .stroke(tint, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            Text(DisplayFormat.percent(remainingPercent))
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .monospacedDigit().foregroundStyle(tint)
                .fixedSize()
        }
        .frame(width: 56, height: 56)
        .accessibilityElement(children: .ignore)
        // Keep the percentage in the label so the combined quota row retains it.
        .accessibilityLabel(remainingPercent == nil ? L10n.text("Remaining quota unavailable") : L10n.text("Remaining quota \(DisplayFormat.percent(remainingPercent))"))
    }
}

private struct ResetCreditsCard: View {
    let snapshot: ResetCreditsSnapshot?
    let isLoading: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        MonitorTimeline(interval: 1, enabled: snapshot?.credits.contains { $0.expiresAt != nil } == true) { now in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Available resets").font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 8)
                    Text(snapshot?.totalLabel(at: now) ?? "—")
                        .font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                        .accessibilityIdentifier("monitor.resetCredits.total")
                }
                .accessibilityElement(children: .combine)
                if let snapshot {
                    ForEach(snapshot.expiryGroups) { group in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(L10n.resetCount(Int64(group.count))).monospacedDigit().fixedSize()
                            Spacer(minLength: 0)
                            expiryLabel(group, at: now)
                                .monospacedDigit()
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .accessibilityElement(children: .combine)
                    }
                    if snapshot.availableCount == nil {
                        detail(L10n.text("Unavailable"))
                    } else if snapshot.hasIncompleteDetails {
                        detail(L10n.text("Some expiry details are unavailable"))
                    }
                } else {
                    detail(isLoading ? L10n.text("Syncing online…") : L10n.text("Sync quota to view"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14).monitorCard()
            .accessibilityIdentifier("monitor.resetCredits")
        }
    }

    @ViewBuilder
    private func expiryLabel(_ group: ResetCreditsSnapshot.ExpiryGroup, at now: Date) -> some View {
        if let expiry = group.expiresAt {
            Text(group.isExpired(at: now) ? L10n.text("Expired · Sync needed") : L10n.text("Expires \(expiry.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)))"))
                .help(L10n.text("Expires: \(expiry.formatted(Date.FormatStyle(date: .abbreviated, time: .standard).locale(locale)))"))
        } else {
            Text("Unknown expiry")
        }
    }

    private func detail(_ text: String) -> some View {
        Text(text).font(.system(size: 10)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
