import AppKit
import SwiftUI

struct ControlCenterTile: ViewModifier {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let increasedContrast = contrast == .increased
        content
            .background {
                if reduceTransparency {
                    shape.fill(Color(nsColor: .controlBackgroundColor))
                } else {
                    // The system owns the popover material; scrolling cards use
                    // vibrant fill and a semantic separator, never another glass layer.
                    shape.fill(.quaternary)
                }
            }
            .overlay {
                shape.strokeBorder(increasedContrast ? Color.primary : Color(nsColor: .separatorColor),
                                   lineWidth: increasedContrast ? 1 : 1 / max(1, displayScale))
                    .allowsHitTesting(false)
            }
    }
}

/// Borderless native controls keep AppKit focus and keyboard dispatch inside the popover.
struct MonitorActionButton: NSViewRepresentable {
    let systemName: String
    let label: String
    let help: String
    let identifier: String
    var action: @MainActor () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast

    func makeNSView(context: Context) -> MonitorNativeButton {
        MonitorNativeButton(style: .action)
    }

    func updateNSView(_ button: MonitorNativeButton, context: Context) {
        button.onAction = { _ in action() }
        button.image = NSImage(systemSymbolName: systemName, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .medium))
        button.isEnabled = isEnabled
        button.increasedContrast = contrast == .increased
        button.toolTip = help
        button.setAccessibilityLabel(label)
        button.setAccessibilityIdentifier(identifier)
        button.needsDisplay = true
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MonitorNativeButton, context: Context) -> CGSize? {
        CGSize(width: 28, height: 28)
    }
}

@MainActor
protocol MonitorMenuDismissalHandling: AnyObject {
    func dismissMenu()
}

/// Shared AppKit button bridging action, info, and disclosure controls inside the popover.
final class MonitorNativeButton: NSButton {
    enum Style { case action, info, disclosure }

    let style: Style
    var onAction: (@MainActor (MonitorNativeButton) -> Void)?
    var onCancel: (@MainActor () -> Bool)?
    var onDismantle: (@MainActor (MonitorNativeButton) -> Void)?
    var increasedContrast = false
    var spokenValue = ""
    private(set) var usesKeyboardFocusAppearance = false
    private var hovered = false
    private var hoverTracking: NSTrackingArea?

    init(style: Style) {
        self.style = style
        super.init(frame: .zero)
        title = ""
        target = self
        action = #selector(handleAction)
        isBordered = false
        switch style {
        case .action:
            bezelStyle = .regularSquare
            imagePosition = .imageOnly
            focusRingType = .none
            (cell as? NSButtonCell)?.highlightsBy = []
        case .info:
            setButtonType(.momentaryPushIn)
            imagePosition = .imageOnly
            focusRingType = .none
            (cell as? NSButtonCell)?.highlightsBy = []
        case .disclosure:
            isTransparent = true
            focusRingType = .exterior
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func handleAction() {
        guard isEnabled else { return }
        onAction?(self)
    }

    override var intrinsicContentSize: NSSize {
        switch style {
        case .action: NSSize(width: 28, height: 28)
        case .info: NSSize(width: 18, height: 18)
        case .disclosure: super.intrinsicContentSize
        }
    }

    override var alignmentRectInsets: NSEdgeInsets {
        style == .action ? NSEdgeInsets() : super.alignmentRectInsets
    }

    override var acceptsFirstResponder: Bool {
        style == .disclosure ? true : isEnabled
    }

    override func accessibilityValue() -> Any? {
        style == .disclosure ? spokenValue : super.accessibilityValue()
    }

    func setKeyboardFocusAppearance(_ visible: Bool) {
        usesKeyboardFocusAppearance = visible
        needsDisplay = true
    }

    func clearTransientHighlight() {
        highlight(false)
        state = .off
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if style == .info, accepted, NSApp.currentEvent?.type == .keyDown {
            setKeyboardFocusAppearance(true)
        } else if style == .action {
            needsDisplay = true
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if style == .info, resigned {
            setKeyboardFocusAppearance(false)
        } else if style == .action {
            needsDisplay = true
        }
        return resigned
    }

    override func updateTrackingAreas() {
        if style == .action {
            if let hoverTracking { removeTrackingArea(hoverTracking) }
            let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                          owner: self, userInfo: nil)
            addTrackingArea(tracking)
            hoverTracking = tracking
        }
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        guard style == .action else { return super.mouseEntered(with: event) }
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        guard style == .action else { return super.mouseExited(with: event) }
        hovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        if style == .info {
            setKeyboardFocusAppearance(false)
            defer { clearTransientHighlight() }
            super.mouseDown(with: event)
        } else {
            super.mouseDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if style == .action, isEnabled, hovered || cell?.isHighlighted == true {
            let pressed = cell?.isHighlighted == true
            let opacity = pressed ? (increasedContrast ? 0.22 : 0.12) : (increasedContrast ? 0.14 : 0.07)
            NSColor.labelColor.withAlphaComponent(opacity).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        super.draw(dirtyRect)
        guard isEnabled, window?.isKeyWindow == true, window?.firstResponder === self else { return }
        switch style {
        case .action:
            // Borderless cells omit their ring when Full Keyboard Access is off.
            // Keep programmatically focused controls visible in that mode too.
            NSColor.keyboardFocusIndicatorColor.setStroke()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 5, yRadius: 5)
            ring.lineWidth = 2
            ring.stroke()
        case .info where usesKeyboardFocusAppearance:
            NSColor.keyboardFocusIndicatorColor.setStroke()
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1))
            ring.lineWidth = 1.5
            ring.stroke()
        case .info, .disclosure:
            break
        }
    }

    /// Route Escape through a custom handler or the menu owner before AppKit closes its transient popover.
    override func cancelOperation(_ sender: Any?) {
        if onCancel?() == true { return }
        var responder = nextResponder
        while let current = responder {
            if let owner = current as? any MonitorMenuDismissalHandling {
                owner.dismissMenu()
                return
            }
            responder = current.nextResponder
        }
        if let owner = window?.contentViewController as? any MonitorMenuDismissalHandling {
            owner.dismissMenu()
        } else {
            super.cancelOperation(sender)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            cancelOperation(nil)
        } else if event.keyCode == 49 || event.keyCode == 36 {
            guard isEnabled, !event.isARepeat else { return }
            if style == .info { setKeyboardFocusAppearance(true) }
            performClick(nil)
            if style == .info { clearTransientHighlight() }
        } else {
            super.keyDown(with: event)
        }
    }
}
