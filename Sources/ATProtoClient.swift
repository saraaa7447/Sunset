import Foundation

// MARK: - Constants

enum ATProtoConstants {
    static let appName = "Sunset"
    static let defaultPDS = "https://bsky.social"
    static let chatProxyHeader = "did:web:api.bsky.chat#bsky_chat"
    static let skylensBase = "https://skylens.redflag.ps"
    static let plcBase = "https://plc.directory"
    static let publicHTTPTimeout: TimeInterval = 6.0
    static let publicCacheTTL: TimeInterval = 60.0
    static let publicFailureCooldown: TimeInterval = 300.0
    static let maxPublicResponseBytes = 2_000_000
    static let publicUserAgent = "Sunset/1.0 (macOS; public ATProto lookup)"

    static let maxPageSize = 100
    static let replyPageSize = 10
    static let detailAncestorLimit = 1000
    static let followerSnapshotPageSize = 100
    static let followerSnapshotMaxIDs = 2_000
    static let followerSnapshotMaxPages = 20
    static let followerSnapshotDeadlineMs = 7_000

    static let unsupportedPolls = "Bluesky skeets don’t support polls, so this poll could not be skeeted."
    static let unsupportedEdit = "Bluesky skeets can’t be edited after they’re published."
    static let unsupportedDMMedia = "Bluesky direct messages don’t support photo or video attachments."
    static let unsupportedLikesTab = "Bluesky only exposes your own liked skeets. You can’t view another account’s likes here."

    static var appSupportDir: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
        return support.appendingPathComponent(appName, isDirectory: true)
    }

    static var localBookmarksFile: URL {
        appSupportDir.appendingPathComponent("local_bookmarks.json")
    }
}

// MARK: - ATProto Error

struct ATProtoError: LocalizedError, Sendable {
    let statusCode: Int?
    let errorName: String
    let message: String

    init(statusCode: Int? = nil, errorName: String = "", message: String) {
        self.statusCode = statusCode
        self.errorName = errorName
        self.message = message
    }

    var errorDescription: String? { message }

    var isMethodNotFound: Bool {
        let text = "\(errorName) \(message)".lowercased()
        return text.contains("unknownmethod")
            || text.contains("method not found")
            || text.contains("method_not_found")
            || (text.contains("not found") && text.contains("bookmark"))
            || (statusCode == 501)
    }

    var isExpiredToken: Bool {
        let name = errorName.lowercased()
        let msg = message.lowercased()
        return name == "expiredtoken"
            || msg.contains("token has expired")
            || msg.contains("expired token")
    }

    var isNotFound: Bool {
        classifiedCode == "not_found"
    }

    var friendlyMessage: String {
        let lowered = "\(errorName) \(message)".lowercased()
        if isMethodNotFound {
            return "This Bluesky service doesn’t support that feature."
        }
        if lowered.contains("authfactor") || lowered.contains("two-factor") || lowered.contains("2fa") {
            return "This account requires two-factor authentication. Sign in with an app password instead."
        }
        if lowered.contains("app password") && (lowered.contains("direct message") || lowered.contains("dm") || lowered.contains("permission")) {
            return "This app password needs Direct Message access enabled in Bluesky settings."
        }
        if lowered.contains("app password") && (lowered.contains("invalid") || lowered.contains("expired") || lowered.contains("revoked")) {
            return "That app password is invalid or expired. Create a new one in Bluesky settings."
        }
        if statusCode == 429 || lowered.contains("rate limit") || lowered.contains("ratelimit") {
            return "Bluesky is rate limiting requests. Wait a moment and try again."
        }
        if lowered.contains("timed out") || lowered.contains("timeout") {
            return "Bluesky didn’t respond in time. Try again."
        }
        if statusCode == 401 || lowered.contains("expired") || lowered.contains("unauthorized") || errorName == "AuthenticationRequired" {
            return "Your Bluesky session expired. Sign in again with your handle and app password."
        }
        if lowered.contains("network") || lowered.contains("offline") || lowered.contains("cannot find host") || lowered.contains("could not connect") {
            return "Couldn’t reach Bluesky. Check your internet connection and try again."
        }
        if lowered.contains("poll") {
            return ATProtoConstants.unsupportedPolls
        }
        if lowered.contains("direct message") && lowered.contains("attach") {
            return ATProtoConstants.unsupportedDMMedia
        }
        if lowered.contains("text is too long") || lowered.contains("max_length") || lowered.contains("grapheme") {
            return "This skeet is longer than Bluesky allows."
        }
        if lowered.contains("not found") {
            return "That Bluesky item could not be found."
        }
        return message.isEmpty ? "Bluesky request failed." : message
    }

    var classifiedCode: String? {
        if isMethodNotFound { return nil }
        let text = "\(errorName) \(message)".lowercased()
        let nonDeletionMarkers = [
            "rate limit", "ratelimit", "timed out", "timeout", "network",
            "unauthorized", "expired", "authfactor", "two-factor", "2fa",
            "authentication", "unsupported", "doesn’t support", "does not support",
            "don’t support"
        ]
        if statusCode == 401 || statusCode == 429 {
            return nil
        }
        for marker in nonDeletionMarkers where text.contains(marker) {
            return nil
        }
        if text.contains("skeet") && text.contains("no longer available") {
            return "skeet_unavailable"
        }
        if statusCode == 404
            || text.contains("not found")
            || text.contains("could not be found")
            || text.contains("notfound")
            || text.contains("no such record")
            || errorName.lowercased().contains("notfound") {
            return "not_found"
        }
        return nil
    }
}

func classifyBridgeError(_ error: Error) -> BridgeError {
    if let bridge = error as? BridgeError {
        return bridge
    }
    if let atError = error as? ATProtoError {
        return .remote(atError.friendlyMessage, code: atError.classifiedCode)
    }
    if let urlError = error as? URLError {
        switch urlError.code {
        case .timedOut:
            return .remote("Bluesky didn’t respond in time. Try again.", code: nil)
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed:
            return .remote("Couldn’t reach Bluesky. Check your internet connection and try again.", code: nil)
        default:
            return .remote(urlError.localizedDescription, code: nil)
        }
    }
    let atError = ATProtoError(message: error.localizedDescription)
    return .remote(atError.friendlyMessage, code: atError.classifiedCode)
}

// MARK: - Session Model

struct ATProtoSession: Sendable {
    var handle: String
    var did: String
    var accessJwt: String
    var refreshJwt: String
    var pdsEndpoint: String

    init(
        handle: String,
        did: String,
        accessJwt: String,
        refreshJwt: String,
        pdsEndpoint: String = ATProtoConstants.defaultPDS
    ) {
        self.handle = handle
        self.did = did
        self.accessJwt = accessJwt
        self.refreshJwt = refreshJwt
        self.pdsEndpoint = pdsEndpoint.isEmpty ? ATProtoConstants.defaultPDS : pdsEndpoint
    }

    /// Compatible with Python `atproto` SDK's `export_session_string()` format (`:::`).
    func exportSessionString() -> String {
        [handle, did, accessJwt, refreshJwt, pdsEndpoint].joined(separator: ":::")
    }

    init?(sessionString: String) {
        let trimmed = sessionString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.components(separatedBy: ":::")
        guard parts.count >= 4 else { return nil }
        let handle = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let did = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        let access = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
        let refresh = parts[3].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !did.isEmpty, !access.isEmpty, !refresh.isEmpty else { return nil }
        let pds = parts.count >= 5 && !parts[4].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? parts[4].trimmingCharacters(in: .whitespacesAndNewlines)
            : ATProtoConstants.defaultPDS
        self.init(handle: handle, did: did, accessJwt: access, refreshJwt: refresh, pdsEndpoint: pds)
    }
}

// MARK: - Private Storage & Serialized Local Bookmarks

enum ATProtoStorage {
    static func ensureAppSupportDir() {
        let dir = ATProtoConstants.appSupportDir
        try? FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }

    static func writePrivateJSON(_ payload: Any, to url: URL) {
        ensureAppSupportDir()
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return }
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            NSLog("Sunset: couldn’t write %@ (%@)", url.lastPathComponent, error.localizedDescription)
        }
    }

    static func readJSON(from url: URL) -> Any? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    static func sessionString(from value: Any?) -> String? {
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let dict = value as? [String: Any] {
            for key in ["session", "session_string", "auth_token", "ct0"] {
                if let candidate = dict[key] as? String {
                    let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
        }
        return nil
    }
}

/// Serializes all reads and atomic read-modify-writes to `local_bookmarks.json`
/// so concurrent actions can never truncate or corrupt local bookmarks.
actor LocalBookmarkStore {
    static let shared = LocalBookmarkStore()

    private var cachedURIs: [String]?

    private func loadIfNeeded() -> [String] {
        if let cachedURIs {
            return cachedURIs
        }
        let payload = ATProtoStorage.readJSON(from: ATProtoConstants.localBookmarksFile)
        let items: [Any]
        if let dict = payload as? [String: Any] {
            items = (dict["uris"] as? [Any]) ?? (dict["bookmarks"] as? [Any]) ?? []
        } else if let list = payload as? [Any] {
            items = list
        } else {
            items = []
        }
        let normalized = Self.deduplicate(items.compactMap { $0 as? String })
        cachedURIs = normalized
        return normalized
    }

    func uris() -> [String] {
        loadIfNeeded()
    }

    func uriSet() -> Set<String> {
        Set(loadIfNeeded())
    }

    func add(_ newURIs: [String]) {
        var current = loadIfNeeded()
        var changed = false
        for uri in newURIs where !uri.isEmpty && !current.contains(uri) {
            current.append(uri)
            changed = true
        }
        guard changed else { return }
        persist(current)
    }

    func remove(_ removable: Set<String>) {
        guard !removable.isEmpty else { return }
        let current = loadIfNeeded()
        let filtered = current.filter { !removable.contains($0) }
        guard filtered.count != current.count else { return }
        persist(filtered)
    }

    private func persist(_ uris: [String]) {
        let unique = Self.deduplicate(uris)
        cachedURIs = unique
        ATProtoStorage.writePrivateJSON(["uris": unique], to: ATProtoConstants.localBookmarksFile)
    }

    private static func deduplicate(_ uris: [String]) -> [String] {
        var unique: [String] = []
        var seen: Set<String> = []
        for uri in uris where !uri.isEmpty && !seen.contains(uri) {
            seen.insert(uri)
            unique.append(uri)
        }
        return unique
    }
}

// MARK: - Public JSON Cache (Skylens & PLC)

actor PublicJSONCache {
    private var cache: [String: (Date, Any)] = [:]
    private var failures: [String: (Date, String)] = [:]
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = ATProtoConstants.publicHTTPTimeout
        config.timeoutIntervalForResource = ATProtoConstants.publicHTTPTimeout
        self.session = URLSession(configuration: config)
    }

    func fetch(
        urlString: String,
        cacheKey: String,
        service: String,
        force: Bool = false
    ) async -> [String: Any] {
        let now = Date()
        if !force {
            if let cached = cache[cacheKey], now.timeIntervalSince(cached.0) < ATProtoConstants.publicCacheTTL {
                return ["available": true, "data": cached.1, "error": NSNull(), "cached": true]
            }
            if let failed = failures[cacheKey], now.timeIntervalSince(failed.0) < ATProtoConstants.publicFailureCooldown {
                return ["available": false, "data": NSNull(), "error": failed.1, "cached": true]
            }
        }

        guard let url = URL(string: urlString) else {
            let msg = "\(service) lookup failed: invalid URL"
            failures[cacheKey] = (now, msg)
            return ["available": false, "data": NSNull(), "error": msg, "cached": false]
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = ATProtoConstants.publicHTTPTimeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(ATProtoConstants.publicUserAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                let msg = Self.publicErrorMessage(service: service, statusCode: http.statusCode, error: nil)
                failures[cacheKey] = (now, msg)
                return ["available": false, "data": NSNull(), "error": msg, "cached": false]
            }
            if data.count > ATProtoConstants.maxPublicResponseBytes {
                let msg = "\(service) lookup failed: public response was too large"
                failures[cacheKey] = (now, msg)
                return ["available": false, "data": NSNull(), "error": msg, "cached": false]
            }
            let json = try JSONSerialization.jsonObject(with: data)
            guard json is [String: Any] || json is [Any] else {
                let msg = "\(service) lookup failed: unexpected response shape"
                failures[cacheKey] = (now, msg)
                return ["available": false, "data": NSNull(), "error": msg, "cached": false]
            }
            cache[cacheKey] = (now, json)
            failures.removeValue(forKey: cacheKey)
            return ["available": true, "data": json, "error": NSNull(), "cached": false]
        } catch {
            let msg = Self.publicErrorMessage(service: service, statusCode: nil, error: error)
            failures[cacheKey] = (now, msg)
            return ["available": false, "data": NSNull(), "error": msg, "cached": false]
        }
    }

    private static func publicErrorMessage(service: String, statusCode: Int?, error: Error?) -> String {
        if statusCode == 503 {
            return "\(service) is temporarily unavailable. Try again shortly."
        }
        if statusCode == 429 {
            return "\(service) is rate limiting requests. Try again shortly."
        }
        if statusCode == 404 {
            return "\(service) has no public record for this account."
        }
        if let statusCode {
            return "\(service) request failed: HTTP \(statusCode)"
        }
        if let urlError = error as? URLError {
            if urlError.code == .timedOut {
                return "\(service) didn’t respond in time."
            }
            return "Couldn’t reach \(service). Check your internet connection."
        }
        let detail = error?.localizedDescription ?? "unknown error"
        if detail.lowercased().contains("timed out") || detail.lowercased().contains("timeout") {
            return "\(service) didn’t respond in time."
        }
        return "\(service) lookup failed: \(detail)"
    }
}

// MARK: - Native XRPC Client

actor ATProtoClient {
    private var session: ATProtoSession?
    private var cachedMe: [String: Any]?
    private var isRefreshing = false
    private var refreshWaiters: [CheckedContinuation<Void, Error>] = []
    private let urlSession: URLSession

    init() {
        // Ephemeral configuration with no URLCache or cookie storage so
        // authenticated XRPC responses, bearer tokens, and DMs never touch disk.
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 75
        config.httpAdditionalHeaders = [
            "User-Agent": "Sunset/1.0 (macOS)"
        ]
        self.urlSession = URLSession(configuration: config)
    }

    var currentSession: ATProtoSession? { session }
    var currentDID: String? { session?.did }
    var currentHandle: String? { session?.handle }
    var cachedProfile: [String: Any]? { cachedMe }

    func setCachedProfile(_ profile: [String: Any]?) {
        cachedMe = profile
    }

    func reset() {
        session = nil
        cachedMe = nil
    }

    func exportSessionString() -> String? {
        session?.exportSessionString()
    }

    // MARK: Auth

    func login(identifier: String, password: String) async throws -> (session: ATProtoSession, profile: [String: Any]) {
        let body: [String: Any] = [
            "identifier": identifier,
            "password": password
        ]
        let response = try await rawPost(
            baseURL: ATProtoConstants.defaultPDS,
            nsid: "com.atproto.server.createSession",
            body: body,
            bearerToken: nil,
            useChatProxy: false
        )
        let newSession = try parseSessionResponse(response, fallbackPDS: ATProtoConstants.defaultPDS)
        self.session = newSession
        _ = SessionKeychain.saveSessionString(newSession.exportSessionString())

        let profile = try await xrpcGet(
            nsid: "app.bsky.actor.getProfile",
            query: [("actor", newSession.did)]
        )
        self.cachedMe = profile
        return (newSession, profile)
    }

    func restore(sessionString: String) async throws -> ATProtoSession {
        guard let parsed = ATProtoSession(sessionString: sessionString) else {
            throw ATProtoError(message: "Invalid Sunset session string.")
        }
        self.session = parsed
        self.cachedMe = nil

        // Validate / refresh if accessJwt is expired.
        do {
            let info = try await xrpcGet(nsid: "com.atproto.server.getSession", query: [])
            if let did = info["did"] as? String, !did.isEmpty {
                var updated = self.session ?? parsed
                updated.did = did
                if let handle = info["handle"] as? String, !handle.isEmpty {
                    updated.handle = handle
                }
                if let pds = extractPDS(from: info["didDoc"]), !pds.isEmpty {
                    updated.pdsEndpoint = pds
                }
                self.session = updated
            }
        } catch let err as ATProtoError where err.isExpiredToken || err.statusCode == 401 {
            try await refreshSession()
        }

        guard let active = self.session else {
            throw ATProtoError(statusCode: 401, message: "Your Bluesky session expired.")
        }
        _ = SessionKeychain.saveSessionString(active.exportSessionString())
        return active
    }

    func ensureSession() async throws -> ATProtoSession {
        if let session {
            return session
        }
        if let str = SessionKeychain.loadSessionString() {
            return try await restore(sessionString: str)
        }
        throw ATProtoError(message: "No Sunset session is configured. Sign in with your handle and app password first.")
    }

    func refreshSession() async throws {
        if isRefreshing {
            try await withCheckedThrowingContinuation { continuation in
                refreshWaiters.append(continuation)
            }
            return
        }

        guard let current = session else {
            throw ATProtoError(statusCode: 401, message: "Your Bluesky session expired.")
        }

        isRefreshing = true
        do {
            let response = try await rawPost(
                baseURL: current.pdsEndpoint,
                nsid: "com.atproto.server.refreshSession",
                body: nil,
                bearerToken: current.refreshJwt,
                useChatProxy: false
            )
            let refreshed = try parseSessionResponse(response, fallbackPDS: current.pdsEndpoint)
            self.session = refreshed
            _ = SessionKeychain.saveSessionString(refreshed.exportSessionString())
            isRefreshing = false
            let waiters = refreshWaiters
            refreshWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
        } catch {
            isRefreshing = false
            let waiters = refreshWaiters
            refreshWaiters.removeAll()
            for waiter in waiters { waiter.resume(throwing: error) }
            throw error
        }
    }

    // MARK: XRPC Requests

    func xrpcGet(
        nsid: String,
        query: [(String, String?)] = [],
        useChatProxy: Bool = false
    ) async throws -> [String: Any] {
        let active = try await ensureSession()
        do {
            return try await rawGet(
                baseURL: active.pdsEndpoint,
                nsid: nsid,
                query: query,
                bearerToken: active.accessJwt,
                useChatProxy: useChatProxy
            )
        } catch let err as ATProtoError where err.isExpiredToken {
            try await refreshSession()
            let refreshed = try await ensureSession()
            return try await rawGet(
                baseURL: refreshed.pdsEndpoint,
                nsid: nsid,
                query: query,
                bearerToken: refreshed.accessJwt,
                useChatProxy: useChatProxy
            )
        }
    }

    func xrpcPost(
        nsid: String,
        body: [String: Any]? = nil,
        useChatProxy: Bool = false
    ) async throws -> [String: Any] {
        let active = try await ensureSession()
        do {
            return try await rawPost(
                baseURL: active.pdsEndpoint,
                nsid: nsid,
                body: body,
                bearerToken: active.accessJwt,
                useChatProxy: useChatProxy
            )
        } catch let err as ATProtoError where err.isExpiredToken {
            try await refreshSession()
            let refreshed = try await ensureSession()
            return try await rawPost(
                baseURL: refreshed.pdsEndpoint,
                nsid: nsid,
                body: body,
                bearerToken: refreshed.accessJwt,
                useChatProxy: useChatProxy
            )
        }
    }

    func uploadBlob(data: Data, mimeType: String? = nil) async throws -> [String: Any] {
        let active = try await ensureSession()
        let resolvedMime = mimeType ?? Self.sniffMimeType(data)
        do {
            return try await rawUploadBlob(
                baseURL: active.pdsEndpoint,
                data: data,
                mimeType: resolvedMime,
                bearerToken: active.accessJwt
            )
        } catch let err as ATProtoError where err.isExpiredToken {
            try await refreshSession()
            let refreshed = try await ensureSession()
            return try await rawUploadBlob(
                baseURL: refreshed.pdsEndpoint,
                data: data,
                mimeType: resolvedMime,
                bearerToken: refreshed.accessJwt
            )
        }
    }

    // MARK: Low-Level HTTP

    private func rawGet(
        baseURL: String,
        nsid: String,
        query: [(String, String?)],
        bearerToken: String?,
        useChatProxy: Bool
    ) async throws -> [String: Any] {
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard var components = URLComponents(string: "\(trimmedBase)/xrpc/\(nsid)") else {
            throw ATProtoError(message: "Invalid XRPC URL for \(nsid)")
        }
        let items = query.compactMap { key, value -> URLQueryItem? in
            guard let value, !value.isEmpty else { return nil }
            return URLQueryItem(name: key, value: value)
        }
        if !items.isEmpty {
            components.queryItems = items
        }
        guard let url = components.url else {
            throw ATProtoError(message: "Invalid XRPC query URL for \(nsid)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearerToken, !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        if useChatProxy {
            request.setValue(ATProtoConstants.chatProxyHeader, forHTTPHeaderField: "atproto-proxy")
        }
        return try await perform(request)
    }

    private func rawPost(
        baseURL: String,
        nsid: String,
        body: [String: Any]?,
        bearerToken: String?,
        useChatProxy: Bool
    ) async throws -> [String: Any] {
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: "\(trimmedBase)/xrpc/\(nsid)") else {
            throw ATProtoError(message: "Invalid XRPC URL for \(nsid)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearerToken, !bearerToken.isEmpty {
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        }
        if useChatProxy {
            request.setValue(ATProtoConstants.chatProxyHeader, forHTTPHeaderField: "atproto-proxy")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
        }
        return try await perform(request)
    }

    private func rawUploadBlob(
        baseURL: String,
        data: Data,
        mimeType: String,
        bearerToken: String
    ) async throws -> [String: Any] {
        let trimmedBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let url = URL(string: "\(trimmedBase)/xrpc/com.atproto.repo.uploadBlob") else {
            throw ATProtoError(message: "Invalid XRPC URL for uploadBlob")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = data
        return try await perform(request)
    }

    private func perform(_ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ATProtoError(message: "Unexpected non-HTTP response from Bluesky.")
        }

        if !(200..<300).contains(http.statusCode) {
            var errorName = ""
            var errorMessage = "HTTP \(http.statusCode)"
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                errorName = (json["error"] as? String) ?? ""
                errorMessage = (json["message"] as? String) ?? errorName
            } else if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                errorMessage = String(text.prefix(300))
            }
            throw ATProtoError(statusCode: http.statusCode, errorName: errorName, message: errorMessage)
        }

        if data.isEmpty {
            return [:]
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            return [:]
        }
        if let dict = object as? [String: Any] {
            return dict
        }
        return ["data": object]
    }

    private func parseSessionResponse(_ response: [String: Any], fallbackPDS: String) throws -> ATProtoSession {
        guard let did = response["did"] as? String, !did.isEmpty,
              let accessJwt = response["accessJwt"] as? String, !accessJwt.isEmpty,
              let refreshJwt = response["refreshJwt"] as? String, !refreshJwt.isEmpty else {
            throw ATProtoError(message: "Bluesky did not return a valid session.")
        }
        let handle = (response["handle"] as? String) ?? did
        let pds = extractPDS(from: response["didDoc"]) ?? fallbackPDS
        return ATProtoSession(
            handle: handle,
            did: did,
            accessJwt: accessJwt,
            refreshJwt: refreshJwt,
            pdsEndpoint: pds
        )
    }

    private func extractPDS(from didDoc: Any?) -> String? {
        guard let doc = didDoc as? [String: Any],
              let services = doc["service"] as? [[String: Any]] else {
            return nil
        }
        for service in services {
            let id = (service["id"] as? String) ?? ""
            if id.hasSuffix("#atproto_pds") {
                if let endpoint = (service["serviceEndpoint"] as? String) ?? (service["endpoint"] as? String),
                   !endpoint.isEmpty {
                    return endpoint
                }
            }
        }
        return nil
    }

    static func sniffMimeType(_ data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return "image/jpeg"
        }
        if bytes.count >= 8 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 {
            return "image/png"
        }
        if bytes.count >= 6 && bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 {
            return "image/gif"
        }
        if bytes.count >= 12 && bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46
            && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50 {
            return "image/webp"
        }
        if bytes.count >= 8 && bytes[4] == 0x66 && bytes[5] == 0x74 && bytes[6] == 0x79 && bytes[7] == 0x70 {
            if bytes.count >= 12 && bytes[8] == 0x71 && bytes[9] == 0x74 {
                return "video/quicktime"
            }
            return "video/mp4"
        }
        return "application/octet-stream"
    }
}
