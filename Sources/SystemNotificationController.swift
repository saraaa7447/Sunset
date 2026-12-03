import AppKit
import Combine
import Foundation
import UserNotifications

/// Bridges live Bluesky activity to Notification Center and the Dock badge.
/// Notifications are local and cover activity found while the app runs.
@MainActor
final class SystemNotificationController: NSObject, ObservableObject {
    private static let notificationsEnabledKey = "Sunset.systemNotificationsEnabled"
    private static let dockBadgeEnabledKey = "Sunset.dockBadgeEnabled"
    private static let seenNotificationIDsKey = "Sunset.seenNotificationIDs"
    private static let seenDMMessageIDsKey = "Sunset.seenDMMessageIDs"

    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published private(set) var lastError: String?

    @Published var notificationsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(
                notificationsEnabled,
                forKey: Self.notificationsEnabledKey
            )
            if notificationsEnabled {
                Task { await requestAuthorization() }
            } else {
                center.removeAllDeliveredNotifications()
            }
        }
    }

    @Published var dockBadgeEnabled: Bool {
        didSet {
            UserDefaults.standard.set(
                dockBadgeEnabled,
                forKey: Self.dockBadgeEnabledKey
            )
            updateDockBadge()
        }
    }

    private let store: AppStore
    private weak var model: AppModel?
    private weak var windows: WindowCoordinator?
    private let center = UNUserNotificationCenter.current()
    private var seenNotificationIDs: Set<String>
    private var seenDMMessageIDs: Set<String>
    private var badgeCancellables: [AnyCancellable] = []

    init(store: AppStore, model: AppModel) {
        self.store = store
        self.model = model
        self.notificationsEnabled = UserDefaults.standard.object(
            forKey: Self.notificationsEnabledKey
        ) as? Bool ?? true
        self.dockBadgeEnabled = UserDefaults.standard.object(
            forKey: Self.dockBadgeEnabledKey
        ) as? Bool ?? true
        self.seenNotificationIDs = Set(
            UserDefaults.standard.stringArray(
                forKey: Self.seenNotificationIDsKey
            ) ?? []
        )
        self.seenDMMessageIDs = Set(
            UserDefaults.standard.stringArray(
                forKey: Self.seenDMMessageIDsKey
            ) ?? []
        )
        super.init()

        badgeCancellables = [
            store.$unreadNotificationCount
                .removeDuplicates()
                .sink { [weak self] _ in
                    Task { @MainActor in
                        self?.updateDockBadge()
                    }
                },
            store.$conversations
                .map { conversations in
                    conversations.reduce(0) { $0 + $1.unreadCount }
                }
                .removeDuplicates()
                .sink { [weak self] _ in
                    Task { @MainActor in
                        self?.updateDockBadge()
                    }
                }
        ]
    }

    func setActiveModel(_ model: AppModel?) {
        self.model = model
    }

    func setWindowCoordinator(_ windows: WindowCoordinator?) {
        self.windows = windows
    }

    /// False on a fresh install before any notification IDs are seeded, so launch
    /// only shows new activity.
    var hasSeenNotificationHistory: Bool {
        !seenNotificationIDs.isEmpty
    }

    var hasSeenDMHistory: Bool {
        !seenDMMessageIDs.isEmpty
    }

    var permissionGranted: Bool {
        switch authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        default:
            return false
        }
    }

    var permissionDescription: String {
        switch authorizationStatus {
        case .notDetermined:
            return "Permission not requested yet"
        case .denied:
            return "Blocked in System Settings"
        case .authorized:
            return "Allowed"
        case .provisional:
            return "Allowed quietly"
        case .ephemeral:
            return "Allowed for this session"
        @unknown default:
            return "Unknown"
        }
    }

    func configure() {
        center.delegate = self
        Task { await refreshAuthorizationStatus() }
        if notificationsEnabled {
            Task { await requestAuthorization() }
        }
    }

    func refreshAuthorizationStatus() async {
        let settings = await center.notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    func requestAuthorization() async {
        do {
            let granted = try await center.requestAuthorization(
                options: [.alert, .sound, .badge]
            )
            await refreshAuthorizationStatus()
            if !granted {
                lastError = "Notifications are disabled in System Settings."
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Called after a notifications load. The first load seeds the seen set so
    /// launch only shows new activity.
    func process(_ items: [NotificationItem], isInitial: Bool) {
        let ids = Set(items.map(\.id).filter { !$0.isEmpty })
        let newIDs = ids.subtracting(seenNotificationIDs)

        seenNotificationIDs.formUnion(ids)
        persistSeenNotifications()

        guard !isInitial,
              notificationsEnabled,
              permissionGranted else {
            return
        }

        for item in items where newIDs.contains(item.id) {
            schedule(item)
        }
    }

    /// Called after a DM conversation load. The first load seeds seen message IDs
    /// so existing conversations do not replay.
    func processConversations(_ conversations: [Conversation], isInitial: Bool) {
        let messageIDs = Set(
            conversations.flatMap(\.messages).map(\.id).filter { !$0.isEmpty }
        )
        let newIDs = messageIDs.subtracting(seenDMMessageIDs)
        seenDMMessageIDs.formUnion(messageIDs)
        persistSeenDMMessageIDs()

        guard !isInitial,
              notificationsEnabled,
              permissionGranted else {
            return
        }

        for conversation in conversations {
            let newMessages = conversation.messages.filter {
                !$0.isFromMe && newIDs.contains($0.id)
            }
            guard let latest = newMessages.last else { continue }
            scheduleDirectMessage(latest, in: conversation)
        }
    }

    func sendTestNotification() async {
        if !permissionGranted {
            await requestAuthorization()
        }
        guard permissionGranted else {
            lastError = "Allow Sunset notifications in System Settings first."
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "Sunset notifications are on"
        content.body = "New activity from Bluesky will appear here."
        content.sound = .default
        content.threadIdentifier = "sunset.test"

        let request = UNNotificationRequest(
            identifier: "sunset.test.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )

        do {
            try await center.add(request)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func notifyScheduledSkeetSent(preview: String, skeetID: String?) {
        let content = UNMutableNotificationContent()
        content.title = "Scheduled skeet sent"
        let trimmed = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        content.body = trimmed.isEmpty
            ? "Your scheduled skeet was published."
            : String(trimmed.prefix(180))
        content.sound = .default
        content.threadIdentifier = "sunset.scheduled"
        if let skeetID, !skeetID.isEmpty {
            content.userInfo = ["skeetID": skeetID]
        }

        let request = UNNotificationRequest(
            identifier: "sunset.scheduled.sent.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )

        Task {
            do {
                try await center.add(request)
                lastError = nil
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    func openNotificationSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.Notifications-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.notifications"
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) {
                return
            }
        }
    }

    private func schedule(_ item: NotificationItem) {
        let content = UNMutableNotificationContent()
        content.title = item.type.systemNotificationTitle
        content.body = item.text.isEmpty
            ? "New activity from @\(item.actor.handle)"
            : item.displayText
        content.sound = .default
        content.threadIdentifier = "sunset.notifications"
        content.userInfo = [
            "notificationID": item.id,
            "skeetID": item.skeetID ?? "",
            "actorHandle": item.actor.handle
        ]

        let request = UNNotificationRequest(
            identifier: "sunset.notification.\(item.id)",
            content: content,
            trigger: nil
        )

        Task {
            do {
                try await center.add(request)
                lastError = nil
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    private func scheduleDirectMessage(_ message: Message, in conversation: Conversation) {
        let content = UNMutableNotificationContent()
        content.title = "New message from \(conversation.participantDisplayName)"
        content.body = message.previewText
        content.sound = .default
        content.threadIdentifier = "sunset.messages.\(conversation.id)"
        content.userInfo = [
            "conversationID": conversation.id,
            "actorHandle": conversation.participant.handle
        ]

        let request = UNNotificationRequest(
            identifier: "sunset.dm.\(message.id)",
            content: content,
            trigger: nil
        )

        Task {
            do {
                try await center.add(request)
                lastError = nil
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    private func persistSeenNotifications() {
        if seenNotificationIDs.count > 1_000 {
            seenNotificationIDs = Set(seenNotificationIDs.prefix(1_000))
        }
        UserDefaults.standard.set(
            Array(seenNotificationIDs),
            forKey: Self.seenNotificationIDsKey
        )
    }

    private func persistSeenDMMessageIDs() {
        if seenDMMessageIDs.count > 2_000 {
            seenDMMessageIDs = Set(seenDMMessageIDs.prefix(2_000))
        }
        UserDefaults.standard.set(
            Array(seenDMMessageIDs),
            forKey: Self.seenDMMessageIDsKey
        )
    }

    private func updateDockBadge() {
        guard dockBadgeEnabled else {
            NSApp.dockTile.badgeLabel = nil
            return
        }

        let count = store.unreadNotificationCount + store.unreadMessageCount
        if count <= 0 {
            NSApp.dockTile.badgeLabel = nil
        } else if count > 99 {
            NSApp.dockTile.badgeLabel = "99+"
        } else {
            NSApp.dockTile.badgeLabel = "\(count)"
        }
    }

    private func handleResponse(_ userInfo: [AnyHashable: Any]) {
        guard let model else { return }
        model.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        if let conversationID = userInfo["conversationID"] as? String,
           !conversationID.isEmpty {
            model.selectPanel(.messages)
            if let conversation = store.conversation(with: conversationID) {
                windows?.openConversation(conversation)
            }
            return
        }

        model.selectPanel(.notifications)

        if let skeetID = userInfo["skeetID"] as? String,
           !skeetID.isEmpty,
           let skeet = store.skeet(withID: skeetID) {
            model.openSkeet(skeet)
        } else if let handle = userInfo["actorHandle"] as? String,
                  !handle.isEmpty,
                  let account = store.profileAccount(for: handle) {
            model.openProfile(account)
        }
    }
}

extension SystemNotificationController: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        await MainActor.run {
            self.handleResponse(userInfo)
        }
    }
}

private extension NotificationType {
    var systemNotificationTitle: String {
        switch self {
        case .like:
            return "New like"
        case .reskeet:
            return "New reskeet"
        case .quote:
            return "New quote"
        case .follow:
            return "New follower"
        case .mention:
            return "New mention"
        case .reply:
            return "New reply"
        }
    }
}
