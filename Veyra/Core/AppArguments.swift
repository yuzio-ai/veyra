import Foundation

/// Validate options before creating NSApplication or starting services.
struct AppArguments: Sendable {
    enum Mode: Equatable, Sendable {
        case normal
        #if DEBUG
        case diagnose
        #endif
    }

    let mode: Mode
    #if DEBUG
    let network: Bool
    #endif

    init?(_ arguments: [String]) {
        #if DEBUG
        let flags: Set<String> = ["--diagnose", "--network"]
        var supplied: Set<String> = []
        #endif
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            #if DEBUG
            if flags.contains(argument) {
                guard supplied.insert(argument).inserted else { return nil }
                index += 1
                continue
            }
            #endif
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
        #if DEBUG
        if supplied.contains("--network"), !supplied.contains("--diagnose") { return nil }
        network = supplied.contains("--network")
        mode = supplied.contains("--diagnose") ? .diagnose : .normal
        #else
        mode = .normal
        #endif
    }
}
