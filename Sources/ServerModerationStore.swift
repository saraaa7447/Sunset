import Foundation

/// Accounts muted or blocked on the Bluesky server. Unlike Sunset's local mute
/// filters, these lists are shared across every client signed into the account.
@MainActor
final class ServerModerationStore: ObservableObject {
    static let shared = ServerModerationStore()

    @Published private(set) var muted: [Account] = []
    @Published private(set) var blocked: [Account] = []
    @Published private(set) var mutedHasMore = false
    @Published private(set) var blockedHasMore = false

    private init() {}

    func replaceMuted(_ accounts: [Account], hasMore: Bool = false) {
        muted = accounts
        mutedHasMore = hasMore
    }

    func replaceBlocked(_ accounts: [Account], hasMore: Bool = false) {
        blocked = accounts
        blockedHasMore = hasMore
    }

    func addMuted(_ account: Account) {
        guard !isMuted(account) else { return }
        muted.insert(account, at: 0)
    }

    func removeMuted(_ account: Account) {
        muted.removeAll { matches($0, account) }
    }

    func addBlocked(_ account: Account) {
        guard !isBlocked(account) else { return }
        blocked.insert(account, at: 0)
    }

    func removeBlocked(_ account: Account) {
        blocked.removeAll { matches($0, account) }
    }

    func isMuted(_ account: Account) -> Bool {
        muted.contains { matches($0, account) }
    }

    func isBlocked(_ account: Account) -> Bool {
        blocked.contains { matches($0, account) }
    }

    func clear() {
        muted = []
        blocked = []
        mutedHasMore = false
        blockedHasMore = false
    }

    private func matches(_ lhs: Account, _ rhs: Account) -> Bool {
        if !lhs.id.isEmpty, !rhs.id.isEmpty,
           lhs.id.caseInsensitiveCompare(rhs.id) == .orderedSame {
            return true
        }
        return lhs.handle.trimmingCharacters(in: CharacterSet(charactersIn: "@")).lowercased()
            == rhs.handle.trimmingCharacters(in: CharacterSet(charactersIn: "@")).lowercased()
    }
}
