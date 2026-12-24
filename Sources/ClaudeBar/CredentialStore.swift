import Foundation
import CryptoKit
import os

/// Claude Code'un sakladığı OAuth kimlik bilgilerine erişim katmanı.
///
/// Claude Code 2.1.x ile birebir aynı yolu izler:
/// - Birincil depo macOS Keychain, servis adı "Claude Code-credentials", hesap adı $USER.
///   CLAUDE_CONFIG_DIR özelleştirilmişse servis adına dizin hash'inin ilk 8 karakteri eklenir.
/// - Keychain okunamazsa ~/.claude/.credentials.json düz metin dosyasına düşülür.
/// - Yazma `security -i` ile stdin üzerinden yapılır; token süreç argümanlarında görünmez
///   ve `-U` sayesinde kayıt silinip yeniden eklenmek yerine yerinde güncellenir.
struct CredentialStore: Sendable {
    enum Source: Sendable, Equatable {
        case keychain
        case plaintextFile
    }

    /// Okunan ham JSON ve içinden çözümlenen OAuth alanları birlikte taşınır;
    /// yazarken ham JSON temel alınır ki bilinmeyen alanlar korunsun.
    struct Snapshot: Sendable, Equatable {
        let raw: Data
        let oauth: KeychainCredentials.OAuthCredentials?
        let source: Source
    }

    enum StoreError: Error, Equatable {
        case securityFailed(Int32)
        case fileWriteFailed(String)
        case storageLockBusy
        case storageLockLost
        /// No readable credentials to update: logged out, or the Keychain can't be read
        case nothingStored
        /// The Keychain record we refreshed can't be read now, only the fallback file
        case keychainUnreadable
    }

    static let defaultServiceName = "Claude Code-credentials"
    /// Claude Code'un `security -i` için kullandığı üst sınır; daha uzun komut satırı kesilir
    static let stdinCommandLimit = 4032

    let configDir: URL
    let serviceName: String
    let accountName: String
    private let securityPath = "/usr/bin/security"

    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let resolved = Self.resolveLocation(environment: environment, home: home)
        configDir = resolved.configDir
        serviceName = resolved.serviceName
        accountName = Self.resolveAccountName(environment: environment)
    }

    /// Testlerin gerçek Keychain kaydına dokunmadan ayrı bir servis adıyla çalışabilmesi için
    init(configDir: URL, serviceName: String, accountName: String) {
        self.configDir = configDir
        self.serviceName = serviceName
        self.accountName = accountName
    }

    // MARK: - Konum çözümleme

    /// Claude Code'un Ix() fonksiyonunun karşılığı: özel bir config dizini kullanılıyorsa
    /// servis adına sha256(dizin) hash'inin ilk 8 karakteri eklenir, böylece profiller karışmaz.
    static func resolveLocation(environment: [String: String], home: URL) -> (configDir: URL, serviceName: String) {
        let secureDir = environment["CLAUDE_SECURESTORAGE_CONFIG_DIR"]
        let configDirEnv = environment["CLAUDE_CONFIG_DIR"]
        let defaultDir = home.appendingPathComponent(".claude").path

        let isDefault: Bool
        let dirPath: String
        if let secureDir {
            isDefault = secureDir.isEmpty
            dirPath = secureDir.isEmpty ? defaultDir : secureDir
        } else {
            isDefault = configDirEnv == nil || configDirEnv?.isEmpty == true
            dirPath = configDirEnv.flatMap { $0.isEmpty ? nil : $0 } ?? defaultDir
        }

        let normalized = dirPath.precomposedStringWithCanonicalMapping
        var service = defaultServiceName
        if !isDefault {
            let digest = SHA256.hash(data: Data(normalized.utf8))
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            service += "-" + hex.prefix(8)
        }
        return (URL(fileURLWithPath: normalized), service)
    }

    /// Keychain hesap adı: $USER, geçersiz karakter varsa Claude Code'un kullandığı sabit
    static func resolveAccountName(environment: [String: String]) -> String {
        let candidate = environment["USER"].flatMap { $0.isEmpty ? nil : $0 } ?? NSUserName()
        let valid = candidate.range(of: #"^[a-zA-Z0-9._-]+$"#, options: .regularExpression) != nil
        return valid ? candidate : "claude-code-user"
    }

    var plaintextPath: URL {
        configDir.appendingPathComponent(".credentials.json")
    }

    /// Token yenilemesini Claude Code ile sıraya sokan kilit: ~/.claude.lock dizini
    var refreshLockPath: URL {
        let parent = configDir.deletingLastPathComponent()
        return parent.appendingPathComponent(configDir.lastPathComponent + ".lock")
    }

    /// Keychain yazmalarını sıraya sokan kilit: ~/.claude/.storage-write.lock dizini
    var storageLockPath: URL {
        configDir.appendingPathComponent(".storage-write.lock")
    }

    // MARK: - Okuma

    func read() -> Snapshot? {
        if let data = readKeychain() {
            return makeSnapshot(data, source: .keychain)
        }
        if let data = readPlaintext() {
            return makeSnapshot(data, source: .plaintextFile)
        }
        return nil
    }

    private func makeSnapshot(_ data: Data, source: Source) -> Snapshot {
        let decoded = try? JSONDecoder().decode(KeychainCredentials.self, from: data)
        return Snapshot(raw: data, oauth: decoded?.claudeAiOauth, source: source)
    }

    private func readKeychain() -> Data? {
        // Claude Code hesap adıyla yazıyor; eski kayıtlar için hesapsız aramayı da dene
        let attempts: [[String]] = [
            ["find-generic-password", "-a", accountName, "-w", "-s", serviceName],
            ["find-generic-password", "-w", "-s", serviceName],
        ]
        for arguments in attempts {
            let result = runSecurity(arguments)
            guard result.status == 0 else { continue }
            let trimmed = String(decoding: result.stdout, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return Data(trimmed.utf8)
            }
        }
        return nil
    }

    private func readPlaintext() -> Data? {
        guard let data = try? Data(contentsOf: plaintextPath), !data.isEmpty else { return nil }
        return data
    }

    // MARK: - Yazma

    func write(_ raw: Data, to source: Source) throws {
        switch source {
        case .keychain:
            try writeKeychain(raw)
        case .plaintextFile:
            try writePlaintext(raw)
        }
    }

    private func writeKeychain(_ raw: Data) throws {
        // Parola hex olarak verilir (-X); tırnak ve kaçış sorunları böyle ortadan kalkar
        let hex = raw.map { String(format: "%02x", $0) }.joined()
        let command = "add-generic-password -U -a \"\(accountName)\" -s \"\(serviceName)\" -X \"\(hex)\" "

        let status: Int32
        if command.count <= Self.stdinCommandLimit {
            status = runSecurity(["-i"], stdin: command + "\n").status
        } else {
            // Claude Code da bu durumda argv'ye düşüyor; büyük kayıt için tek çalışan yol bu
            status = runSecurity(["add-generic-password", "-U", "-a", accountName, "-s", serviceName, "-X", hex]).status
        }
        guard status == 0 else { throw StoreError.securityFailed(status) }
    }

    private func writePlaintext(_ raw: Data) throws {
        do {
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            try raw.write(to: plaintextPath, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: plaintextPath.path)
        } catch {
            throw StoreError.fileWriteFailed(error.localizedDescription)
        }
    }

    // MARK: - Saving a refresh

    /// The tokens from a successful refresh, and the refresh token they replace
    struct RefreshedTokens: Equatable, Sendable {
        let accessToken: String
        let refreshToken: String
        let expiresAt: Date
        /// The refresh token in the store when we refreshed. If the store has another one,
        /// someone logged in or refreshed since, and theirs wins.
        let replacing: String
        /// Where that refresh token was read
        let source: Source

        /// The refreshed record was in the Keychain, but only the fallback file could be
        /// read now. The file may be old: it says nothing about the Keychain record, which
        /// still needs these tokens.
        func isHidden(by current: Source) -> Bool {
            source == .keychain && current == .plaintextFile
        }
    }

    enum SaveOutcome: Equatable, Sendable {
        case saved
        /// The store has moved on; these are its credentials now, and nothing was written
        case superseded(Snapshot)
    }

    /// Writes refreshed tokens into the stored record. Reads, compares and writes under
    /// Claude Code's storage lock, so a login it completes meanwhile is never overwritten,
    /// and only the token fields change in whatever the record holds by then.
    /// Throws if it couldn't save; the caller must then keep the tokens.
    func save(_ tokens: RefreshedTokens) async throws -> SaveOutcome {
        guard let lock = await DirectoryLock(path: storageLockPath).acquire(retries: 10, minDelay: 0.1, maxDelay: 1.0) else {
            throw StoreError.storageLockBusy
        }
        defer { lock.release() }
        // `security` can block, on a Keychain prompt for example: keep it off the caller's thread
        return try await Task.detached(priority: .userInitiated) { [self] in
            guard let current = read(), let oauth = current.oauth else { throw StoreError.nothingStored }
            guard !tokens.isHidden(by: current.source) else { throw StoreError.keychainUnreadable }
            guard oauth.refreshToken == tokens.replacing else { return .superseded(current) }
            let merged = try CredentialMerger.merge(
                raw: current.raw,
                accessToken: tokens.accessToken,
                refreshToken: tokens.refreshToken,
                expiresAt: tokens.expiresAt
            )
            // The lock may have been lost while `security` waited or the Mac slept
            guard lock.isHeld else { throw StoreError.storageLockLost }
            try write(merged, to: current.source)
            return .saved
        }.value
    }

    // MARK: - security süreci

    private func runSecurity(_ arguments: [String], stdin: String? = nil) -> (status: Int32, stdout: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: securityPath)
        process.arguments = arguments

        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()

        let input = Pipe()
        if stdin != nil {
            process.standardInput = input
        }

        do {
            try process.run()
        } catch {
            return (-1, Data())
        }

        if let stdin {
            input.fileHandleForWriting.write(Data(stdin.utf8))
            try? input.fileHandleForWriting.close()
        }

        // Önce çıktı tüketilir, sonra beklenir; aksi halde dolu pipe süreci kilitleyebilir
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }
}

/// proper-lockfile ile uyumlu dizin kilidi. Claude Code aynı kütüphaneyi kullanır:
/// mkdir atomik olduğu için kilit anlamına gelir, dizinin mtime'ı bayatlık ölçüsüdür.
///
/// Claude Code touches the locks it holds every 5 s and takes over one that hasn't been
/// touched for a while, so a held lock must be kept fresh: see `Held`.
struct DirectoryLock: Sendable {
    let path: URL
    /// Bu süreden eski kilit sahibinin öldüğü varsayılır ve kilit kırılır
    let staleAfter: TimeInterval
    /// How often a held lock is touched
    let touchEvery: TimeInterval
    /// Only for file systems without an exclusive rename, see `makeInPlace`
    let claimWithin: Duration

    init(path: URL, staleAfter: TimeInterval = 15, touchEvery: TimeInterval = 3, claimWithin: Duration = .seconds(5)) {
        self.claimWithin = claimWithin
        self.path = path
        self.staleAfter = staleAfter
        self.touchEvery = touchEvery
    }

    /// Kilidi almayı dener; her başarısız denemede min ile max arasında rastgele bekler
    func acquire(retries: Int, minDelay: TimeInterval, maxDelay: TimeInterval) async -> Held? {
        for attempt in 0...retries {
            if let held = tryAcquire() { return held }
            guard attempt < retries else { break }
            let delay = Double.random(in: minDelay...maxDelay)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        return nil
    }

    /// Tek deneme, bekleme yok
    func tryAcquire() -> Held? {
        if let held = make() { return held }
        // Bayat kilidi temizle ve hemen yeniden dene; ikinci deneme de dolu ise başka süreç kaptı demektir
        return removeStale() ? make() : nil
    }

    /// Makes the directory under a private name, opens it, and only then moves it into place.
    /// So the handle is certainly on our own directory, whatever others do to the path.
    private func make() -> Held? {
        let staging = privateName()
        guard mkdir(staging.path, 0o755) == 0 else { return nil }
        let descriptor = open(staging.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            rmdir(staging.path)
            return nil
        }
        if renamex_np(staging.path, path.path, UInt32(RENAME_EXCL)) == 0 {
            futimes(descriptor, nil) // the Mac may have slept since mkdir
            return Held(path: path, descriptor: descriptor, touchEvery: touchEvery)
        }
        let failure = errno
        close(descriptor)
        rmdir(staging.path)
        return failure == ENOTSUP || failure == EINVAL ? makeInPlace() : nil
    }

    /// Some network file systems can't rename without replacing. There, a new lock must be
    /// opened soon after making it: later (the Mac slept in between) it may have been taken
    /// over, and what we opened may be someone else's. `claimWithin` is well below the 10 s
    /// after which Claude Code's lock library takes a lock over at the earliest.
    func makeInPlace() -> Held? {
        let start = ContinuousClock.now // keeps running while the Mac sleeps
        guard mkdir(path.path, 0o755) == 0 else { return nil }
        let descriptor = open(path.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        guard start.duration(to: .now) < claimWithin else {
            // Leave it alone; if it is ours after all, it goes stale by itself
            close(descriptor)
            return nil
        }
        return Held(path: path, descriptor: descriptor, touchEvery: touchEvery)
    }

    /// Removes the lock if it's abandoned. Someone else may be doing the same and already
    /// have made a new one, so it's moved aside first, and put back if it isn't the one we
    /// looked at. `beforeMoving` lets a test get in between.
    func removeStale(beforeMoving: () -> Void = {}) -> Bool {
        let descriptor = open(path.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) } // open until the end, so its inode can't be reused
        var stale = stat(), moved = stat()
        guard fstat(descriptor, &stale) == 0 else { return false }
        let modified = Date(timeIntervalSince1970: TimeInterval(stale.st_mtimespec.tv_sec))
        guard Date().timeIntervalSince(modified) > staleAfter else { return false }

        beforeMoving()
        let aside = privateName()
        guard rename(path.path, aside.path) == 0 else { return false }
        guard lstat(aside.path, &moved) == 0, moved.st_dev == stale.st_dev, moved.st_ino == stale.st_ino else {
            // If a third one got in meanwhile, theirs stays; the holder of the one we moved
            // sees with `isHeld` that it's gone
            if renamex_np(aside.path, path.path, UInt32(RENAME_EXCL)) != 0 { rmdir(aside.path) }
            return false
        }
        try? FileManager.default.removeItem(at: aside)
        return true
    }

    /// Beside the lock, because a rename can't cross file systems
    private func privateName() -> URL {
        path.deletingLastPathComponent().appendingPathComponent("\(path.lastPathComponent).claudebar-\(UUID().uuidString)")
    }

    /// A lock we hold. Touches it until `release()`, so nobody takes it for abandoned.
    /// Works through an open handle on the directory we made: if someone did take over (we
    /// can't touch it while the Mac sleeps), their lock is neither touched nor removed.
    final class Held: Sendable {
        private let path: URL
        private let descriptor: Int32
        private let timer: any DispatchSourceTimer
        /// Runs the touches and the release one at a time
        private let queue = DispatchQueue(label: "com.claudebar.lock")
        private let released = OSAllocatedUnfairLock(initialState: false)

        fileprivate init(path: URL, descriptor: Int32, touchEvery: TimeInterval) {
            self.path = path
            self.descriptor = descriptor
            timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + touchEvery, repeating: touchEvery)
            timer.setEventHandler { futimes(descriptor, nil) }
            // Closed only once no touch can run any more, so the number can't be reused under one
            timer.setCancelHandler { close(descriptor) }
            timer.activate()
        }

        deinit { release() }

        /// Whether the lock on disk is still the one we made
        var isHeld: Bool {
            released.withLock { !$0 && ownsPath() }
        }

        func release() {
            released.withLock { done in
                guard !done else { return }
                done = true
                if ownsPath() { rmdir(path.path) }
                timer.cancel()
            }
        }

        private func ownsPath() -> Bool {
            var ours = stat(), current = stat()
            guard fstat(descriptor, &ours) == 0, lstat(path.path, &current) == 0 else { return false }
            return ours.st_dev == current.st_dev && ours.st_ino == current.st_ino
        }
    }
}
