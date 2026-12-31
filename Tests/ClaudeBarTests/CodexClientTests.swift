import XCTest
@testable import ClaudeBar

final class CodexClientTests: XCTestCase {
    func testSessionCountdownUsesReportedDuration() {
        func session(_ used: Double, delay: TimeInterval) -> UsageBucket {
            CodexLimits.Window(usedPercent: used, windowDurationMins: 90, resetsAt: 1000 + 5400)
                .sessionBucket(at: Date(timeIntervalSince1970: 1000 + delay))
        }
        XCTAssertNil(session(0, delay: 0).resetDate)
        XCTAssertNil(session(0, delay: 0.9 + 0.5).resetDate) // truncation plus delivery
        XCTAssertNil(session(0, delay: 30).resetDate)
        XCTAssertNotNil(session(0, delay: 30.1).resetDate)
        XCTAssertNotNil(session(0.1, delay: 1.4).resetDate)
    }

    /// Captured from codex-cli 0.179.0 on macOS, signed in with ChatGPT (account id replaced)
    private static let realReply = #"{"id":1,"result":{"ordinaryUsageAllowed":true,"rateLimits":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":21,"windowDurationMins":300,"resetsAt":1798086353},"secondary":{"usedPercent":98,"windowDurationMins":10080,"resetsAt":1798335070},"credits":{"hasCredits":false,"unlimited":false,"balance":"0"},"individualLimit":null,"spendControlReached":false,"planType":"plus","rateLimitReachedType":null},"rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":null,"normalModelSlug":null,"primary":{"usedPercent":21,"windowDurationMins":300,"resetsAt":1798086353},"secondary":{"usedPercent":98,"windowDurationMins":10080,"resetsAt":1798335070},"credits":{"hasCredits":false,"unlimited":false,"balance":"0"},"individualLimit":null,"spendControlReached":false,"planType":"plus","rateLimitReachedType":null}},"rateLimitResetCredits":{"availableCount":0,"credits":[]},"accountId":"00000000-0000-0000-0000-000000000000","rateLimitUpsell":null}}"#

    private func parse(_ line: String) throws -> CodexLimits? {
        try CodexClient.limits(fromLine: Data(line.utf8))
    }

    // MARK: - limits(fromLine:)

    func testRealReply() throws {
        let limits = try XCTUnwrap(parse(Self.realReply))
        XCTAssertEqual(limits.session?.bucket.percent, 21)
        XCTAssertEqual(limits.weekly?.bucket.percent, 98)
        XCTAssertEqual(limits.menuBarPercent, 21)
        XCTAssertEqual(limits.accountId, "00000000-0000-0000-0000-000000000000")
        XCTAssertEqual(limits.snapshot.planType, "plus")
        // Seconds, not milliseconds
        XCTAssertEqual(limits.session?.bucket.resetDate, Date(timeIntervalSince1970: 1_798_086_353))
    }

    func testOtherMessagesAreSkipped() throws {
        XCTAssertNil(try parse(#"{"method":"remoteControl/status/changed","params":{"status":"disabled"}}"#))
        XCTAssertNil(try parse(#"{"id":0,"result":{"userAgent":"claudebar/0.179.0"}}"#))
        // A request from the server may use the same id as ours
        XCTAssertNil(try parse(#"{"id":1,"method":"some/request","params":{}}"#))
        XCTAssertNil(try parse("not json"))
    }

    func testLoginErrors() {
        for message in ["codex account authentication required to read rate limits",
                        "chatgpt authentication required to read rate limits"] {
            XCTAssertThrowsError(try parse(#"{"error":{"code":-32600,"message":"\#(message)"},"id":1}"#)) {
                XCTAssertEqual($0 as? CodexClient.FetchError, .notLoggedIn(message))
            }
        }
    }

    func testOtherErrorIsNotALoginProblem() {
        XCTAssertThrowsError(try parse(#"{"error":{"code":-32600,"message":"Invalid request"},"id":1}"#)) {
            XCTAssertEqual($0 as? CodexClient.FetchError, .rpc(code: -32600, message: "Invalid request"))
        }
    }

    func testNullWindows() throws {
        let limits = try XCTUnwrap(parse(#"{"id":1,"result":{"rateLimits":{"primary":null,"secondary":null,"planType":null},"rateLimitsByLimitId":null}}"#))
        XCTAssertNil(limits.session)
        XCTAssertNil(limits.weekly)
        XCTAssertNil(limits.menuBarPercent)
    }

    func testMenuBarPercentIs100WhenTheWeekIsUsedUp() throws {
        let limits = try XCTUnwrap(parse(#"{"id":1,"result":{"rateLimits":{"primary":{"usedPercent":0,"windowDurationMins":300},"secondary":{"usedPercent":100,"windowDurationMins":10080}}}}"#))
        XCTAssertEqual(limits.menuBarPercent, 100)
    }

    func testWeeklyOnlyAsPrimary() throws {
        let limits = try XCTUnwrap(parse(#"{"id":1,"result":{"rateLimits":{"primary":{"usedPercent":100,"windowDurationMins":10080,"resetsAt":null},"secondary":null,"planType":"plus"}}}"#))
        XCTAssertNil(limits.session)
        XCTAssertEqual(limits.weekly?.bucket.percent, 100)
        XCTAssertEqual(limits.menuBarPercent, 100)
        XCTAssertNil(limits.weekly?.bucket.resetDate)
    }

    func testChangedShapeIsADecodeError() {
        XCTAssertThrowsError(try parse(#"{"id":1,"result":{}}"#)) {
            XCTAssertEqual($0 as? CodexClient.FetchError, .decode)
        }
    }

    // MARK: - fetchLimits()

    /// Writes a shell script that stands in for codex and records its pid
    private func stub(_ body: String) throws -> (binary: URL, pidFile: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let binary = folder.appendingPathComponent("codex")
        let pidFile = folder.appendingPathComponent("pid")
        try "#!/bin/sh\necho $$ > '\(pidFile.path)'\n\(body)\n".write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return (binary, pidFile)
    }

    private func assertGone(_ pidFile: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try XCTUnwrap(Int32(text))
        let deadline = Date().addingTimeInterval(10)
        while kill(pid, 0) == 0, Date() < deadline { usleep(50_000) }
        XCTAssertNotEqual(kill(pid, 0), 0, "process \(pid) is still running", file: file, line: line)
    }

    func testFetchSuccess() throws {
        // Reads all three messages, then stays until stdin closes, like the real server
        let (binary, pidFile) = try stub("""
        read a; read b; read c
        echo '{"method":"note","params":{}}'
        echo '\(Self.realReply)'
        cat > /dev/null
        """)
        XCTAssertEqual(try CodexClient(binary: binary).fetchLimits().session?.bucket.percent, 21)
        try assertGone(pidFile)
    }

    func testFetchEarlyExit() throws {
        let (binary, pidFile) = try stub("exit 0")
        XCTAssertThrowsError(try CodexClient(binary: binary).fetchLimits()) {
            XCTAssertEqual($0 as? CodexClient.FetchError, .closed)
        }
        try assertGone(pidFile)
    }

    func testFetchTimeoutStopsAProcessThatIgnoresEndOfInput() throws {
        let (binary, pidFile) = try stub("exec sleep 60")
        XCTAssertThrowsError(try CodexClient(binary: binary, timeout: 1).fetchLimits()) {
            XCTAssertEqual($0 as? CodexClient.FetchError, .timedOut)
        }
        try assertGone(pidFile)
    }

    // MARK: - Finding the binary

    func testLocateBinary() {
        let find = { (override: String, existing: Set<String>) in
            CodexClient.locateBinary(override: override, home: "/Users/me") { existing.contains($0) }?.path
        }
        XCTAssertEqual(find("", ["/Users/me/.local/bin/codex"]), "/Users/me/.local/bin/codex")
        XCTAssertNil(find("", []))
        XCTAssertEqual(find("/x/codex", ["/x/codex", "/opt/homebrew/bin/codex"]), "/x/codex")
        // A wrong override must not fall back to another install
        XCTAssertNil(find("/wrong/codex", ["/opt/homebrew/bin/codex"]))
    }

    func testNvmInstallIsNoticed() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent(".nvm/versions/node/v24.0.0/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        XCTAssertFalse(CodexClient.hasNvmInstall(home: home.path))
        let codex = bin.appendingPathComponent("codex").path
        XCTAssertTrue(FileManager.default.createFile(atPath: codex, contents: Data(), attributes: [.posixPermissions: 0o755]))
        XCTAssertTrue(CodexClient.hasNvmInstall(home: home.path))
    }

    func testEnvironmentPutsTheBinaryFolderFirst() {
        let environment = CodexClient.environment(for: URL(fileURLWithPath: "/n/bin/codex"), base: ["PATH": "/usr/bin", "A": "b"])
        XCTAssertEqual(environment["PATH"], "/n/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin")
        XCTAssertEqual(environment["A"], "b")
    }

    // MARK: - Menu bar text

    func testMenuBarPercent() {
        func percent(_ session: Double?, _ weekly: Double?) -> Int? {
            MenuBarText.percent(session: UsageBucket(utilization: session, resetsAt: nil),
                                weekly: UsageBucket(utilization: weekly, resetsAt: nil))
        }
        XCTAssertEqual(percent(0, 31), 0) // a fresh session, not the fuller week (#26)
        XCTAssertEqual(percent(47, 39), 47)
        XCTAssertEqual(percent(56, 99), 56)
        XCTAssertEqual(percent(0, 99.6), 0) // rounds to 100, but isn't used up
        XCTAssertEqual(percent(56, 100), 100) // the week is used up (#23)
        XCTAssertEqual(percent(100, 40), 100)
        XCTAssertEqual(percent(56, nil), 56)
        XCTAssertEqual(percent(nil, 40), 40)
        XCTAssertNil(percent(nil, nil))
        XCTAssertNil(MenuBarText.percent(session: nil, weekly: nil))
    }

    func testClaudeMenuBarPercentIgnoresModelLimits() throws {
        func percent(_ json: String) throws -> Int? {
            try JSONDecoder().decode(UsageResponse.self, from: Data(json.utf8)).menuBarPercent
        }
        XCTAssertEqual(try percent(#"{"five_hour":{"utilization":56},"seven_day":{"utilization":100}}"#), 100)
        XCTAssertEqual(try percent(#"{"five_hour":{"utilization":56},"seven_day":{"utilization":60},"seven_day_opus":{"utilization":100}}"#), 56)
        XCTAssertNil(try percent("{}"))
    }

    func testMenuBarText() {
        XCTAssertEqual(MenuBarText.make(claude: 42, codex: 17), "C 42% · X 17%")
        XCTAssertEqual(MenuBarText.make(claude: 42, codex: nil), "42%")
        XCTAssertEqual(MenuBarText.make(claude: nil, codex: 17), "X 17%")
        XCTAssertNil(MenuBarText.make(claude: nil, codex: nil))
    }
}
