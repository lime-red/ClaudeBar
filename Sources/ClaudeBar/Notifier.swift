import Foundation
import AppKit
import os
import UserNotifications

/// Why notifications don't appear, shown in Settings
enum NotificationProblem: Equatable, Sendable {
    /// The user turned them off
    case denied
    /// Anything else, with macOS's own description
    case failed(String)

    /// Once the user has declined (or just closed) macOS's prompt, asking again doesn't
    /// return false: it throws notificationsNotAllowed, at every launch
    init(_ error: Error) {
        if (error as? UNError)?.code == .notificationsNotAllowed {
            self = .denied
        } else {
            self = .failed(error.localizedDescription)
        }
    }
}

/// What we know about notifications getting through. Permission and delivery are kept
/// apart, so news about one can't erase a problem with the other.
struct NotificationHealth: Equatable, Sendable {
    /// The last answer about permission; replaced by each new one
    private var permission: NotificationProblem?
    /// A notification that was lost. It stays until the user tests again, so one lost
    /// while nobody looked is still reported.
    private var lost: NotificationProblem?

    /// The problem to show. Being turned off comes first: it explains the rest.
    var problem: NotificationProblem? {
        permission == .denied ? .denied : lost ?? permission
    }

    mutating func permissionAnswered(_ problem: NotificationProblem?) {
        permission = problem
    }

    /// The setting as macOS reports it now
    mutating func permissionChecked(denied: Bool) {
        if denied {
            permission = .denied
        } else if permission == .denied {
            permission = nil
        }
    }

    mutating func sendFailed(_ problem: NotificationProblem) {
        if problem == .denied {
            permission = .denied
        } else {
            lost = problem
        }
    }

    /// The user is testing again: whatever still fails comes straight back
    mutating func testStarted() {
        lost = nil
        if permission != .denied { permission = nil }
    }
}

/// Sistem bildirimlerini gönderir.
///
/// Uygulama bir .app paketi içinde çalışıyorsa UNUserNotificationCenter kullanılır:
/// izin yönetimi Sistem Ayarları'na düşer, bildirim ClaudeBar adı ve simgesiyle görünür.
/// `swift run` gibi paket dışı çalışmalarda bundle identifier olmadığı için merkez
/// kullanılamaz; o durumda eski AppleScript yolu devreye girer.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private let center: UNUserNotificationCenter?
    private nonisolated static let log = Logger(subsystem: "com.claudebar.app", category: "notifications")

    override init() {
        center = Bundle.main.bundleIdentifier != nil ? UNUserNotificationCenter.current() : nil
        super.init()
        center?.delegate = self
    }

    /// Called when macOS refuses a notification. There is no call for success: a later one
    /// getting through doesn't bring back the one that was lost.
    var onFailure: ((NotificationProblem) -> Void)?

    /// Asks for permission. Returns what stands in the way, or nil if nothing does (or
    /// there is no app bundle, where AppleScript needs no permission).
    func requestAuthorization() async -> NotificationProblem? {
        guard let center else { return nil }
        do {
            return try await center.requestAuthorization(options: [.alert, .sound]) ? nil : .denied
        } catch {
            Self.log.error("notification permission: \(String(describing: error), privacy: .public)")
            return NotificationProblem(error)
        }
    }

    /// Whether the user has turned notifications off, now; nil without an app bundle
    func isDenied() async -> Bool? {
        guard let center else { return nil }
        return await center.notificationSettings().authorizationStatus == .denied
    }

    func send(title: String, body: String) {
        guard let center else {
            sendViaAppleScript(title: title, body: body)
            return
        }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(request) { error in
            // No AppleScript fallback here: macOS drops its notifications from an app that
            // has used UNUserNotificationCenter
            guard let error else { return }
            Self.log.error("notification not sent: \(String(describing: error), privacy: .public)")
            let problem = NotificationProblem(error)
            Task { @MainActor in self.onFailure?(problem) }
        }
    }

    /// Menü çubuğu penceresi açıkken uygulama "ön planda" sayılır; bildirimi yine de göster
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    private func sendViaAppleScript(title: String, body: String) {
        let escapedTitle = Self.escape(title)
        let escapedBody = Self.escape(body)
        let script = "display notification \"\(escapedBody)\" with title \"\(escapedTitle)\" sound name \"default\""

        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
