import AppKit

enum InteractionCheckError: Error { case failed(String) }

func requireInteraction(_ condition: Bool, _ name: String) throws {
    if !condition { throw InteractionCheckError.failed(name) }
}

/// Shared mechanics only. Each check owns activation, focus and window lifetime.
@MainActor
enum InteractionTestSupport {
    static func window(for view: NSView, width: CGFloat = PanelSizing.width, height: CGFloat = 1) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        return window
    }

    static func settle(_ host: NSView, in window: NSWindow, passes: Int = 5) async throws {
        for _ in 0..<passes {
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
            window.setContentSize(NSSize(width: PanelSizing.width, height: host.fittingSize.height))
        }
    }

    static func key(_ code: UInt16, characters: String, flags: NSEvent.ModifierFlags = [], in window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
    }

    static func buttons(_ view: NSView) -> [NSButton] {
        (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
    }

    static func scrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }
}
