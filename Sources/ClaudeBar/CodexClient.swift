import Foundation

/// Reads Codex plan limits by asking the local Codex CLI (`codex app-server`).
/// Holds no state and never reads or writes Codex credentials: the CLI owns its own login.
struct CodexClient: Sendable {
    enum FetchError: Error, Equatable {
        case notLoggedIn(String)
        case launch(String)
        case timedOut
        /// The process closed its output before answering
        case closed
        case rpc(code: Int, message: String)
        case decode

        /// Technical text shown small under the plain-language message
        var detail: String {
            switch self {
            case .notLoggedIn(let message): return message
            case .launch(let message): return "couldn't start codex: \(message)"
            case .timedOut: return "codex app-server: no answer in time"
            case .closed: return "codex app-server exited without answering"
            case .rpc(let code, let message): return "codex app-server: \(message) (\(code))"
            case .decode: return "codex app-server: unexpected answer format"
            }
        }
    }

    let binary: URL
    var clientVersion = "dev"
    var timeout: TimeInterval = 20

    /// Blocking: call it from a detached task, never from the main actor.
    func fetchLimits() throws -> CodexLimits {
        let process = Process()
        let input = Pipe(), output = Pipe()
        process.executableURL = binary
        process.arguments = ["app-server"]
        process.environment = Self.environment(for: binary, base: ProcessInfo.processInfo.environment)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        do { try process.run() } catch { throw FetchError.launch(error.localizedDescription) }
        let stdin = input.fileHandleForWriting
        let stdout = output.fileHandleForReading
        defer {
            Self.stop(process, stdin: stdin)
            try? stdout.close()
        }

        // Without this, a CLI that exits early would kill ClaudeBar with SIGPIPE on write
        _ = fcntl(stdin.fileDescriptor, F_SETNOSIGPIPE, 1)
        do {
            try stdin.write(contentsOf: Self.requestLines(clientVersion: clientVersion))
        } catch { throw FetchError.closed }

        // stdin must stay open until the answer arrives: on EOF the server exits and the
        // rate limit response is lost.
        let fd = stdout.fileDescriptor
        let deadline = Date().addingTimeInterval(timeout)
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw FetchError.timedOut }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(remaining * 1000) + 1)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { throw FetchError.timedOut }
            let count = read(fd, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw FetchError.closed }
            pending.append(contentsOf: chunk[0..<count])
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[pending.startIndex..<newline])
                pending = Data(pending[pending.index(after: newline)...])
                if let limits = try Self.limits(fromLine: line) { return limits }
            }
        }
    }

    // MARK: - Protocol

    private static let limitsRequestID = 1

    static func requestLines(clientVersion: String) throws -> Data {
        let messages: [[String: Any]] = [
            ["id": 0, "method": "initialize",
             "params": ["clientInfo": ["name": "claudebar", "title": "ClaudeBar", "version": clientVersion]]],
            ["method": "initialized"],
            ["id": limitsRequestID, "method": "account/rateLimits/read"],
        ]
        var data = Data()
        for message in messages {
            data.append(try JSONSerialization.data(withJSONObject: message))
            data.append(0x0A)
        }
        return data
    }

    /// Returns nil for lines that aren't our answer (notifications, the initialize result)
    static func limits(fromLine line: Data) throws -> CodexLimits? {
        struct Envelope: Decodable {
            struct RPCError: Decodable { let code: Int; let message: String }
            let id: Int?
            /// Set on notifications and on the server's own requests, whose ids may match ours
            let method: String?
            let error: RPCError?
        }
        struct Reply: Decodable { let result: CodexLimits }

        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: line),
              let id = envelope.id, envelope.method == nil else { return nil }
        if let error = envelope.error {
            // There is no dedicated code for this; -32600 is used for other errors too
            if error.message.localizedCaseInsensitiveContains("authentication required") {
                throw FetchError.notLoggedIn(error.message)
            }
            throw FetchError.rpc(code: error.code, message: String(error.message.prefix(200)))
        }
        guard id == limitsRequestID else { return nil }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: line) else { throw FetchError.decode }
        return reply.result
    }

    // MARK: - Process

    private static func stop(_ process: Process, stdin: FileHandle) {
        try? stdin.close() // EOF is the clean way to stop the server
        DispatchQueue.global(qos: .utility).async {
            for _ in 0..<20 where process.isRunning { usleep(100_000) }
            if process.isRunning { process.terminate() }
            for _ in 0..<20 where process.isRunning { usleep(100_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// Menu bar apps get launchd's short PATH. The npm build of codex is a
    /// `#!/usr/bin/env node` script, so node has to be findable too; it normally sits
    /// next to codex.
    static func environment(for binary: URL, base: [String: String]) -> [String: String] {
        var environment = base
        let path = base["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = "\(binary.deletingLastPathComponent().path):/opt/homebrew/bin:/usr/local/bin:\(path)"
        return environment
    }

    static func locateBinary(
        override: String,
        home: String = NSHomeDirectory(),
        isExecutable: (String) -> Bool = isExecutableFile
    ) -> URL? {
        if !override.isEmpty {
            // A wrong override is an error to show, not a reason to run some other codex
            let path = (override as NSString).expandingTildeInPath
            return isExecutable(path) ? URL(fileURLWithPath: path) : nil
        }
        return ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin",
                "\(home)/.npm-global/bin", "\(home)/.volta/bin", "\(home)/.bun/bin"]
            .map { "\($0)/codex" }
            .first(where: isExecutable)
            .map { URL(fileURLWithPath: $0) }
    }

    /// nvm keeps codex under the node version, so we can't pick one, only see that it's there
    static func hasNvmInstall(home: String = NSHomeDirectory()) -> Bool {
        let root = "\(home)/.nvm/versions/node"
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        return versions.contains { isExecutableFile("\(root)/\($0)/bin/codex") }
    }

    /// FileManager calls a searchable directory executable too, so rule those out
    static func isExecutableFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }
}

/// The parts of the `account/rateLimits/read` result we show. Unknown fields are ignored.
struct CodexLimits: Decodable, Equatable, Sendable {
    struct Window: Decodable, Equatable, Sendable {
        let usedPercent: Double
        let windowDurationMins: Int?
        /// Unix time in seconds
        let resetsAt: Double?

        /// Allow for whole-second timestamps, delivery latency and clock skew.
        private static let provisionalTolerance: TimeInterval = 30

        /// At zero usage a nearly full window ahead suggests a provisional reset.
        func sessionBucket(at poll: Date) -> UsageBucket {
            guard usedPercent == 0, let minutes = windowDurationMins, minutes > 0,
                  let resetsAt,
                  resetsAt - poll.timeIntervalSince1970 >= Double(minutes) * 60 - Self.provisionalTolerance
            else { return bucket }
            return UsageBucket(utilization: 0, resetsAt: nil)
        }

        /// Same shape as Claude's buckets, so rows, reset texts and thresholds are shared
        var bucket: UsageBucket {
            UsageBucket(
                utilization: usedPercent,
                resetsAt: resetsAt.map { ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: $0)) }
            )
        }
    }

    struct Snapshot: Decodable, Equatable, Sendable {
        let primary: Window?
        let secondary: Window?
        let planType: String?
    }

    let rateLimits: Snapshot
    let rateLimitsByLimitId: [String: Snapshot]?
    /// Only compared, to notice a switch to another account
    let accountId: String?

    var snapshot: Snapshot { rateLimitsByLimitId?["codex"] ?? rateLimits }

    /// Told apart by length, not by position: a plan may report only a weekly window, as `primary`
    var session: Window? { windows.first { ($0.windowDurationMins ?? .max) <= 24 * 60 } }
    var weekly: Window? { windows.first { $0.windowDurationMins == 7 * 24 * 60 } }

    /// The number for the menu bar
    var menuBarPercent: Int? { MenuBarText.percent(session: session?.bucket, weekly: weekly?.bucket) }

    private var windows: [Window] { [snapshot.primary, snapshot.secondary].compactMap { $0 } }
}
