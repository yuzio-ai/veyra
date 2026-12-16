import AppKit
import SwiftUI

/// Native controls and numeric fixtures only. No global AX or external account data.
@MainActor
enum TaskInfoInteractionChecks {
    static func run(to directory: URL) async throws {
        let store = MonitorStore()
        PreviewSupport.configure(store, scenario: .apiCosts)
        store.tasks = Array(store.tasks.prefix(2))
        store.tasks[0].contextUsage = ContextWindowUsage(used: 180_100, window: 475_000,
                                                        recordedAt: PreviewSupport.referenceDate)
        store.tasks[0].sessionStatistics = TaskSessionStatistics(toolMilliseconds: 1_084_000,
            meanTTFTMilliseconds: 5_200, ttftSampleCount: 11)
        let presenter = TaskInfoPresenter()
        var sizing: PanelSizing?
        let host = NSHostingView(rootView: MonitorPanel(store: store,
            screenOverride: PanelScreenMetrics(visibleHeight: 1_200),
            onSizingChange: { sizing = $0 }, infoPresenter: presenter)
            .environment(\.monitorOpaquePreview, true)
            .environment(\.monitorReferenceDate, PreviewSupport.referenceDate))
        let window = InteractionTestSupport.window(for: host)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        defer { presenter.dismiss(restoringFocus: false); window.close() }

        func settle() async throws { try await InteractionTestSupport.settle(host, in: window) }
        func control(_ identifier: String) throws -> NSButton {
            guard let found = InteractionTestSupport.buttons(host).first(where: { $0.accessibilityIdentifier() == identifier }) else {
                throw InteractionCheckError.failed("missing control: " + identifier)
            }
            return found
        }
        try await settle()
        let context = try control("monitor.info.context.cost-single")
        let disclosure = try control("monitor.tokens.cost-single")
        let contextFrame = host.convert(context.bounds, from: context)
        let disclosureFrame = host.convert(disclosure.bounds, from: disclosure)
        try requireInteraction(host.isFlipped ? contextFrame.midY < disclosureFrame.midY : contextFrame.midY > disclosureFrame.midY,
                   "context precedes disclosure")
        let collapsedHeight = sizing?.contentHeight ?? 0
        try requireInteraction(window.makeFirstResponder(context), "info accepts keyboard focus")
        if let space = InteractionTestSupport.key(49, characters: " ", in: window) {
            context.keyDown(with: space)
        }
        try await settle()
        try requireInteraction(presenter.shownIdentifier == "monitor.info.context.cost-single", "context opens while collapsed")
        try requireInteraction(presenter.window?.isVisible == true, "real explanation popover visible")
        try requireInteraction(abs((sizing?.contentHeight ?? 0) - collapsedHeight) <= 1, "explanation does not resize card")
        context.cancelOperation(nil)
        try await settle()
        try requireInteraction(presenter.shownIdentifier == nil, "Escape closes explanation")
        try requireInteraction(window.firstResponder === context, "Escape restores trigger focus")
        try requireInteraction(window.isVisible, "Escape leaves containing window visible")
        guard let infoButton = context as? TaskInfoNativeButton else { throw InteractionCheckError.failed("missing info button type") }
        try requireInteraction(infoButton.usesKeyboardFocusAppearance, "keyboard open restores visible keyboard focus")

        // Exercise actual NSButton mouse tracking with a matching queued mouse-up.
        // A programmatic performClick alone cannot reproduce a lingering mouse highlight.
        let clickPoint = context.convert(NSPoint(x: context.bounds.midX, y: context.bounds.midY), to: nil)
        let timestamp = ProcessInfo.processInfo.systemUptime
        guard let mouseDown = NSEvent.mouseEvent(with: .leftMouseDown, location: clickPoint, modifierFlags: [],
            timestamp: timestamp, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1),
              let mouseUp = NSEvent.mouseEvent(with: .leftMouseUp, location: clickPoint, modifierFlags: [],
            timestamp: timestamp + 0.01, windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0) else {
            throw InteractionCheckError.failed("cannot construct mouse input")
        }
        NSApp.postEvent(mouseUp, atStart: true)
        infoButton.mouseDown(with: mouseDown)
        try await settle()
        try requireInteraction(presenter.shownIdentifier == "monitor.info.context.cost-single", "mouse opens explanation")
        infoButton.cancelOperation(nil)
        try await settle()
        try requireInteraction(presenter.shownIdentifier == nil, "mouse-origin explanation closes")
        try requireInteraction(window.firstResponder === context, "mouse origin still restores actionable focus")
        try requireInteraction(!infoButton.usesKeyboardFocusAppearance, "mouse origin leaves no keyboard ring")
        try requireInteraction(infoButton.state == .off && infoButton.cell?.isHighlighted != true, "mouse highlight clears after close")
        try PreviewSupport.saveBitmap(host, to: directory.appendingPathComponent("task-info-mouse-closed.png"))

        disclosure.performClick(nil)
        try await settle()
        let cost = try control("monitor.info.api-cost.cost-single")
        let tool = try control("monitor.info.tool-time.cost-single")
        cost.performClick(nil)
        try await settle()
        let oldInfoWindow = presenter.window
        tool.performClick(nil)
        try await settle()
        try requireInteraction(presenter.shownIdentifier == "monitor.info.tool-time.cost-single", "new field replaces explanation")
        try requireInteraction(oldInfoWindow?.isVisible != true, "only one explanation visible")
        disclosure.performClick(nil)
        try await settle()
        try requireInteraction(presenter.shownIdentifier == nil, "collapse closes removed field explanation")

        // Use the multi-model cost fixture to require a scrollable explanation.
        try control("monitor.tokens.cost-mixed").performClick(nil)
        try await settle()
        try control("monitor.info.api-cost.cost-mixed").performClick(nil)
        try await settle()
        try requireInteraction(presenter.window?.isVisible == true, "multi-model explanation visible")
        guard let infoView = presenter.window?.contentView, let infoScroll = InteractionTestSupport.scrollView(in: infoView),
              let document = infoScroll.documentView else { throw InteractionCheckError.failed("missing explanation scroll view") }
        let overflow = document.bounds.height - infoScroll.contentView.bounds.height
        try requireInteraction(overflow > 0, "multi-model explanation scrolls")
        infoScroll.contentView.scroll(to: NSPoint(x: 0, y: overflow))
        infoScroll.reflectScrolledClipView(infoScroll.contentView)
        try requireInteraction(infoScroll.contentView.bounds.origin.y > 0, "long explanation reaches lower details")
        try await settle()
        try presenter.saveContentPreview(to: directory.appendingPathComponent("task-info-multi-model.png"))
        let controller = presenter.contentController
        try requireInteraction(document.isFlipped, "explanation document uses top-origin coordinates")
        // Fixed long content lets the test assert an exact pixel offset in either language.
        let mixedButton = try control("monitor.info.api-cost.cost-mixed")
        guard case .recorded(var revised) = store.tasks[1].historySource else {
            throw InteractionCheckError.failed("missing recorded explanation fixture")
        }
        revised.lines += (0..<15).map { TaskAPICostLine(model: "fixture-model-\($0)", amountUSD: 1) }
        store.tasks[1].historySource = .recorded(revised)
        try await settle()
        infoScroll.contentView.scroll(to: NSPoint(x: 0, y: 200))
        infoScroll.reflectScrolledClipView(infoScroll.contentView)
        try requireInteraction(presenter.window?.makeFirstResponder(infoScroll) == true, "explanation scroll accepts focus")
        // NSScrollView may forward first-responder status to its document view.
        let focusedResponder = presenter.window?.firstResponder
        try requireInteraction(focusedResponder != nil, "explanation has a focused responder")
        revised.lines[0].amountUSD += 1
        store.tasks[1].contextUsage = ContextWindowUsage(used: 1, window: 100)
        store.tasks[1].historySource = .recorded(revised)
        try await settle()
        try requireInteraction(presenter.contentController === controller, "live update preserves controller")
        try requireInteraction(presenter.window?.contentView.flatMap { InteractionTestSupport.scrollView(in: $0) } === infoScroll, "live update preserves scroll view")
        try requireInteraction(infoScroll.documentView === document, "live update preserves hosting view")
        try requireInteraction(presenter.content?.details.first?.value == TaskAPICostText.amount(revised.total),
                   "live update shows the actual revised total")
        try requireInteraction(abs(infoScroll.contentView.bounds.minY - 200) <= 1, "live update preserves 200pt offset")
        try requireInteraction(presenter.window?.firstResponder === focusedResponder, "live update preserves keyboard focus")
        store.tasks[1].historySource = .recorded(TaskAPICostEstimate(lines: [
            TaskAPICostLine(model: "fixture-model", amountUSD: 1)
        ]))
        try await settle()
        let shortenedMaximum = max(0, document.bounds.height - infoScroll.contentView.bounds.height)
        try requireInteraction(abs(infoScroll.contentView.bounds.minY - min(200, shortenedMaximum)) <= 1,
                   "shortened explanation clamps offset")
        presenter.dismiss()
        mixedButton.performClick(nil)
        try await settle()
        try requireInteraction(presenter.window?.contentView.flatMap { InteractionTestSupport.scrollView(in: $0) }?.contentView.bounds.minY == 0,
                   "reopening starts at top")
        presenter.dismiss()
        try control("monitor.info.context.cost-single").performClick(nil)
        try await settle()
        store.tasks.removeAll { $0.id == "cost-single" }
        try await settle()
        try requireInteraction(presenter.shownIdentifier == nil, "removing task closes explanation")
        let remaining = try control("monitor.info.context.cost-mixed")
        remaining.performClick(nil)
        try await settle()
        window.close()
        try requireInteraction(presenter.shownIdentifier == nil, "closing parent window closes explanation")

        try JSONSerialization.data(withJSONObject: ["fixtureOnly": true,
            "passed": ["context-before-disclosure", "context-info-while-collapsed", "native-popover",
                       "keyboard-space-open", "no-parent-resize", "escape-close", "focus-restored", "one-explanation",
                       "keyboard-focus-visible", "native-mouse-open-close", "mouse-no-residual-ring", "mouse-highlight-cleared",
                       "collapse-cleanup", "long-explanation-scroll", "live-controller-preserved", "live-scroll-preserved",
                       "live-host-preserved", "live-data-driven-update", "live-offset-200pt", "live-focus-preserved", "short-content-clamp",
                       "reopen-at-top", "task-removal-cleanup", "parent-close-cleanup"]],
            options: [.prettyPrinted, .sortedKeys])
            .write(to: directory.appendingPathComponent("task-info-checks.json"))
        try await checkRefreshStates(to: directory)
    }

    /// Controlled readers suspend only the fixture's requests, so the loading
    /// transitions are deterministic and never touch session files.
    private static func checkRefreshStates(to directory: URL) async throws {
        let costs = TaskInfoFixtureReader<TaskAPICostEstimate>()
        let timings = TaskInfoFixtureReader<TaskSessionStatistics>()
        let presenter = TaskInfoPresenter()
        let source = directory.appendingPathComponent("unused-refresh-fixture.jsonl")
        func task(_ revision: Int, id: String = "refresh", url: URL? = nil) -> TaskSnapshot {
            TaskSnapshot(id: id, title: "Refresh fixture", model: "fixture-model", source: .desktop,
                parentID: nil, startedAt: nil, updatedAt: PreviewSupport.referenceDate.addingTimeInterval(Double(revision)),
                tokens: TokenUsage(total: Int64(revision)), activity: .running, historySource: .codex(url ?? source))
        }
        func root(_ task: TaskSnapshot, active: Bool = true) -> some View {
            VStack {
                TaskAPICostView(task: task, readEstimate: { _, _ in try await costs.read() })
                TaskSessionStatisticsView(task: task, readStatistics: { _, _ in try await timings.read() })
            }
            .padding(16).frame(width: 360)
            .environment(\.taskInfoPresenter, presenter).environment(\.monitorPanelActive, active)
        }
        let host = NSHostingView(rootView: root(task(1)))
        let window = InteractionTestSupport.window(for: host, width: 360, height: 160)
        window.makeKeyAndOrderFront(nil)
        defer { presenter.dismiss(restoringFocus: false); window.close() }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(200))
            host.layoutSubtreeIfNeeded()
        }
        func waitForReads() async throws {
            for _ in 0..<40 {
                if await costs.pendingCount == 1, await timings.pendingCount == 1 { return }
                try await Task.sleep(for: .milliseconds(25))
            }
            throw InteractionCheckError.failed("fixture readers did not receive the current requests")
        }
        func open(_ field: String, id: String = "refresh") throws {
            guard let button = InteractionTestSupport.buttons(host).first(where: {
                $0.accessibilityIdentifier() == "monitor.info.\(field).\(id)"
            }) else { throw InteractionCheckError.failed("missing refresh explanation button") }
            button.performClick(nil)
        }
        let estimate = TaskAPICostEstimate(lines: [TaskAPICostLine(model: "fixture-model", amountUSD: 1)])
        let updated = TaskAPICostEstimate(lines: [TaskAPICostLine(model: "fixture-model", amountUSD: 2)])
        let statistics = TaskSessionStatistics(toolMilliseconds: 1_000, meanTTFTMilliseconds: 1_000, ttftSampleCount: 7)
        let updatedStatistics = TaskSessionStatistics(toolMilliseconds: 2_000, meanTTFTMilliseconds: 2_000, ttftSampleCount: 11)
        // Enter and leave with the cost explanation open.
        func finishRecovery() async throws {
            await costs.finish(estimate); await timings.finish(statistics)
            try await settle()
            let model = TaskInfoDetail(label: "fixture-model", value: TaskAPICostText.amount(estimate.lines.first))
            try requireInteraction(presenter.content?.details.contains(model) == true && presenter.content?.isUpdating == false,
                       "recovered history publishes the new estimate")
            try open("first-token"); try await settle()
            try requireInteraction(presenter.content?.paragraphs.contains(TaskSessionText.basedOn(7)) == true
                && presenter.content?.isUpdating == false, "recovered history publishes the new samples")
            try open("api-cost"); try await settle()
        }
        try await waitForReads()
        try open("api-cost"); try await settle()
        try requireInteraction(presenter.content?.paragraphs.contains(L10n.text("Calculating…")) == true,
                   "first cost load shows calculating")
        try requireInteraction(presenter.content?.isUpdating == false, "first cost load has no previous result")
        try open("first-token"); try await settle()
        try requireInteraction(presenter.content?.paragraphs.contains(L10n.text("Timing samples unavailable")) == true,
                   "first timing load has no previous samples")
        await costs.finish(estimate); await timings.finish(statistics)
        try await settle()
        try requireInteraction(presenter.content?.paragraphs.contains(TaskSessionText.basedOn(7)) == true, "first timing result arrives")
        try open("api-cost"); try await settle()
        let oldDetails = presenter.content?.details
        host.rootView = root(task(2))
        try await waitForReads(); try await settle()
        try requireInteraction(presenter.content?.isUpdating == true && presenter.content?.details == oldDetails,
                   "cost refresh retains previous explanation with updating status")
        await costs.finish(updated); await timings.finish(updatedStatistics)
        try await settle()
        try requireInteraction(presenter.content?.isUpdating == false && presenter.content?.details != oldDetails,
                   "cost refresh replaces previous explanation")
        try open("first-token"); try await settle()
        host.rootView = root(task(3))
        try await waitForReads(); try await settle()
        try requireInteraction(presenter.content?.isUpdating == true
            && presenter.content?.paragraphs.contains(TaskSessionText.basedOn(11)) == true,
                   "timing refresh retains previous sample count with updating status")
        await costs.fail(); await timings.fail()
        try await settle()
        try requireInteraction(presenter.content?.isUpdating == false
            && presenter.content?.paragraphs.contains(TaskSessionText.basedOn(0)) == true,
                   "timing failure replaces previous samples")
        try open("api-cost"); try await settle()
        try requireInteraction(presenter.content?.paragraphs.contains(TaskAPICostIssue.historyUnreadable.text) == true
            && presenter.content?.details.count == 1, "cost failure replaces previous model rows")

        host.rootView = root(task(4))
        try await waitForReads()
        await costs.finish(estimate); await timings.finish(statistics)
        try await settle()
        var unreadable = task(4)
        unreadable.historySource = .unreadable
        host.rootView = root(unreadable)
        try await settle()
        try requireInteraction(presenter.content?.paragraphs.contains(TaskAPICostIssue.historyUnreadable.text) == true
            && presenter.content?.details.count == 1, "unreadable history replaces cost without a URL")
        try open("first-token"); try await settle()
        try requireInteraction(presenter.content?.paragraphs.contains(TaskSessionText.basedOn(0)) == true,
                   "unreadable history replaces timing without a URL")
        var preview = unreadable
        preview.sessionStatistics = updatedStatistics
        host.rootView = root(preview)
        try await settle()
        try requireInteraction(presenter.content?.paragraphs.contains(TaskSessionText.basedOn(11)) == true,
                   "explicit timing fixture supplies its own samples")
        let pending = await (costs.pendingCount, timings.pendingCount)
        try requireInteraction(pending == (0, 0), "unreadable history triggers no detail reads")
        host.rootView = root(task(4))
        try await waitForReads(); try await settle()
        try requireInteraction(presenter.content?.paragraphs.contains(L10n.text("Timing samples unavailable")) == true,
                   "restored history waits for fresh samples")
        try open("api-cost"); try await settle()
        try requireInteraction(presenter.content?.paragraphs.contains(L10n.text("Calculating…")) == true,
                   "restored history waits for a fresh estimate")
        try await finishRecovery()

        let otherSource = directory.appendingPathComponent("other-unused-source.jsonl")
        for intermediate in [unreadable, task(4, url: otherSource), task(4, id: "other-task")] {
            let before = await (costs.readCount, timings.readCount)
            for hidden in [task(4), intermediate, task(4)] {
                host.rootView = root(hidden, active: false)
                try await settle()
            }
            let after = await (costs.readCount, timings.readCount)
            try requireInteraction(before == after && presenter.shownIdentifier == nil, "hidden panel stays idle")
            host.rootView = root(task(4))
            try await waitForReads(); try await settle()
            try open("first-token"); try await settle()
            try requireInteraction(presenter.content?.paragraphs.contains(L10n.text("Timing samples unavailable")) == true
                && presenter.content?.isUpdating == false, "hidden change clears timing samples")
            try open("api-cost"); try await settle()
            try requireInteraction(presenter.content?.paragraphs.contains(L10n.text("Calculating…")) == true
                && presenter.content?.details.isEmpty == true, "hidden change clears cost estimate")
            try await finishRecovery()
        }
        host.rootView = root(task(5, url: otherSource))
        try await waitForReads(); try await settle()
        try requireInteraction(presenter.content?.details.isEmpty == true && presenter.content?.isUpdating == false,
                   "source change drops previous cost explanation")
        try open("first-token"); try await settle()
        try requireInteraction(presenter.content?.paragraphs.contains(TaskSessionText.basedOn(7)) == false,
                   "source change drops previous timing samples")
        await costs.finish(estimate); await timings.finish(statistics)
        try await settle()
        host.rootView = root(task(6, id: "other-task"))
        try await waitForReads(); try await settle()
        try requireInteraction(presenter.shownIdentifier == nil, "task identity change closes the old explanation")
        try open("api-cost", id: "other-task"); try await settle()
        try requireInteraction(presenter.content?.details.isEmpty == true && presenter.content?.isUpdating == false,
                   "task change drops previous cost explanation")
        try open("first-token", id: "other-task"); try await settle()
        try requireInteraction(presenter.content?.paragraphs.contains(TaskSessionText.basedOn(7)) == false,
                   "task change drops previous timing samples")
        await costs.finish(updated); await timings.finish(updatedStatistics)
        try await settle()
        try JSONSerialization.data(withJSONObject: ["fixtureOnly": true,
            "passed": ["initial-loading", "cost-refresh-retention", "cost-refresh-replacement",
                       "timing-refresh-retention", "failure-replacement", "unreadable-recovery",
                       "source-isolation", "task-isolation", "recovery-results", "timing-fixture",
                       "inactive-unreadable", "inactive-source-change", "inactive-task-change"]],
            options: [.prettyPrinted, .sortedKeys])
            .write(to: directory.appendingPathComponent("task-info-refresh-checks.json"))
    }
}

private actor TaskInfoFixtureReader<Value: Sendable> {
    private var pending: [UUID: CheckedContinuation<Value, Error>] = [:]
    var pendingCount: Int { pending.count }
    private(set) var readCount = 0

    func read() async throws -> Value {
        readCount += 1
        try Task.checkCancellation()
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { pending[id] = $0 }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }
    func finish(_ value: Value) {
        let requests = pending; pending.removeAll()
        for request in requests.values { request.resume(returning: value) }
    }
    func fail() {
        let requests = pending; pending.removeAll()
        for request in requests.values { request.resume(throwing: CocoaError(.fileReadUnknown)) }
    }
    private func cancel(_ id: UUID) { pending.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
}
