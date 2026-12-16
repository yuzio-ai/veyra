import AppKit
import SwiftUI

@main
@MainActor
enum VeyraApp {
    static func main() {
        guard let options = AppArguments(Array(CommandLine.arguments.dropFirst())) else {
            FileHandle.standardError.write(Data("Veyra: unsupported or incomplete command-line arguments.\n".utf8))
            exit(64)
        }
        do { try Diagnostics.validatePreviewLease(options) }
        catch {
            FileHandle.standardError.write(Data("GUI preview fixture lease is unavailable.\n".utf8))
            exit(1)
        }
        let application = NSApplication.shared
        if case .focusHost(let directory, let lease) = options.mode {
            let host = KeyboardFocusFixtureHost(directory: directory, lease: lease)
            application.delegate = host
            withExtendedLifetime(host) { application.run() }
            return
        }
        let delegate = MonitorAppDelegate(options: options)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
final class MonitorAppDelegate: NSObject, NSApplicationDelegate {
    private var previewWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var menuBar: MenuBarController?
    private lazy var shortcuts = ShortcutStore(registrar: CarbonHotKeyRegistrar(), defaults: allowsGlobalShortcut ? .standard : nil)
    private let options: AppArguments
    private let allowsGlobalShortcut: Bool
    private let updates: UpdateStore

    init(options: AppArguments) {
        self.options = options
        allowsGlobalShortcut = options.allowsShortcut && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        switch options.mode {
        case .normal: updates = UpdateStore(defaults: .standard, networkEnabled: true)
        case .menu(let scenario): updates = UpdateStore.preview(scenario == .updateAvailable ? .available : .idle)
        default: updates = UpdateStore()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        var configuration = MenuBarController.Configuration()
        switch options.mode {
        case .diagnose:
            Diagnostics.run(network: options.network)
            return
        case .render(let directory):
            MonitorStore.shared.isPreview = true
            PreviewSupport.render(to: directory, options: options)
            return
        case .focusHost: return // Runs with its own delegate.
        case .menu(let scenario):
            configuration = PreviewSupport.menuConfiguration(for: scenario, options: options)
            if let appearance = configuration.appearance { NSApp.appearance = NSAppearance(named: appearance) }
            PreviewSupport.configure(MonitorStore.shared, scenario: scenario)
        case .normal:
            MonitorStore.shared.start()
            Task { await updates.checkAutomatically() }
            let center = NSWorkspace.shared.notificationCenter
            center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
            center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        }
        configureMainMenu()
        let controller = MenuBarController(store: MonitorStore.shared, updates: updates, configuration: configuration, openSettings: { [weak self] in
            self?.showSettings()
        })
        menuBar = controller
        shortcuts.onTrigger = { [weak self] in self?.menuBar?.toggle() }
        if allowsGlobalShortcut { shortcuts.start() }
        if options.showMenu {
            // Finish AppKit launch and attach the status button before the opt-in smoke test opens it.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                self?.menuBar?.show()
            }
        }
        if let url = options.capture { Diagnostics.captureNextMenu(controller, to: url) }
        if let url = options.exercise {
            Diagnostics.exerciseNextMenu(controller, to: url, configuration: configuration, exitAfterChecks: options.exitAfterChecks)
        }
        // Developer smoke-test entry point; shows the exact menu content using live data.
        if options.showPanel {
            let view = NSHostingView(rootView: MonitorPanel(store: MonitorStore.shared, updates: updates, openSettings: { [weak self] in self?.showSettings() }))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: PanelSizing.width, height: 1),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Veyra"
            window.contentView = view
            view.sizingOptions = [.intrinsicContentSize, .minSize, .maxSize]
            window.setContentSize(view.fittingSize)
            window.center(); window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            previewWindow = window
        }
    }
    @objc private func showSettings() {
        menuBar?.hide(restoringFocus: false)
        if settingsWindow == nil {
            let hosting = NSHostingView(rootView: MonitorSettings(store: MonitorStore.shared, updates: updates, shortcuts: shortcuts))
            let window = SettingsWindow.make(hosting: hosting, autosaveName: SettingsWindow.autosaveName)
            settingsWindow = window
        }
        if let settingsWindow { SettingsWindow.prepareForDisplay(settingsWindow) }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func configureMainMenu() {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let settings = appMenu.addItem(withTitle: L10n.text("Settings"), action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L10n.text("Quit Veyra"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menu.addItem(appItem)
        let editItem = NSMenuItem()
        editItem.title = L10n.text("Edit")
        let editMenu = NSMenu(title: editItem.title)
        editMenu.addItem(withTitle: L10n.text("Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: L10n.text("Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L10n.text("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L10n.text("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L10n.text("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L10n.text("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        menu.addItem(editItem)
        NSApp.mainMenu = menu
    }

    @objc private func willSleep(_ notification: Notification) {
        menuBar?.hide(restoringFocus: false)
        shortcuts.stop()
        MonitorStore.shared.sleep()
    }
    @objc private func didWake(_ notification: Notification) {
        MonitorStore.shared.wake()
        if allowsGlobalShortcut { shortcuts.start() }
    }
    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        shortcuts.stop()
        menuBar?.stop()
        MonitorStore.shared.stop()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
