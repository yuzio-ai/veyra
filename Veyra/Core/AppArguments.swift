import Foundation

/// Validate developer options before creating NSApplication or starting services.
struct AppArguments: Sendable {
    enum MenuScenario: String, CaseIterable, Sendable {
        case loading, empty, single, longTitle = "long-title", multiple, quotas, error, expanded, unknown
        case edgeCases = "edge-cases", taskProjects = "task-projects"
        case noQuota = "no-quota", cooldown
        case taskFamily = "task-family", familyExpanded = "family-expanded", familyContext = "family-context"
        case tokenBreakdown = "token-breakdown", tokenEdges = "token-edges"
        case apiCosts = "api-costs"
        case quotaRingLow = "quota-ring-low", quotaRingHigh = "quota-ring-high"
        case tasksOnly = "tasks-only", quotaOnly = "quota-only", noSources = "no-sources"
        case refreshing
        case updateAvailable = "update-available"
        case resetCredits = "reset-credits", resetCreditsExpired = "reset-credits-expired"
        case resetCreditsUnknown = "reset-credits-unknown", resetCreditsZero = "reset-credits-zero"
        case resetCreditsUnavailable = "reset-credits-unavailable", resetCreditsOverflow = "reset-credits-overflow"
        case resetCreditsOnly = "reset-credits-only"
        case planProLite = "plan-prolite", planBusiness = "plan-business", planEnterprise = "plan-enterprise"
        case planUnknown = "plan-unknown"
    }

    enum PreviewAppearance: String, CaseIterable, Sendable {
        case light, dark, lightIncreased = "light-increased", darkIncreased = "dark-increased"
    }

    enum Mode: Equatable, Sendable {
        case normal, diagnose, render(URL), menu(MenuScenario), focusHost(URL, lease: String)
    }

    let mode: Mode
    let appearance: PreviewAppearance?
    let lease: String?
    let capture: URL?
    let exercise: URL?
    private let options: Set<String>

    var network: Bool { options.contains("--network") }
    var showMenu: Bool { options.contains("--show-menu") }
    var showPanel: Bool { options.contains("--show-panel") }
    var exitAfterChecks: Bool { options.contains("--exit-after-menu-checks") }
    var reduceTransparency: Bool { options.contains("--preview-reduce-transparency") }
    var settingsOnly: Bool { options.contains("--preview-settings-only") }
    var exerciseSettings: Bool { options.contains("--exercise-settings") }
    var exerciseSettingsOnly: Bool { options.contains("--exercise-settings-only") }
    var allowsShortcut: Bool { mode == .normal && !showPanel && capture == nil }

    init?(_ arguments: [String]) {
        let flags: Set<String> = [
            "--diagnose", "--network", "--show-menu", "--show-panel",
            "--exit-after-menu-checks", "--preview-reduce-transparency", "--preview-settings-only",
            "--exercise-settings", "--exercise-settings-only"
        ]
        let valued: Set<String> = [
            "--render-previews", "--preview-menu", "--preview-appearance", "--capture-menu-to",
            "--exercise-menu-to", "--preview-lease", "--preview-focus-host"
        ]
        var supplied: Set<String> = [], values: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if flags.contains(argument) { supplied.insert(argument); index += 1; continue }
            if valued.contains(argument) {
                guard supplied.insert(argument).inserted,
                      index + 1 < arguments.count, !arguments[index + 1].isEmpty,
                      !arguments[index + 1].hasPrefix("-") else { return nil }
                values[argument] = arguments[index + 1]
                index += 2
                continue
            }
            // Foundation defaults and LaunchServices options use a single dash.
            // Reject unknown double-dash commands without echoing their values.
            if argument.hasPrefix("-"), !argument.hasPrefix("--"), argument.count > 1 {
                if argument.hasPrefix("-psn_") { index += 1; continue }
                guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") else { return nil }
                index += 2
                continue
            }
            return nil
        }
        let modes: Set<String> = ["--diagnose", "--render-previews", "--preview-menu", "--preview-focus-host"]
        guard supplied.intersection(modes).count <= 1 else { return nil }
        let renderModifiers: Set<String> = ["--preview-settings-only",
                                            "--exercise-settings", "--exercise-settings-only"]
        if !supplied.isDisjoint(with: renderModifiers), !supplied.contains("--render-previews") { return nil }
        let menuModifiers: Set<String> = ["--preview-appearance", "--preview-reduce-transparency",
                                          "--exercise-menu-to", "--exit-after-menu-checks"]
        if !supplied.isDisjoint(with: menuModifiers), !supplied.contains("--preview-menu") { return nil }
        if supplied.contains("--exit-after-menu-checks"), !supplied.contains("--exercise-menu-to") { return nil }
        if supplied.contains("--preview-focus-host"), !supplied.contains("--preview-lease") { return nil }
        if supplied.contains("--network"), !supplied.contains("--diagnose") { return nil }
        options = supplied
        lease = values["--preview-lease"]
        capture = values["--capture-menu-to"].map { URL(fileURLWithPath: $0) }
        exercise = values["--exercise-menu-to"].map { URL(fileURLWithPath: $0) }
        appearance = values["--preview-appearance"].flatMap(PreviewAppearance.init(rawValue:))
        if supplied.contains("--preview-appearance"), appearance == nil { return nil }
        if let directory = values["--preview-focus-host"], let lease {
            mode = .focusHost(URL(fileURLWithPath: directory), lease: lease)
        } else if let directory = values["--render-previews"] {
            mode = .render(URL(fileURLWithPath: directory))
        } else if let name = values["--preview-menu"] {
            guard let scenario = MenuScenario(rawValue: name) else { return nil }
            mode = .menu(scenario)
        } else {
            mode = supplied.contains("--diagnose") ? .diagnose : .normal
        }
    }
}
