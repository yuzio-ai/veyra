import SwiftUI

let monitorAccent = Color(nsColor: .systemGreen)

struct MonitorPanel: View {
    @Bindable var store: MonitorStore
    var updates: UpdateStore?
    var screenOverride: PanelScreenMetrics?
    var onSizingChange: ((PanelSizing) -> Void)?
    var openSettings: (() -> Void)?
    @State private var showUnknown = false
    @State private var expandedTaskIDs: Set<String> = []
    @State private var infoPresenter: TaskInfoPresenter
    @State private var contentHeight: CGFloat = 1
    @State private var headerHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0
    @State private var screen = PanelScreenMetrics(visibleHeight: 800)
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.monitorOpaquePreview) private var opaquePreview

    init(store: MonitorStore, updates: UpdateStore? = nil, screenOverride: PanelScreenMetrics? = nil,
         initiallyExpandedTaskIDs: Set<String> = [], initiallyShowUnknown: Bool = false,
         onSizingChange: ((PanelSizing) -> Void)? = nil, openSettings: (() -> Void)? = nil,
         infoPresenter: TaskInfoPresenter? = nil) {
        self.store = store
        self.updates = updates
        self.screenOverride = screenOverride
        self.onSizingChange = onSizingChange
        self.openSettings = openSettings
        _expandedTaskIDs = State(initialValue: initiallyExpandedTaskIDs)
        _infoPresenter = State(initialValue: infoPresenter ?? TaskInfoPresenter())
        _showUnknown = State(initialValue: initiallyShowUnknown)
    }

    var body: some View {
        VStack(spacing: 0) {
            MonitorPanelHeader(openSettings: { openSettings?() })
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { headerHeight = $0 }
                .accessibilityIdentifier("monitor.header")
            ScrollView {
                // Eager layout is intentional: measure the one real content tree,
                // including offscreen rows and disclosures, not a lazy estimate.
                VStack(alignment: .leading, spacing: 16) {
                    if store.showsQuota { QuotaSection(store: store) }
                    else if let warning = store.codexServiceWarning {
                        QuotaServiceNotice(message: warning, openSettings: openSettings)
                    }
                    TaskListView(store: store, showUnknown: $showUnknown, expandedTaskIDs: $expandedTaskIDs)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { contentHeight = $0 }
            }
            .frame(height: sizing.viewportHeight)
            .scrollDisabled(!sizing.isScrollable)
            .scrollBounceBehavior(.basedOnSize)
            .scrollClipDisabled(false)
            .clipShape(Rectangle())
            .accessibilityIdentifier("monitor.content")
            footer
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self, of: { ceil($0.size.height) }) { footerHeight = $0 }
                .accessibilityIdentifier("monitor.footer")
        }
        .frame(width: PanelSizing.width)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            if reduceTransparency || opaquePreview { Color(nsColor: .windowBackgroundColor) }
        }
        .background {
            PanelWindowReader(onChange: { screen = $0 }, onVisibilityChange: { visible in
                store.setPanelVisible(visible)
                if visible, !store.isPreview {
                    Task { await updates?.checkAutomatically() }
                }
            })
                .allowsHitTesting(false)
        }
        .environment(\.monitorPanelActive, store.panelVisible || store.isPreview)
        .environment(\.taskInfoPresenter, infoPresenter)
        .foregroundStyle(.primary)
        .onChange(of: sizing, initial: true) { _, value in onSizingChange?(value) }
        .onChange(of: store.tasks.map(\.id)) { _, ids in
            expandedTaskIDs.formIntersection(ids)
        }
        .onDisappear { infoPresenter.dismiss(restoringFocus: false) }
    }

    private var sizing: PanelSizing {
        PanelSizing(contentHeight: contentHeight, headerHeight: headerHeight, footerHeight: footerHeight,
                    screen: screenOverride ?? screen)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            if let release = updates?.availableRelease {
                HStack(spacing: 8) {
                    Text(L10n.text("New version available: \(release.version)"))
                        .font(.system(size: 11, weight: .medium)).monospacedDigit()
                    Spacer(minLength: 4)
                    UpdateDownloadLink(release: release).font(.system(size: 11))
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .accessibilityIdentifier("updates.banner")
            }
        }
    }
}

private struct QuotaServiceNotice: View {
    let message: String
    let openSettings: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Codex quota").font(.system(size: 13, weight: .semibold))
            Label(message, systemImage: "exclamationmark.circle")
                .font(.system(size: 11)).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            if let openSettings {
                Button("Open Settings…", action: openSettings).buttonStyle(.link)
                    .font(.system(size: 11))
                    .accessibilityIdentifier("monitor.quotaSettings")
            }
        }
        .accessibilityIdentifier("monitor.quotaServiceWarning")
    }
}

private struct MonitorPanelHeader: View {
    let openSettings: () -> Void

    var body: some View {
        HStack(spacing: 11) {
            VeyraIcon(size: 28)
            VeyraWordmark(width: 56)
            Spacer()
            MonitorPanelActions(openSettings: openSettings)
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)
    }
}

private struct MonitorPanelActions: View {
    let openSettings: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            MonitorActionButton(systemName: "gearshape", label: L10n.text("Settings"),
                                help: L10n.text("Settings"), identifier: "monitor.settings") {
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            }
            MonitorActionButton(systemName: "power", label: L10n.text("Quit Veyra"),
                                help: L10n.text("Quit Veyra"), identifier: "monitor.quit") {
                NSApplication.shared.terminate(nil)
            }
        }
        .foregroundStyle(.secondary)
    }
}

extension View {
    func monitorCard() -> some View {
        modifier(ControlCenterTile())
    }
}

private struct MonitorPanelActiveKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var monitorPanelActive: Bool {
        get { self[MonitorPanelActiveKey.self] }
        set { self[MonitorPanelActiveKey.self] = newValue }
    }
}

struct MonitorTimeline<Content: View>: View {
    let interval: TimeInterval
    var enabled = true
    var deadline: Date?
    @ViewBuilder var content: (Date) -> Content
    @Environment(\.monitorPanelActive) private var active
    @Environment(\.monitorReferenceDate) private var referenceDate
    var body: some View {
        if let referenceDate { content(referenceDate) }
        else if active && enabled {
            if let deadline { MonitorDeadlineTimeline(deadline: deadline, content: content) }
            else { TimelineView(.periodic(from: .now, by: interval)) { content($0.date) } }
        } else { content(.now) }
    }
}

/// Deadline contexts from TimelineView can arrive ahead of wall-clock time.
/// Sample the real time on appearance/change and wake once when the deadline expires.
private struct MonitorDeadlineTimeline<Content: View>: View {
    let deadline: Date
    @ViewBuilder var content: (Date) -> Content
    @State private var now = Date()

    var body: some View {
        content(now)
            .task(id: deadline) {
                now = Date()
                do {
                    while deadline > Date() {
                        try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                    }
                } catch { return }
                guard !Task.isCancelled else { return }
                now = Date()
            }
    }
}

struct MonitorSectionTitle: View {
    let title: LocalizedStringKey
    var body: some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
    }
}
