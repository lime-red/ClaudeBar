import XCTest
@testable import ClaudeBar

final class CredentialStoreTests: XCTestCase {

    private let home = URL(fileURLWithPath: "/Users/test")

    func testDefaultLocationUsesPlainServiceName() {
        let store = CredentialStore(environment: ["USER": "kemal"], home: home)
        XCTAssertEqual(store.serviceName, "Claude Code-credentials")
        XCTAssertEqual(store.configDir.path, "/Users/test/.claude")
        XCTAssertEqual(store.accountName, "kemal")
        XCTAssertEqual(store.refreshLockPath.path, "/Users/test/.claude.lock")
        XCTAssertEqual(store.storageLockPath.path, "/Users/test/.claude/.storage-write.lock")
        XCTAssertEqual(store.plaintextPath.path, "/Users/test/.claude/.credentials.json")
    }

    func testCustomConfigDirAppendsHashSuffix() {
        let store = CredentialStore(environment: ["USER": "kemal", "CLAUDE_CONFIG_DIR": "/tmp/profile-b"], home: home)
        XCTAssertEqual(store.configDir.path, "/tmp/profile-b")
        XCTAssertTrue(store.serviceName.hasPrefix("Claude Code-credentials-"))
        XCTAssertEqual(store.serviceName.count, "Claude Code-credentials-".count + 8)

        // Aynı dizin her zaman aynı son eki üretmeli, Claude Code ile eşleşmenin şartı bu
        let again = CredentialStore(environment: ["USER": "kemal", "CLAUDE_CONFIG_DIR": "/tmp/profile-b"], home: home)
        XCTAssertEqual(store.serviceName, again.serviceName)
    }

    func testEmptySecureStorageDirMeansDefault() {
        let store = CredentialStore(environment: ["CLAUDE_SECURESTORAGE_CONFIG_DIR": "", "CLAUDE_CONFIG_DIR": "/tmp/x"], home: home)
        XCTAssertEqual(store.serviceName, "Claude Code-credentials")
        XCTAssertEqual(store.configDir.path, "/Users/test/.claude")
    }

    func testInvalidUserNameFallsBack() {
        let store = CredentialStore(environment: ["USER": "kemal aslı"], home: home)
        XCTAssertEqual(store.accountName, "claude-code-user")
    }

    func testDirectoryLockAcquireReleaseAndStale() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let lock = DirectoryLock(path: base.appendingPathComponent("x.lock"), staleAfter: 15)
        let first = try XCTUnwrap(lock.tryAcquire())
        XCTAssertNil(lock.tryAcquire(), "aynı kilit ikinci kez alınamamalı")
        first.release()
        let second = try XCTUnwrap(lock.tryAcquire())
        first.release() // a second release must not remove the new holder's lock
        XCTAssertTrue(second.isHeld)
        second.release()
        XCTAssertFalse(second.isHeld)

        // Bayat kilit: mtime'ı geçmişe çekilmiş bir dizin kırılıp yeniden alınmalı
        let stalePath = base.appendingPathComponent("stale.lock")
        try FileManager.default.createDirectory(at: stalePath, withIntermediateDirectories: false)
        try age(stalePath, by: 60)
        let broken = try XCTUnwrap(DirectoryLock(path: stalePath, staleAfter: 15).tryAcquire())
        broken.release()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stalePath.path))
    }

    /// #7: a refresh may take longer than the time after which a lock counts as abandoned
    func testHeldLockStaysFresh() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let lock = DirectoryLock(path: base.appendingPathComponent("x.lock"), staleAfter: 1, touchEvery: 0.1)
        let held = try XCTUnwrap(lock.tryAcquire())
        try age(lock.path, by: 60)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(lock.tryAcquire(), "a held lock was taken for abandoned")
        XCTAssertTrue(held.isHeld)
        held.release()
    }

    func testALostLockIsLeftToItsNewHolder() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let path = base.appendingPathComponent("x.lock")
        let lost = try XCTUnwrap(DirectoryLock(path: path, touchEvery: 0.1).tryAcquire())
        // What another program does to a lock it thinks is abandoned
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        try age(path, by: 60)
        let before = try modified(path)

        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(lost.isHeld)
        XCTAssertEqual(try modified(path), before, "touched someone else's lock")
        lost.release()
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path), "removed someone else's lock")
    }

    /// The Mac may sleep between making the lock and opening it, and someone may take it over
    func testALockOpenedTooLateIsNotClaimed() throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let path = base.appendingPathComponent("x.lock")
        XCTAssertNil(DirectoryLock(path: path, claimWithin: .zero).makeInPlace())
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path), "may be someone else's lock")
    }

    /// Two programs find the same abandoned lock; the other one is quicker
    func testClearingAnAbandonedLockSparesANewOne() throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let lock = DirectoryLock(path: base.appendingPathComponent("x.lock"))
        try FileManager.default.createDirectory(at: lock.path, withIntermediateDirectories: false)
        try age(lock.path, by: 60)

        var other: DirectoryLock.Held?
        XCTAssertFalse(lock.removeStale(beforeMoving: { other = lock.tryAcquire() }))
        XCTAssertEqual(other?.isHeld, true, "removed the new holder's lock")
        XCTAssertNil(lock.tryAcquire())
        other?.release()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path), [], "left something behind")
    }

    /// Many at once, starting from an abandoned lock: never two holders
    func testOnlyOneOfManyGetsAnAbandonedLock() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let lock = DirectoryLock(path: base.appendingPathComponent("x.lock"))
        for _ in 0..<50 {
            try FileManager.default.createDirectory(at: lock.path, withIntermediateDirectories: false)
            try age(lock.path, by: 60)
            let holders = await withTaskGroup(of: DirectoryLock.Held?.self) { group in
                for _ in 0..<8 { group.addTask { lock.tryAcquire() } }
                var held: [DirectoryLock.Held] = []
                for await one in group { if let one { held.append(one) } }
                return held
            }
            XCTAssertLessThanOrEqual(holders.filter(\.isHeld).count, 1)
            holders.forEach { $0.release() }
            try? FileManager.default.removeItem(at: lock.path)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: base.path), [])
    }

    private func temporaryFolder() throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func age(_ url: URL, by seconds: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-seconds)], ofItemAtPath: url.path)
    }

    private func modified(_ url: URL) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    func testMergedScopesKeepsOrderWithoutDuplicates() {
        let merged = OAuthClient.mergedScopes(stored: ["user:inference", "user:custom"])
        XCTAssertEqual(merged, ["user:profile", "user:inference", "user:sessions:claude_code", "user:mcp_servers", "user:custom"])
    }
}
