import CorvidClient
import Observation
import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Asks for notification permission, registers this device with the server for push, and
/// routes a tapped notification to its persona.
@Observable
@MainActor
final class NotificationManager: NSObject {
    private(set) var authorization: UNAuthorizationStatus = .notDetermined
    /// Set when the user taps a notification; the root view opens that persona and clears it.
    var personaToOpen: UUID?
    /// The persona whose chat is on screen, if any.
    var visiblePersonaID: UUID?
    /// Bumped when a notification for a persona arrives, so its open chat reloads.
    private(set) var arrivals: (personaID: UUID, count: Int)?
    private(set) var registrationError: String?

    @ObservationIgnored private let connection: ServerConnection
    @ObservationIgnored private var deviceToken: String?
    @ObservationIgnored private var registeredWith: CorvidConnection?

    init(connection: ServerConnection) {
        self.connection = connection
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    var isAllowed: Bool {
        #if os(iOS)
        if authorization == .ephemeral { return true }
        #endif
        return authorization == .authorized || authorization == .provisional
    }

    /// Re-reads permission and, if it's on, makes sure the server has this device.
    func refresh() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        if isAllowed { registerForRemote() }
        await sendTokenIfNeeded()
    }

    /// Asks once. Called when a persona first schedules something, and from Settings.
    func requestPermission() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        await refresh()
    }

    func requestPermissionIfUndecided() async {
        await refresh()
        if authorization == .notDetermined { await requestPermission() }
    }

    func didRegister(deviceToken data: Data) {
        deviceToken = data.map { String(format: "%02x", $0) }.joined()
        registrationError = nil
        Task { await sendTokenIfNeeded() }
    }

    func didFailToRegister(_ error: Error) {
        registrationError = error.localizedDescription
    }

    /// The server can change (Settings), so send the token again whenever it does.
    private func sendTokenIfNeeded() async {
        guard let deviceToken, registeredWith != connection.settings else { return }
        let settings = connection.settings
        do {
            try await connection.api.registerDevice(RegisterDeviceRequest(
                token: deviceToken,
                environment: Self.environment,
                name: Self.deviceName
            ))
            registeredWith = settings
            registrationError = nil
        } catch {
            registrationError = error.localizedDescription
        }
    }

    private func registerForRemote() {
        #if os(iOS)
        UIApplication.shared.registerForRemoteNotifications()
        #else
        NSApplication.shared.registerForRemoteNotifications()
        #endif
    }

    /// Builds run from Xcode are signed for development, which talks to APNs' sandbox.
    private static var environment: RegisterDeviceRequest.Environment {
        #if DEBUG
        .sandbox
        #else
        .production
        #endif
    }

    private static var deviceName: String {
        #if os(iOS)
        UIDevice.current.name
        #else
        Host.current().localizedName ?? "Mac"
        #endif
    }

    fileprivate func received(personaID: UUID?, tapped: Bool) {
        guard let personaID else { return }
        arrivals = (personaID, (arrivals?.count ?? 0) + 1)
        if tapped { personaToOpen = personaID }
    }
}

extension NotificationManager: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let id = Self.personaID(in: notification)
        let isApproval = notification.request.content.userInfo["kind"] as? String == "approval"
        let isOnScreen = await MainActor.run {
            received(personaID: id, tapped: false)
            return id != nil && id == visiblePersonaID
        }
        // The approval card is already in front of the user.
        if isApproval, isOnScreen { return [] }
        return [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let id = Self.personaID(in: response.notification)
        await MainActor.run { received(personaID: id, tapped: true) }
    }

    private nonisolated static func personaID(in notification: UNNotification) -> UUID? {
        (notification.request.content.userInfo["personaID"] as? String).flatMap(UUID.init(uuidString:))
    }
}

// MARK: - App delegate: the device token only arrives through it.

#if os(iOS)
final class AppDelegate: NSObject, UIApplicationDelegate {
    @MainActor static var notifications: NotificationManager?

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { Self.notifications?.didRegister(deviceToken: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        MainActor.assumeIsolated { Self.notifications?.didFailToRegister(error) }
    }
}
#else
final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var notifications: NotificationManager?

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { Self.notifications?.didRegister(deviceToken: deviceToken) }
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        MainActor.assumeIsolated { Self.notifications?.didFailToRegister(error) }
    }
}
#endif
