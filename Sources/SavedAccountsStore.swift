import Foundation
import Security

/// How an account authenticates. Browser sign-in keeps tokens in the OAuth
/// session store; app-password sign-in keeps a session string in the Keychain.
enum AuthMode: String, Codable {
    case appPassword
    case oauth
}

/// A remembered ATProto account. For app-password accounts the password lives
/// in the macOS Keychain; this file keeps only handle, profile metadata, home
/// PDS, and the chosen sign-in method.
struct SavedAccount: Codable, Identifiable, Hashable {
    let handle: String
    var name: String
    var did: String?
    var avatarURL: URL?
    var hasAppPassword: Bool
    var lastUsedAt: Date
    /// Origin of the account's PDS (e.g. https://example.com). Nil for
    /// accounts saved before multi-provider support; treated as bsky.social.
    var service: String?
    var authMode: AuthMode

    var id: String { handle.normalizedBlueskyHandle }

    private enum CodingKeys: String, CodingKey {
        case handle, name, did, avatarURL, hasAppPassword, lastUsedAt, service, authMode
    }

    init(
        handle: String,
        name: String,
        did: String?,
        avatarURL: URL?,
        hasAppPassword: Bool,
        lastUsedAt: Date,
        service: String? = nil,
        authMode: AuthMode = .appPassword
    ) {
        self.handle = handle
        self.name = name
        self.did = did
        self.avatarURL = avatarURL
        self.hasAppPassword = hasAppPassword
        self.lastUsedAt = lastUsedAt
        self.service = service
        self.authMode = authMode
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        handle = try values.decode(String.self, forKey: .handle)
        name = try values.decode(String.self, forKey: .name)
        did = try values.decodeIfPresent(String.self, forKey: .did)
        avatarURL = try values.decodeIfPresent(URL.self, forKey: .avatarURL)
        hasAppPassword = try values.decode(Bool.self, forKey: .hasAppPassword)
        lastUsedAt = try values.decode(Date.self, forKey: .lastUsedAt)
        service = try values.decodeIfPresent(String.self, forKey: .service)
        authMode = try values.decodeIfPresent(AuthMode.self, forKey: .authMode) ?? .appPassword
    }
}

/// Remembers accounts that signed in successfully so a failed session restore
/// can fall back to a picker and relogin with the saved app password.
@MainActor
final class SavedAccountsStore: ObservableObject {
    static let shared = SavedAccountsStore()

    @Published private(set) var accounts: [SavedAccount] = []

    private let fileURL: URL

    private init(fileURL: URL? = nil) {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
        let base = support.appendingPathComponent("Sunset", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: base,
            withIntermediateDirectories: true
        )
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: base.path
        )
        self.fileURL = fileURL ?? base.appendingPathComponent("saved-accounts.json")
        load()
    }

    func account(for handle: String) -> SavedAccount? {
        let key = handle.normalizedBlueskyHandle
        return accounts.first { $0.handle == key }
    }

    func appPassword(for handle: String) -> String? {
        let value = CredentialKeychain.string(for: handle.normalizedBlueskyHandle)
        return value.isEmpty ? nil : value
    }

    /// Returns false if the session and account metadata were saved but the
    /// app password could not be written to the Keychain.
    @discardableResult
    func save(
        handle: String,
        name: String,
        did: String?,
        avatarURL: URL?,
        appPassword: String,
        service: String? = nil,
        authMode: AuthMode = .appPassword
    ) -> Bool {
        let key = handle.normalizedBlueskyHandle
        let password = appPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        let didSavePassword = CredentialKeychain.set(password, for: key)

        let account = SavedAccount(
            handle: key,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? key
                : name.trimmingCharacters(in: .whitespacesAndNewlines),
            did: did,
            avatarURL: avatarURL,
            hasAppPassword: authMode == .appPassword && didSavePassword,
            lastUsedAt: Date(),
            service: service,
            authMode: authMode
        )
        upsert(account)
        return didSavePassword
    }

    func touch(
        handle: String,
        name: String? = nil,
        did: String? = nil,
        avatarURL: URL? = nil,
        service: String? = nil,
        authMode: AuthMode? = nil
    ) {
        let key = handle.normalizedBlueskyHandle
        guard var account = account(for: key) else { return }
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedName.isEmpty {
            account.name = trimmedName
        }
        if let did, !did.isEmpty {
            account.did = did
        }
        if let avatarURL {
            account.avatarURL = avatarURL
        }
        if let service, !service.isEmpty {
            account.service = service
        }
        if let authMode {
            account.authMode = authMode
        }
        account.lastUsedAt = Date()
        upsert(account)
    }

    func remove(handle: String) {
        let key = handle.normalizedBlueskyHandle
        CredentialKeychain.remove(for: key)
        accounts.removeAll { $0.handle == key }
        persist()
    }

    func hydrateAvatarsFromArchive() {
        let keys = accounts.filter { $0.avatarURL == nil }.map(\.handle)
        guard !keys.isEmpty else { return }
        Task { @MainActor [weak self] in
            let archived = await SkeetArchiveStore.shared.accounts(handles: keys)
            guard let self else { return }
            for (handle, account) in archived {
                guard let avatarURL = account.avatarURL,
                      var saved = self.account(for: handle),
                      saved.avatarURL == nil else { continue }
                saved.avatarURL = avatarURL
                self.upsert(saved)
            }
        }
    }

    private func upsert(_ account: SavedAccount) {
        accounts.removeAll { $0.handle == account.handle }
        accounts.append(account)
        accounts.sort { $0.lastUsedAt > $1.lastUsedAt }
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        do {
            let decoded = try JSONDecoder().decode([SavedAccount].self, from: data)
            accounts = decoded.sorted { $0.lastUsedAt > $1.lastUsedAt }
        } catch {
            NSLog("Sunset: couldn’t read saved accounts: %@", error.localizedDescription)
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(accounts) else {
            NSLog("Sunset: couldn’t encode saved accounts")
            return
        }
        do {
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        } catch {
            NSLog("Sunset: couldn’t persist saved accounts: %@", error.localizedDescription)
        }
    }
}

private enum CredentialKeychain {
    private static let service = "Sunset Saved Accounts"

    static func string(for handle: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: handle,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else {
            return ""
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    @discardableResult
    static func set(_ value: String, for handle: String) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: handle
        ]

        guard !value.isEmpty else {
            remove(for: handle)
            return true
        }

        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        let updateStatus = SecItemUpdate(
            base as CFDictionary,
            attributes as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return true
        }
        guard updateStatus == errSecItemNotFound else {
            return false
        }

        var item = base
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func remove(for handle: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: handle
        ]
        SecItemDelete(query as CFDictionary)
    }
}
