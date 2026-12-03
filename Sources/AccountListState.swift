import Foundation

enum AccountListSource: Hashable {
    case skeetLikes(String)
    case skeetReskeets(String)
    case skeetQuotes(String)
    case muted
    case blocked
    case listMembers(String)

    static let pageSize = 50

    var bridgeMethod: String {
        switch self {
        case .skeetLikes: return "skeet_likes"
        case .skeetReskeets: return "skeet_reskeets"
        case .skeetQuotes: return "skeet_quotes"
        case .muted: return "muted_users"
        case .blocked: return "blocked_users"
        case .listMembers: return "list_members"
        }
    }
}

/// Paging state for one account-list window. The first page loads before the
/// window opens and later pages are appended on demand.
@MainActor
final class AccountListState: ObservableObject {
    @Published private(set) var accounts: [Account] = []
    @Published private(set) var cursor: String?
    @Published private(set) var isLoadingInitial = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var errorMessage: String?

    let source: AccountListSource

    init(source: AccountListSource, users: [Account] = [], cursor: String? = nil) {
        self.source = source
        set(users: users, cursor: cursor)
    }

    var canLoadMore: Bool {
        cursor != nil
    }

    func set(users: [Account], cursor: String?) {
        accounts = Self.deduplicated(users)
        self.cursor = cursor
        errorMessage = nil
    }

    func append(users: [Account], cursor: String?) {
        accounts = Self.deduplicated(accounts + users)
        self.cursor = cursor
        errorMessage = nil
    }

    func startLoadingInitial() {
        isLoadingInitial = true
        errorMessage = nil
    }

    func finishLoadingInitial() {
        isLoadingInitial = false
    }

    func startLoadingMore() {
        isLoadingMore = true
        errorMessage = nil
    }

    func finishLoadingMore() {
        isLoadingMore = false
    }

    func fail(_ message: String) {
        isLoadingMore = false
        errorMessage = message
    }

    func remove(_ account: Account) {
        accounts.removeAll { existing in
            existing.id.caseInsensitiveCompare(account.id) == .orderedSame
                || existing.handle.caseInsensitiveCompare(account.handle) == .orderedSame
        }
    }

    private static func deduplicated(_ users: [Account]) -> [Account] {
        var seen: Set<String> = []
        return users.filter { user in
            let key = user.id.isEmpty ? user.handle.lowercased() : user.id.lowercased()
            return seen.insert(key).inserted
        }
    }
}
