import Darwin
import Foundation
import os

/// Single-shot sidecar RPC client; never attaches, resumes, or writes a Codex task.
struct AppServerClient: Sendable {
    private let requestTimeout: Duration
    private let clientVersion: String

    init(requestTimeout: Duration = .seconds(25),
         clientVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown") {
        self.requestTimeout = requestTimeout
        self.clientVersion = clientVersion
    }

    func fetch(location: CodexLocation) async -> QuotaRefresh {
        var account: AccountSnapshot?
        var didRequestQuota = false
        do {
            guard let executable = location.executable,
                  FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw QuotaFailure.missingExecutable
            }
            guard FileManager.default.fileExists(atPath: location.home.path) else {
                throw QuotaFailure.missingHome
            }

            let child = Process(), stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
            // Suppress SIGPIPE only on our write descriptor; EPIPE must be a recoverable error.
            guard fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw QuotaFailure.launchFailed
            }
            child.executableURL = executable
            child.arguments = ["app-server", "--stdio"]
            child.currentDirectoryURL = location.home
            var environment = ProcessInfo.processInfo.environment
            environment["CODEX_HOME"] = location.home.path
            child.environment = environment
            child.standardInput = stdinPipe
            child.standardOutput = stdoutPipe
            child.standardError = stderrPipe

            let (stream, continuation) = AsyncStream<Data>.makeStream()
            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(data)
                }
            }
            // Drain diagnostics, but never persist raw CLI output or credentials.
            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                if handle.availableData.isEmpty { handle.readabilityHandler = nil }
            }
            defer {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                continuation.finish()
                try? stdinPipe.fileHandleForWriting.close()
                if child.isRunning { child.terminate() }
            }

            do { try child.run() } catch { throw QuotaFailure.launchFailed }

            let stdin = stdinPipe.fileHandleForWriting
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            var iterator = stream.makeAsyncIterator()
            var buffer = Data()
            var nextID: Int64 = 0

            func send(_ message: JSONValue) throws {
                var data = try encoder.encode(message)
                data.append(0x0a)
                do { try stdin.write(contentsOf: data) }
                catch { throw QuotaFailure.disconnected }
            }

            func request(_ method: String, params: JSONValue? = nil) async throws -> JSONValue {
                nextID += 1
                let id = nextID
                var message: [String: JSONValue] = ["id": .number(Double(id)), "method": .string(method)]
                if let params { message["params"] = params }

                let timedOut = OSAllocatedUnfairLock(initialState: false)
                let watchdog = Task { [requestTimeout] in
                    do { try await Task.sleep(for: requestTimeout) } catch { return }
                    timedOut.withLock { $0 = true }
                    continuation.finish()
                }
                defer { watchdog.cancel() }

                try send(.object(message))
                while true {
                    if let newline = buffer.firstIndex(of: 0x0a) {
                        let line = Data(buffer[..<newline])
                        buffer.removeSubrange(...newline)
                        guard let value = try? JSONValue.decode(line), let object = value.object else {
                            throw QuotaFailure.protocolError
                        }
                        guard value["id"].integer == id else { continue }
                        if value["error"].object != nil {
                            // Neither message nor data is retained: both can contain private account data.
                            throw QuotaFailureDetails(rpcError: value["error"])
                        }
                        if object["result"] != nil { return value["result"] }
                        throw QuotaFailure.protocolError
                    }
                    guard let chunk = await iterator.next() else {
                        throw timedOut.withLock { $0 } ? QuotaFailure.timeout : QuotaFailure.disconnected
                    }
                    buffer.append(chunk)
                    if buffer.count > 8 * 1_024 * 1_024 { throw QuotaFailure.protocolError }
                }
            }

            _ = try await request("initialize", params: .object([
                "clientInfo": .object(["name": .string("veyra"), "title": .string("Veyra"), "version": .string(clientVersion)]),
                "capabilities": .object(["experimentalApi": .bool(false)])
            ]))
            try send(.object(["method": .string("initialized")]))

            let auth = try await request("account/read", params: .object(["refreshToken": .bool(false)]))
            guard auth["account"].object != nil else {
                return QuotaRefresh(error: .notLoggedIn, invalidatePrevious: true)
            }
            let rawAccount = auth["account"]
            account = AccountSnapshot(json: rawAccount)
            guard account?.authType == "chatgpt" || account?.authType == "chatgptAuthTokens" else {
                return QuotaRefresh(account: account, error: .unsupportedAuthentication, invalidatePrevious: true)
            }
            didRequestQuota = true
            let data = try await request("account/rateLimits/read")
            let snapshot = QuotaSnapshot.parse(data)
            account = AccountSnapshot(json: rawAccount, accountID: snapshot.accountID)
            return QuotaRefresh(account: account, snapshot: snapshot,
                                error: snapshot.windows.isEmpty ? .noQuotaWindows : nil,
                                didRequestQuota: true)
        } catch {
            let details = error as? QuotaFailureDetails
            return QuotaRefresh(account: account, error: details?.category ?? .classify(error),
                                failureDetails: details, didRequestQuota: didRequestQuota)
        }
    }

    static func authenticationStamp(at home: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: home.appendingPathComponent("auth.json").path)
        let modified = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(attrs?[.systemFileNumber] ?? "missing"):\(modified):\(attrs?[.size] ?? 0)"
    }
}
