import Darwin
import Foundation

struct ProcessEvidence: Sendable {
    let threadIDs: Set<String>
    let rolloutPaths: Set<String>
    let reliable: Bool
    private let canonicalPaths: Set<String>
    private let rolloutNames: Set<String>?

    init(threadIDs: Set<String> = [], rolloutPaths: Set<String> = [], reliable: Bool = true) {
        self.init(threadIDs: threadIDs, rolloutPaths: rolloutPaths,
                  canonicalPaths: Set(rolloutPaths.map(Self.canonical)), reliable: reliable)
    }

    private init(threadIDs: Set<String>, rolloutPaths: Set<String>, canonicalPaths: Set<String>, reliable: Bool) {
        self.threadIDs = threadIDs
        self.rolloutPaths = rolloutPaths
        self.canonicalPaths = canonicalPaths
        self.reliable = reliable
        // Only use a negative filename test when every spelling is understood.
        let paths = rolloutPaths.union(canonicalPaths)
        let names = paths.compactMap(Self.rolloutName)
        rolloutNames = names.count == paths.count ? Set(names) : nil
    }

    private static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private static func rolloutName(_ path: String) -> String? {
        guard let slash = path.lastIndex(of: "/") else { return nil }
        let name = path[path.index(after: slash)...]
        guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl"), name.utf8.count > "rollout-.jsonl".utf8.count,
              name.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        return name.lowercased()
    }

    func matches(threadID: String, path: String) -> Bool {
        if threadIDs.contains(threadID) { return true }
        guard !rolloutPaths.isEmpty else { return false }
        if rolloutPaths.contains(path) || canonicalPaths.contains(path) { return true }
        if let rolloutNames, let name = Self.rolloutName(path), !rolloutNames.contains(name) {
            // A directory alias preserves the leaf. A file symlink can change it,
            // so check the leaf without following it and fall back on any error.
            var info = stat()
            if lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG { return false }
        }
        let resolved = Self.canonical(path)
        return canonicalPaths.contains(resolved) || rolloutPaths.contains(resolved)
    }

    static func parse(_ text: String, home: URL) -> ProcessEvidence {
        var ids: Set<String> = [], paths: Set<String> = [], canonicalPaths: Set<String> = []
        var codexProcess = false
        let roots = Set([home.path, home.standardizedFileURL.resolvingSymlinksInPath().path])
        let prefixes = roots.map { $0 == "/" ? "/" : $0 + "/" }
        let sessions = prefixes.flatMap { [$0 + "sessions/", $0 + "archived_sessions/"] }
        let locks = prefixes.map { $0 + "thread-writer-locks/" }
        for line in text.split(separator: "\n") {
            if line.first == "p" { codexProcess = false }
            if line.first == "c" {
                let command = String(line.dropFirst()).lowercased()
                codexProcess = command == "codex" || (command.hasPrefix("codex-") && !command.contains("host"))
            }
            guard line.first == "n", codexProcess else { continue }
            let path = String(line.dropFirst())
            guard path.hasSuffix(".lock") || path.hasSuffix(".jsonl") else { continue }
            let resolved = canonical(path)
            guard prefixes.contains(where: resolved.hasPrefix) else { continue }
            // Preserve the accepted raw spelling alongside Foundation's /private aliases.
            let accepted = prefixes.contains(where: path.hasPrefix) ? path : resolved
            if accepted.hasSuffix(".lock") {
                // A nested home or a link to a different task's lock is not evidence.
                let name = URL(fileURLWithPath: accepted).lastPathComponent
                guard locks.contains(where: { accepted == $0 + name }),
                      locks.contains(where: { resolved == $0 + name }) else { continue }
                let id = String(name.dropLast(".lock".count))
                if UUID(uuidString: id) != nil { ids.insert(id) }
            } else if accepted.hasSuffix(".jsonl"), resolved.hasSuffix(".jsonl"),
                      sessions.contains(where: accepted.hasPrefix), sessions.contains(where: resolved.hasPrefix) {
                paths.insert(accepted)
                canonicalPaths.insert(resolved)
            }
        }
        return ProcessEvidence(threadIDs: ids, rolloutPaths: paths, canonicalPaths: canonicalPaths, reliable: true)
    }

    static func collect(home: URL) async -> ProcessEvidence {
        await Task.detached(priority: .utility) {
            let process = Process(), pipe = Pipe(), errorPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            process.arguments = ["-nP", "-Fpcn", "-c", "codex"]
            process.standardOutput = pipe
            process.standardError = errorPipe
            do {
                try process.run()
                let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3, execute: watchdog)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit(); watchdog.cancel()
                let errors = errorPipe.fileHandleForReading.readDataToEndOfFile()
                guard process.terminationStatus == 0 || (process.terminationStatus == 1 && errors.isEmpty) else {
                    return ProcessEvidence(reliable: false)
                }
                return parse(String(decoding: data, as: UTF8.self), home: home)
            } catch { return ProcessEvidence(reliable: false) }
        }.value
    }
}
