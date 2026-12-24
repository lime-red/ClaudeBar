import XCTest
@testable import ClaudeBar

/// Gerçek `security` aracıyla uçtan uca okuma/yazma. Kendi geçici servis adını kullanır,
/// Claude Code'un kaydına dokunmaz ve sonunda kaydı siler.
final class CredentialStoreIntegrationTests: XCTestCase {

    private var tempDir: URL!
    private var serviceName: String!
    private var store: CredentialStore!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("claudebar-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        serviceName = "ClaudeBar-selftest-\(UUID().uuidString.prefix(8))"
        store = CredentialStore(
            configDir: tempDir,
            serviceName: serviceName,
            accountName: CredentialStore.resolveAccountName(environment: ProcessInfo.processInfo.environment)
        )
    }

    override func tearDownWithError() throws {
        // Test kaydını Keychain'den temizle; yoksa security hata verir, umursamıyoruz
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["delete-generic-password", "-s", serviceName]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func credentials(token: String) -> Data {
        Data("""
        {"claudeAiOauth":{"accessToken":"\(token)","refreshToken":"r-\(token)","expiresAt":1800000000000,"scopes":["user:inference"],"subscriptionType":"max","extra":{"keep":true}}}
        """.utf8)
    }

    func testKeychainWriteViaStdinThenReadAndUpdateInPlace() throws {
        // İlk yazma: kayıt yoktur, -U yine de oluşturur
        try store.write(credentials(token: "first"), to: .keychain)

        let first = try XCTUnwrap(store.read())
        XCTAssertEqual(first.source, .keychain)
        XCTAssertEqual(first.oauth?.accessToken, "first")
        XCTAssertEqual(first.raw, credentials(token: "first"))

        // İkinci yazma: aynı servis adı, -U sayesinde silmeden yerinde güncellenir
        try store.write(credentials(token: "second"), to: .keychain)

        let second = try XCTUnwrap(store.read())
        XCTAssertEqual(second.oauth?.accessToken, "second")
        XCTAssertEqual(second.oauth?.refreshToken, "r-second")
    }

    func testPlaintextFallbackWhenKeychainItemMissing() throws {
        try store.write(credentials(token: "file"), to: .plaintextFile)

        let attributes = try FileManager.default.attributesOfItem(atPath: store.plaintextPath.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let snapshot = try XCTUnwrap(store.read())
        XCTAssertEqual(snapshot.source, .plaintextFile)
        XCTAssertEqual(snapshot.oauth?.accessToken, "file")
    }

    // MARK: - Saving a refresh

    private func refreshed(replacing: String, source: CredentialStore.Source = .plaintextFile) -> CredentialStore.RefreshedTokens {
        .init(accessToken: "new", refreshToken: "r-new", expiresAt: Date(timeIntervalSince1970: 1_900_000_000), replacing: replacing, source: source)
    }

    func testSaveUpdatesOnlyTheTokens() async throws {
        try store.write(credentials(token: "old"), to: .plaintextFile)
        let outcome = try await store.save(refreshed(replacing: "r-old"))
        XCTAssertEqual(outcome, .saved)

        let snapshot = try XCTUnwrap(store.read())
        XCTAssertEqual(snapshot.oauth?.accessToken, "new")
        XCTAssertEqual(snapshot.oauth?.refreshToken, "r-new")
        XCTAssertEqual(snapshot.oauth?.subscriptionType, "max")
        XCTAssertTrue(String(decoding: snapshot.raw, as: UTF8.self).contains("keep"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.storageLockPath.path))
    }

    /// #6: Claude Code logs in while we wait for the storage lock
    func testSaveNeverOverwritesANewerLogin() async throws {
        try store.write(credentials(token: "old"), to: .plaintextFile)
        let claudeCode = try XCTUnwrap(DirectoryLock(path: store.storageLockPath).tryAcquire())
        let store = self.store!
        let tokens = refreshed(replacing: "r-old")
        let saving = Task { try await store.save(tokens) }
        try await Task.sleep(nanoseconds: 300_000_000)
        try store.write(credentials(token: "login"), to: .plaintextFile)
        claudeCode.release()

        let outcome = try await saving.value
        let snapshot = try XCTUnwrap(store.read())
        XCTAssertEqual(outcome, .superseded(snapshot))
        XCTAssertEqual(snapshot.raw, credentials(token: "login"))
    }

    /// The Keychain can't be read for a moment, and an old fallback file shows up instead
    func testKeychainTokensAreNotSavedToTheFallbackFile() async throws {
        for stored in ["r-old", "r-older"] {
            let raw = credentials(token: String(stored.dropFirst(2)))
            try store.write(raw, to: .plaintextFile)
            do {
                _ = try await store.save(refreshed(replacing: "r-old", source: .keychain))
                XCTFail("reported as saved or superseded")
            } catch {
                XCTAssertEqual(error as? CredentialStore.StoreError, .keychainUnreadable)
            }
            XCTAssertEqual(store.read()?.raw, raw)
        }
    }

    /// The Keychain wins when both exist, so tokens read from the file belong there now
    func testFileTokensFollowTheLoginIntoTheKeychain() async throws {
        try store.write(credentials(token: "old"), to: .keychain)
        let outcome = try await store.save(refreshed(replacing: "r-old"))
        XCTAssertEqual(outcome, .saved)
        XCTAssertEqual(store.read()?.source, .keychain)
        XCTAssertEqual(store.read()?.oauth?.accessToken, "new")
    }

    func testSaveDoesNotBringBackALogout() async throws {
        do {
            _ = try await store.save(refreshed(replacing: "r-old"))
            XCTFail("saved without a login")
        } catch {
            XCTAssertEqual(error as? CredentialStore.StoreError, .nothingStored)
        }
        XCTAssertNil(store.read())
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.storageLockPath.path))
    }
}
