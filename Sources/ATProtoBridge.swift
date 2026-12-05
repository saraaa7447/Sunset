import Foundation

enum BridgeError: LocalizedError {
    case notRunning
    case processExited(String)
    case invalidResponse(String)
    case remote(String, code: String?)
    case timedOut(String)

    var errorCode: String? {
        guard case .remote(_, let code) = self else { return nil }
        return code
    }

    var errorDescription: String? {
        switch self {
        case .notRunning:
            return "The Bluesky client is not running."
        case .processExited(let detail):
            return "The Bluesky client stopped (\(detail))."
        case .invalidResponse(let detail):
            return "Invalid response from Bluesky: \(detail)"
        case .remote(let detail, _):
            return detail
        case .timedOut(let method):
            if method == "create_skeet" {
                return "Bluesky did not respond in time. Check your profile before trying again; the Skeet may have been accepted."
            }
            return "Bluesky did not respond in time. Try again."
        }
    }
}

/// Writer-preferring async readers-writer gate so local bookmark mutations
/// (`bookmark`, `unbookmark`) never run concurrently with any other action.
actor BridgeActionCoordinator {
    private var activeReaders = 0
    private var activeWriter = false
    private var readerWaiters: [CheckedContinuation<Void, Never>] = []
    private var writerWaiters: [CheckedContinuation<Void, Never>] = []

    func acquireShared() async {
        if !activeWriter && writerWaiters.isEmpty {
            activeReaders += 1
            return
        }
        await withCheckedContinuation { continuation in
            readerWaiters.append(continuation)
        }
    }

    func releaseShared() {
        activeReaders = max(0, activeReaders - 1)
        if activeReaders == 0 && !writerWaiters.isEmpty {
            activeWriter = true
            let next = writerWaiters.removeFirst()
            next.resume()
        }
    }

    func acquireExclusive() async {
        if !activeWriter && activeReaders == 0 {
            activeWriter = true
            return
        }
        await withCheckedContinuation { continuation in
            writerWaiters.append(continuation)
        }
    }

    func releaseExclusive() {
        activeWriter = false
        if !writerWaiters.isEmpty {
            activeWriter = true
            let next = writerWaiters.removeFirst()
            next.resume()
        } else if !readerWaiters.isEmpty {
            let waiters = readerWaiters
            readerWaiters.removeAll()
            activeReaders += waiters.count
            for waiter in waiters {
                waiter.resume()
            }
        }
    }
}

/// Native Swift AT Protocol client implementing the Sunset RPC contract
/// directly over URLSession without any Python runtime or child process.
final class ATProtoBridge: @unchecked Sendable {
    let client = ATProtoClient()
    let publicCache = PublicJSONCache()
    private let actionCoordinator = BridgeActionCoordinator()
    private let stateLock = NSLock()
    private var running = true

    var isRunning: Bool {
        stateLock.withLock { running }
    }

    func start() {
        stateLock.withLock { running = true }
    }

    func stop() {
        stateLock.withLock { running = false }
        Task {
            await client.reset()
        }
    }

    func request(
        method: String,
        params: [String: Any] = [:],
        timeout: TimeInterval = 75
    ) async throws -> Any {
        if Task.isCancelled {
            throw CancellationError()
        }
        start()

        let isExclusive = method == "bookmark" || method == "unbookmark"
        if isExclusive {
            await actionCoordinator.acquireExclusive()
        } else {
            await actionCoordinator.acquireShared()
        }

        do {
            let result = try await dispatch(method: method, params: params)
            if isExclusive {
                await actionCoordinator.releaseExclusive()
            } else {
                await actionCoordinator.releaseShared()
            }
            return result
        } catch is CancellationError {
            if isExclusive {
                await actionCoordinator.releaseExclusive()
            } else {
                await actionCoordinator.releaseShared()
            }
            throw CancellationError()
        } catch {
            if isExclusive {
                await actionCoordinator.releaseExclusive()
            } else {
                await actionCoordinator.releaseShared()
            }
            throw classifyBridgeError(error)
        }
    }

    // MARK: Dispatch

    private func dispatch(method: String, params: [String: Any]) async throws -> [String: Any] {
        switch method {
        case "ping": return ping()
        case "login_with_token": return try await loginWithToken(params)
        case "set_cookies": return try await setCookies(params)
        case "load_cookies": return try await loadCookies(params)
        case "home_timeline": return try await homeTimeline(params)
        case "following_timeline": return try await homeTimeline(params)
        case "bookmarks": return try await bookmarksMethod(params)
        case "search": return try await search(params)
        case "trends": return try await trends()
        case "lists": return try await lists()
        case "list_skeets": return try await listSkeets(params)
        case "user_lists": return try await userLists(params)
        case "list_management_lists": return try await listManagementLists(params)
        case "list_create": return try await listCreate(params)
        case "list_delete": return try await listDelete(params)
        case "list_add_member": return try await listAddMember(params)
        case "list_remove_member": return try await listRemoveMember(params)
        case "list_members": return try await listMembers(params)
        case "profile": return try await profile(params)
        case "profile_user": return try await profileUser(params)
        case "profile_connections": return try await profileConnections(params)
        case "follower_ids": return try await followerIDs(params)
        case "account_details": return try await accountDetails(params)
        case "profile_skeets", "skeets": return try await profileSkeets(params)
        case "skeet_detail": return try await skeetDetail(params)
        case "notifications": return try await notifications(params)
        case "user": return try await profile(params)
        case "like": return try await like(params)
        case "unlike": return try await unlike(params)
        case "reskeet": return try await reskeet(params)
        case "unreskeet": return try await unreskeet(params)
        case "bookmark": return try await bookmark(params)
        case "unbookmark": return try await unbookmark(params)
        case "follow": return try await follow(params)
        case "unfollow": return try await unfollow(params)
        case "block": return try await block(params)
        case "create_skeet": return try await createSkeet(params)
        case "edit_skeet": throw ATProtoError(message: ATProtoConstants.unsupportedEdit)
        case "delete_skeet": return try await deleteSkeet(params)
        case "set_pinned_post": return try await setPinnedPost(params)
        case "vote_poll": throw ATProtoError(message: ATProtoConstants.unsupportedPolls)
        case "dm_conversations": return try await dmConversations(params)
        case "dm_history": return try await dmHistory(params)
        case "send_dm": return try await sendDM(params)
        case "delete_dm": return try await deleteDM(params)
        case "dm_reaction": return try await dmReaction(params)
        case "skeet_likes": return try await skeetLikes(params)
        case "skeet_reskeets": return try await skeetReskeets(params)
        case "skeet_quotes": return try await skeetQuotes(params)
        case "notification_unread_count": return try await notificationUnreadCount(params)
        case "mark_notifications_read": return try await markNotificationsRead(params)
        case "dm_unread_counts": return try await dmUnreadCounts()
        case "mark_dm_read": return try await markDMRead(params)
        case "mark_all_dm_read": return try await markAllDMRead()
        case "mute_user": return try await muteUser(params)
        case "unmute_user": return try await unmuteUser(params)
        case "muted_users": return try await mutedUsers(params)
        case "blocked_users": return try await blockedUsers(params)
        case "unblock_user": return try await unblockUser(params)
        default:
            throw ATProtoError(message: "Unknown bridge method: \(method)")
        }
    }

    // MARK: Common Helpers

    func myDID() async throws -> String {
        let session = try await client.ensureSession()
        guard !session.did.isEmpty else {
            throw ATProtoError(message: "Couldn’t determine the signed-in Bluesky account.")
        }
        return session.did
    }

    func viewerDID() async -> String? {
        try? await myDID()
    }

    func myProfile() async throws -> [String: Any] {
        let did = try await myDID()
        if let cached = await client.cachedProfile {
            return ATProtoSerializers.serializeUser(cached, viewerDID: did)
        }
        let fetched = try await client.xrpcGet(nsid: "app.bsky.actor.getProfile", query: [("actor", did)])
        await client.setCachedProfile(fetched)
        return ATProtoSerializers.serializeUser(fetched, viewerDID: did)
    }

    func bookmarkedURIs() async -> Set<String> {
        await LocalBookmarkStore.shared.uriSet()
    }

    func resolveActor(_ actor: Any?) async throws -> String {
        guard let actor, !(actor is NSNull) else {
            throw ATProtoError(message: "A Bluesky handle or DID is required.")
        }
        var text = ATProtoHelpers.str(actor).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("did:") {
            return text
        }
        if text.contains("://") || text.hasPrefix("bsky.app/") {
            let parsed = ATProtoHelpers.parseRef(text)
            if let handle = parsed["handle"], !handle.isEmpty {
                text = handle
            }
        }
        if text.hasPrefix("@") {
            text = String(text.dropFirst())
        }
        guard !text.isEmpty else {
            throw ATProtoError(message: "A Bluesky handle or DID is required.")
        }
        let response = try await client.xrpcGet(
            nsid: "com.atproto.identity.resolveHandle",
            query: [("handle", text)]
        )
        guard let did = ATProtoHelpers.nonEmptyStr(response["did"]) else {
            throw ATProtoError(message: "Couldn’t resolve the Bluesky handle \(text).")
        }
        return did
    }

    func resolveSkeet(_ value: Any?, fallbackDID: String? = nil) async throws -> (uri: String, cid: String?, post: [String: Any]) {
        let parsed = ATProtoHelpers.parseRef(value)
        var uri = parsed["uri"] ?? ""
        if uri.isEmpty {
            let handle = parsed["handle"] ?? (fallbackDID?.hasPrefix("did:") == true ? fallbackDID : nil)
            let rkey = parsed["rkey"]
            guard let handle, !handle.isEmpty, let rkey, !rkey.isEmpty else {
                throw ATProtoError(message: "A Bluesky skeet link or AT URI is required.")
            }
            let did = try await resolveActor(handle)
            uri = "at://\(did)/app.bsky.feed.post/\(rkey)"
        }

        var cid = parsed["cid"]
        let response = try await client.xrpcGet(nsid: "app.bsky.feed.getPosts", query: [("uris", uri)])
        let posts = ATProtoHelpers.array(response["posts"])
        guard let first = posts.first as? [String: Any] else {
            throw ATProtoError(message: "That Bluesky skeet is no longer available.")
        }
        if cid == nil || cid?.isEmpty == true {
            cid = ATProtoHelpers.nonEmptyStr(first["cid"])
        }
        return (uri, cid, first)
    }

    func fetchSkeets(_ uris: [String]) async -> [String: [String: Any]] {
        var unique: [String] = []
        var seen: Set<String> = []
        for uri in uris where !uri.isEmpty && !seen.contains(uri) {
            seen.insert(uri)
            unique.append(uri)
        }
        var found: [String: [String: Any]] = [:]
        for chunk in ATProtoHelpers.chunked(unique, size: 25) {
            let query = chunk.map { ("uris", Optional($0)) }
            if let response = try? await client.xrpcGet(nsid: "app.bsky.feed.getPosts", query: query) {
                for raw in ATProtoHelpers.array(response["posts"]) {
                    let post = ATProtoHelpers.dict(raw)
                    if let uri = ATProtoHelpers.nonEmptyStr(post["uri"]) {
                        found[uri] = post
                    }
                }
            }
        }
        return found
    }

    func attachReplyContexts(_ skeets: [[String: Any]], viewer: String?) async -> [[String: Any]] {
        let parentURIs = skeets.compactMap { ATProtoHelpers.nonEmptyStr($0["reply_to_id"]) }
        guard !parentURIs.isEmpty else { return skeets }
        let parents = await fetchSkeets(parentURIs)
        return skeets.map { skeet in
            guard let parentURI = ATProtoHelpers.nonEmptyStr(skeet["reply_to_id"]) else { return skeet }
            var copy = skeet
            copy["reply_context"] = ATProtoSerializers.embeddedSkeet(parents[parentURI], viewerDID: viewer) ?? NSNull()
            return copy
        }
    }

    func viewerFollowingDIDs(viewer: String?, maxPages: Int = 10, limit: Int = 100) async -> Set<String> {
        guard let viewer, !viewer.isEmpty else { return [] }
        var dids: Set<String> = []
        var cursor: String? = nil
        for _ in 0..<maxPages {
            guard let response = try? await client.xrpcGet(
                nsid: "app.bsky.graph.getFollows",
                query: [("actor", viewer), ("limit", String(limit)), ("cursor", cursor)]
            ) else { break }
            for raw in ATProtoHelpers.array(response["follows"]) {
                if let did = ATProtoHelpers.nonEmptyStr(ATProtoHelpers.dict(raw)["did"]) {
                    dids.insert(did)
                }
            }
            cursor = ATProtoHelpers.resultCursor(response)
            if cursor == nil { break }
        }
        return dids
    }

    func hydrateConnectionRelationships(viewer: String?, profiles: [Any]) async -> [[String: Any]] {
        var items = profiles.map { ATProtoHelpers.dict($0) }
        guard let viewer, !viewer.isEmpty, !items.isEmpty else { return items }

        var dids: [String] = []
        for item in items {
            let did = ATProtoHelpers.firstStr(item, ["did", "id"])
            if !did.isEmpty && !dids.contains(did) {
                dids.append(did)
            }
        }
        guard !dids.isEmpty else { return items }

        var relationships: [String: [String: Any]] = [:]
        for chunk in ATProtoHelpers.chunked(dids, size: 30) {
            var query: [(String, String?)] = [("actor", viewer)]
            for did in chunk { query.append(("others", did)) }
            do {
                let response = try await client.xrpcGet(nsid: "app.bsky.graph.getRelationships", query: query)
                for raw in ATProtoHelpers.array(response["relationships"]) {
                    let data = ATProtoHelpers.dict(raw)
                    if let did = ATProtoHelpers.nonEmptyStr(data["did"]) {
                        relationships[did] = data
                    }
                }
            } catch {
                let followingDIDs = await viewerFollowingDIDs(viewer: viewer)
                if !followingDIDs.isEmpty {
                    for idx in items.indices {
                        let did = ATProtoHelpers.firstStr(items[idx], ["did", "id"])
                        var viewerState = ATProtoHelpers.dict(items[idx]["viewer"])
                        viewerState["following"] = followingDIDs.contains(did)
                        items[idx]["viewer"] = viewerState
                    }
                }
                return items
            }
        }

        for idx in items.indices {
            let did = ATProtoHelpers.firstStr(items[idx], ["did", "id"])
            guard let rel = relationships[did] else { continue }
            var viewerState = ATProtoHelpers.dict(items[idx]["viewer"])
            viewerState["following"] = rel["following"] ?? NSNull()
            viewerState["followedBy"] = rel["followedBy"] ?? rel["followed_by"] ?? NSNull()
            items[idx]["viewer"] = viewerState
        }
        return items
    }

    func hydrateProfileMap(_ profiles: inout [String: Any]) async {
        let missing = profiles.compactMap { did, profile -> String? in
            guard !did.isEmpty && !ATProtoHelpers.profileHasIdentity(profile) else { return nil }
            return did
        }.sorted()

        for chunk in ATProtoHelpers.chunked(missing, size: 25) {
            let query = chunk.map { ("actors", Optional($0)) }
            guard let response = try? await client.xrpcGet(nsid: "app.bsky.actor.getProfiles", query: query) else {
                continue
            }
            for raw in ATProtoHelpers.array(response["profiles"]) {
                let profile = ATProtoHelpers.dict(raw)
                if let did = ATProtoHelpers.nonEmptyStr(profile["did"]) {
                    profiles[did] = profile
                }
            }
        }
    }

    func hydratePublicEntries(_ entries: [[String: Any]], viewer: String?) async -> [[String: Any]] {
        let dids = Array(Set(entries.compactMap { entry -> String? in
            guard ATProtoHelpers.str(entry["kind"]) == "account" else { return nil }
            return ATProtoHelpers.nonEmptyStr(entry["did"])
        })).sorted()

        var profiles: [String: [String: Any]] = [:]
        for chunk in ATProtoHelpers.chunked(dids, size: 25) {
            let query = chunk.map { ("actors", Optional($0)) }
            if let response = try? await client.xrpcGet(nsid: "app.bsky.actor.getProfiles", query: query) {
                for raw in ATProtoHelpers.array(response["profiles"]) {
                    let serialized = ATProtoSerializers.serializeUser(raw, viewerDID: viewer)
                    if let id = ATProtoHelpers.nonEmptyStr(serialized["id"]) {
                        profiles[id] = serialized
                    }
                }
            }
        }

        let listURIs = Array(Set(entries.compactMap { entry -> String? in
            guard ATProtoHelpers.str(entry["kind"]) == "list" else { return nil }
            return ATProtoHelpers.nonEmptyStr(entry["list_uri"])
        })).sorted()

        var hydratedLists: [String: [String: Any]] = [:]
        for uri in listURIs {
            if let detail = try? await client.xrpcGet(nsid: "app.bsky.graph.getList", query: [("list", uri)]),
               let listItem = detail["list"] {
                hydratedLists[uri] = ATProtoSerializers.serializeListSummary(listItem)
            }
        }

        return entries.map { entry in
            var copy = entry
            if ATProtoHelpers.str(copy["kind"]) == "account" {
                let did = ATProtoHelpers.str(copy["did"])
                let profile = profiles[did] ?? [:]
                let handle = ATProtoHelpers.nonEmptyStr(profile["handle"]) ?? did
                copy["handle"] = handle
                copy["display_name"] = ATProtoHelpers.nonEmptyStr(profile["name"]) ?? handle
                copy["avatar_url"] = ATProtoHelpers.str(profile["profile_image_url"])
                return copy
            }
            let listURI = ATProtoHelpers.str(copy["list_uri"])
            let summary = hydratedLists[listURI] ?? [:]
            copy["list_name"] = ATProtoHelpers.nonEmptyStr(summary["name"]) ?? "Unnamed list"
            copy["list_purpose"] = ATProtoHelpers.str(summary["purpose"])
            copy["list_owner_handle"] = ATProtoHelpers.nonEmptyStr(summary["owner_handle"]) ?? ATProtoHelpers.str(copy["list_owner_handle"])
            copy["list_description"] = ATProtoHelpers.str(summary["description"])
            return copy
        }
    }

    // MARK: Auth & Session Methods

    private func ping() -> [String: Any] {
        [
            "ok": true,
            "app": ATProtoConstants.appName,
            "sdk": "swift-native",
            "sdk_version": "1.0",
            "time_ms": ATProtoHelpers.nowMs(),
        ]
    }

    private func loginWithToken(_ params: [String: Any]) async throws -> [String: Any] {
        let rawHandle = ATProtoHelpers.firstStr(params, ["handle", "login", "identifier", "auth_token", "username"])
        let password = ATProtoHelpers.firstStr(params, ["password", "app_password", "ct0", "token"])
        let handle = rawHandle.hasPrefix("@") ? String(rawHandle.dropFirst()) : rawHandle
        guard !handle.isEmpty, !password.isEmpty else {
            throw ATProtoError(message: "Enter your Bluesky handle and app password.")
        }

        let (session, profile) = try await client.login(identifier: handle, password: password)
        let sessionString = session.exportSessionString()
        let user = ATProtoSerializers.serializeUser(profile, viewerDID: session.did)
        return [
            "user": user,
            "cookies": ["session": sessionString],
            "cookie_count": sessionString.isEmpty ? 0 : 1,
            "has_session": !sessionString.isEmpty,
        ]
    }

    private func setCookies(_ params: [String: Any]) async throws -> [String: Any] {
        let source: Any = params["cookies"] ?? params
        guard let sessionString = ATProtoStorage.sessionString(from: source) else {
            throw ATProtoError(message: "No Sunset session string was provided.")
        }
        let session = try await client.restore(sessionString: sessionString)
        let exported = session.exportSessionString()
        var result: [String: Any] = [
            "ok": true,
            "cookie_count": 1,
            "has_session": true,
            "cookies": ["session": exported],
        ]
        if let user = try? await myProfile() {
            result["user"] = user
        }
        return result
    }

    private func loadCookies(_ params: [String: Any]) async throws -> [String: Any] {
        guard let sessionString = SessionKeychain.loadSessionString() else {
            return ["ok": false, "cookie_count": 0, "has_session": false]
        }
        return try await setCookies(["session": sessionString])
    }

    // MARK: Timelines, Bookmarks, Search, Trends

    private func homeTimeline(_ params: [String: Any]) async throws -> [String: Any] {
        let count = ATProtoHelpers.clampCount(params["count"], default: 40)
        let viewer = await viewerDID()
        let bookmarks = await bookmarkedURIs()
        let response = try await client.xrpcGet(
            nsid: "app.bsky.feed.getTimeline",
            query: [("limit", String(count)), ("cursor", ATProtoHelpers.requestCursor(params))]
        )
        var result = ATProtoSerializers.serializeFeed(response, viewerDID: viewer, bookmarkedURIs: bookmarks)
        if let skeets = result["skeets"] as? [[String: Any]] {
            result["skeets"] = await attachReplyContexts(skeets, viewer: viewer)
        }
        return result
    }

    private func bookmarksMethod(_ params: [String: Any]) async throws -> [String: Any] {
        let count = ATProtoHelpers.clampCount(params["count"], default: 40)
        let cursor = ATProtoHelpers.requestCursor(params)
        let viewer = await viewerDID()
        var bookmarked = await bookmarkedURIs()
        var rawItems: [(Any, Any?)] = []
        var nextCursor: String? = nil

        do {
            let response = try await client.xrpcGet(
                nsid: "app.bsky.bookmark.getBookmarks",
                query: [("limit", String(count)), ("cursor", cursor)]
            )
            let list = ATProtoHelpers.array(response["bookmarks"])
            for raw in list {
                let item = ATProtoHelpers.dict(raw)
                if let view = item["item"] {
                    rawItems.append((view, nil))
                }
                let subject = ATProtoHelpers.dict(item["subject"])
                if let uri = ATProtoHelpers.nonEmptyStr(subject["uri"]) {
                    bookmarked.insert(uri)
                    if let cid = ATProtoHelpers.nonEmptyStr(subject["cid"]) {
                        bookmarked.insert(ATProtoHelpers.statusID(uri: uri, cid: cid))
                    }
                }
            }
            nextCursor = ATProtoHelpers.resultCursor(response)
        } catch let err as ATProtoError where err.isMethodNotFound {
            let uris = await LocalBookmarkStore.shared.uris()
            let fetched = await fetchSkeets(uris)
            rawItems = uris.compactMap { uri in fetched[uri].map { ($0, nil) } }
            nextCursor = nil
        }

        let skeets = rawItems.map { ATProtoSerializers.serializeSkeet($0.0, viewerDID: viewer, bookmarkedURIs: bookmarked, reason: $0.1) }
        return ["skeets": skeets, "next_cursor": nextCursor ?? NSNull()]
    }

    private func search(_ params: [String: Any]) async throws -> [String: Any] {
        let query = ATProtoHelpers.firstStr(params, ["query", "q"])
        guard !query.isEmpty else {
            return ["skeets": [] as [[String: Any]], "users": [] as [[String: Any]], "next_cursor": NSNull()]
        }
        let count = ATProtoHelpers.clampCount(params["count"], default: 40)
        let viewer = await viewerDID()
        let bookmarks = await bookmarkedURIs()
        let tab = ATProtoHelpers.str(params["tab"]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if tab == "people" {
            let q = query.hasPrefix("@") ? String(query.dropFirst()) : query
            let actors = try await client.xrpcGet(
                nsid: "app.bsky.actor.searchActors",
                query: [("q", q), ("limit", String(count)), ("cursor", ATProtoHelpers.requestCursor(params))]
            )
            let users = ATProtoHelpers.array(actors["actors"]).map { ATProtoSerializers.serializeUser($0, viewerDID: viewer) }
            return ["skeets": [] as [[String: Any]], "users": users, "next_cursor": ATProtoHelpers.resultCursor(actors) ?? NSNull()]
        }

        let response = try await client.xrpcGet(
            nsid: "app.bsky.feed.searchPosts",
            query: [
                ("q", query),
                ("limit", String(count)),
                ("cursor", ATProtoHelpers.requestCursor(params)),
                ("sort", tab == "top" ? "top" : "latest"),
            ]
        )
        var skeets = ATProtoHelpers.array(response["posts"]).map {
            ATProtoSerializers.serializeSkeet($0, viewerDID: viewer, bookmarkedURIs: bookmarks)
        }
        if tab == "media" {
            skeets = skeets.filter { ATProtoSerializers.skeetHasSearchMedia($0) }
        }

        var users: [[String: Any]] = []
        if !["top", "latest", "people", "media"].contains(tab) && (query.hasPrefix("@") || query.contains(".")) {
            let q = query.hasPrefix("@") ? String(query.dropFirst()) : query
            if let actors = try? await client.xrpcGet(nsid: "app.bsky.actor.searchActors", query: [("q", q), ("limit", "20")]) {
                users = ATProtoHelpers.array(actors["actors"]).map { ATProtoSerializers.serializeUser($0, viewerDID: viewer) }
            }
        }
        return ["skeets": skeets, "users": users, "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull()]
    }

    private func trends() async throws -> [String: Any] {
        let response = try await client.xrpcGet(nsid: "app.bsky.unspecced.getTrendingTopics")
        var trends: [[String: Any]] = []
        for raw in ATProtoHelpers.array(response["topics"]).prefix(20) {
            let data = ATProtoHelpers.dict(raw)
            let name = ATProtoHelpers.firstStr(data, ["displayName", "display_name", "topic"])
            guard !name.isEmpty else { continue }
            trends.append([
                "name": name,
                "topic": ATProtoHelpers.firstStr(data, ["topic"], default: name),
                "link": ATProtoHelpers.str(data["link"]),
                "description": ATProtoHelpers.str(data["description"]),
                "posts_count": 0,
            ])
        }
        return ["trends": trends]
    }

    // MARK: Lists

    private func lists() async throws -> [String: Any] {
        let did = try await myDID()
        var result: [[String: Any]] = []
        var seen: Set<String> = []

        if let owned = try? await client.xrpcGet(
            nsid: "app.bsky.graph.getLists",
            query: [("actor", did), ("limit", String(ATProtoConstants.maxPageSize))]
        ) {
            for raw in ATProtoHelpers.array(owned["lists"]) {
                var serialized = ATProtoSerializers.serializeList(raw)
                let id = ATProtoHelpers.str(serialized["id"])
                if !id.isEmpty && !seen.contains(id) {
                    serialized["is_owner"] = true
                    serialized["is_member"] = true
                    seen.insert(id)
                    result.append(serialized)
                }
            }
        }

        if let member = try? await client.xrpcGet(
            nsid: "app.bsky.graph.getListsWithMembership",
            query: [("actor", did), ("limit", String(ATProtoConstants.maxPageSize))]
        ) {
            for raw in ATProtoHelpers.array(member["listsWithMembership"]) {
                let wrapper = ATProtoHelpers.dict(raw)
                var serialized = ATProtoSerializers.serializeList(wrapper["list"])
                let id = ATProtoHelpers.str(serialized["id"])
                if !id.isEmpty && !seen.contains(id) {
                    serialized["is_owner"] = false
                    serialized["is_member"] = true
                    seen.insert(id)
                    result.append(serialized)
                }
            }
        }
        return ["lists": result]
    }

    private func listSkeets(_ params: [String: Any]) async throws -> [String: Any] {
        let listID = ATProtoHelpers.firstStr(params, ["list_id", "id"])
        guard !listID.isEmpty else {
            throw ATProtoError(message: "list_skeets requires a list_id.")
        }
        let viewer = await viewerDID()
        let bookmarks = await bookmarkedURIs()
        let response = try await client.xrpcGet(
            nsid: "app.bsky.feed.getListFeed",
            query: [
                ("list", listID),
                ("limit", String(ATProtoHelpers.clampCount(params["count"], default: 40))),
                ("cursor", ATProtoHelpers.requestCursor(params)),
            ]
        )
        var result = ATProtoSerializers.serializeFeed(response, viewerDID: viewer, bookmarkedURIs: bookmarks)
        if let skeets = result["skeets"] as? [[String: Any]] {
            result["skeets"] = await attachReplyContexts(skeets, viewer: viewer)
        }
        return result
    }

    private func userLists(_ params: [String: Any]) async throws -> [String: Any] {
        let actorInput = ATProtoHelpers.firstStr(params, ["did", "user_id", "handle", "actor"])
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .lowercased()
        let actor = try await resolveActor(actorInput)
        let viewer = await viewerDID()
        let isSelf = viewer != nil && viewer == actor
        var result: [[String: Any]] = []
        var seen: Set<String> = []
        let cursor = ATProtoHelpers.requestCursor(params)

        func appendList(_ item: Any?, isOwner: Bool) {
            var serialized = ATProtoSerializers.serializeList(item)
            let id = ATProtoHelpers.str(serialized["id"])
            guard !id.isEmpty, !seen.contains(id) else { return }
            serialized["is_owner"] = isOwner
            serialized["is_member"] = false
            seen.insert(id)
            result.append(serialized)
        }

        var ownedQuery: [(String, String?)] = [
            ("actor", actor),
            ("limit", String(ATProtoConstants.maxPageSize)),
            ("cursor", cursor),
        ]
        for p in ATProtoHelpers.queryPurposes() { ownedQuery.append(("purposes", p)) }
        if let owned = try? await client.xrpcGet(nsid: "app.bsky.graph.getLists", query: ownedQuery) {
            for raw in ATProtoHelpers.array(owned["lists"]) {
                appendList(raw, isOwner: isSelf)
            }
        }

        var nextCursor: String? = nil
        if let member = try? await client.xrpcGet(nsid: "app.bsky.graph.getListsWithMembership", query: ownedQuery) {
            for raw in ATProtoHelpers.array(member["listsWithMembership"]) {
                let wrapper = ATProtoHelpers.dict(raw)
                appendList(wrapper["list"], isOwner: false)
            }
            nextCursor = ATProtoHelpers.resultCursor(member)
        }

        return ["lists": result, "next_cursor": nextCursor ?? NSNull()]
    }

    private func listManagementLists(_ params: [String: Any]) async throws -> [String: Any] {
        let targetInput = ATProtoHelpers.firstStr(params, ["did", "user_id", "handle"])
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .lowercased()
        let targetDID = targetInput.isEmpty ? "" : try await resolveActor(targetInput)
        let repo = try await myDID()

        var memberByList: Set<String> = []
        var cursor: String? = nil
        while true {
            let page = try await client.xrpcGet(
                nsid: "com.atproto.repo.listRecords",
                query: [
                    ("repo", repo),
                    ("collection", "app.bsky.graph.listitem"),
                    ("limit", String(ATProtoConstants.maxPageSize)),
                    ("cursor", cursor),
                ]
            )
            for raw in ATProtoHelpers.array(page["records"]) {
                let rec = ATProtoHelpers.dict(raw)
                let val = ATProtoHelpers.dict(rec["value"])
                if !targetDID.isEmpty && ATProtoHelpers.str(val["subject"]) == targetDID {
                    let listURI = ATProtoHelpers.str(val["list"])
                    if !listURI.isEmpty { memberByList.insert(listURI) }
                }
            }
            cursor = ATProtoHelpers.resultCursor(page)
            if cursor == nil { break }
        }

        var result: [[String: Any]] = []
        cursor = ATProtoHelpers.requestCursor(params)
        while true {
            var query: [(String, String?)] = [
                ("actor", repo),
                ("limit", String(ATProtoConstants.maxPageSize)),
                ("cursor", cursor),
            ]
            for p in ATProtoHelpers.queryPurposes() { query.append(("purposes", p)) }
            let response = try await client.xrpcGet(nsid: "app.bsky.graph.getLists", query: query)
            for raw in ATProtoHelpers.array(response["lists"]) {
                var serialized = ATProtoSerializers.serializeList(raw)
                serialized["is_owner"] = true
                serialized["is_member"] = memberByList.contains(ATProtoHelpers.str(serialized["id"]))
                result.append(serialized)
            }
            cursor = ATProtoHelpers.resultCursor(response)
            if cursor == nil { break }
        }
        return ["lists": result]
    }

    private func listCreate(_ params: [String: Any]) async throws -> [String: Any] {
        let name = ATProtoHelpers.str(params["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw ATProtoError(message: "list_create requires a name.")
        }
        let description = ATProtoHelpers.str(params["description"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let purpose = try ATProtoHelpers.purposeForRecord(params["purpose"] ?? "curatelist")
        var record: [String: Any] = [
            "$type": "app.bsky.graph.list",
            "name": name,
            "purpose": purpose,
            "createdAt": ATProtoHelpers.utcNow(),
        ]
        if !description.isEmpty {
            record["description"] = description
        }
        let response = try await client.xrpcPost(
            nsid: "com.atproto.repo.createRecord",
            body: [
                "repo": try await myDID(),
                "collection": "app.bsky.graph.list",
                "record": record,
            ]
        )
        let uri = ATProtoHelpers.str(response["uri"])
        var serialized: [String: Any] = ["id": uri, "name": name, "description": description]
        if let detail = try? await client.xrpcGet(nsid: "app.bsky.graph.getList", query: [("list", uri)]),
           let list = detail["list"] {
            serialized = ATProtoSerializers.serializeList(list)
        }
        if ATProtoHelpers.str(serialized["id"]).isEmpty { serialized["id"] = uri }
        serialized["is_owner"] = true
        return ["list": serialized]
    }

    private func listDelete(_ params: [String: Any]) async throws -> [String: Any] {
        let listURI = ATProtoHelpers.firstStr(params, ["list_id", "id"])
        let (repo, rkey) = try ATProtoHelpers.listRepoRkey(listURI)
        _ = try await client.xrpcPost(
            nsid: "com.atproto.repo.deleteRecord",
            body: ["repo": repo, "collection": "app.bsky.graph.list", "rkey": rkey]
        )
        return ["ok": true]
    }

    private func findListItemURIs(repo: String, listURI: String, subjectDID: String) async throws -> [String] {
        var matches: [String] = []
        var cursor: String? = nil
        while true {
            let page = try await client.xrpcGet(
                nsid: "com.atproto.repo.listRecords",
                query: [
                    ("repo", repo),
                    ("collection", "app.bsky.graph.listitem"),
                    ("limit", String(ATProtoConstants.maxPageSize)),
                    ("cursor", cursor),
                ]
            )
            for raw in ATProtoHelpers.array(page["records"]) {
                let rec = ATProtoHelpers.dict(raw)
                let val = ATProtoHelpers.dict(rec["value"])
                if ATProtoHelpers.str(val["list"]) == listURI && ATProtoHelpers.str(val["subject"]) == subjectDID {
                    if let uri = ATProtoHelpers.nonEmptyStr(rec["uri"]) {
                        matches.append(uri)
                    }
                }
            }
            cursor = ATProtoHelpers.resultCursor(page)
            if cursor == nil { return matches }
        }
    }

    private func listAddMember(_ params: [String: Any]) async throws -> [String: Any] {
        let listURI = ATProtoHelpers.str(params["list_id"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !listURI.isEmpty else {
            throw ATProtoError(message: "list_add_member requires a list_id.")
        }
        let subject = try await resolveActor(params["did"] ?? params["user_id"] ?? params["handle"])
        let repo = try await myDID()
        let existing = try await findListItemURIs(repo: repo, listURI: listURI, subjectDID: subject)
        if !existing.isEmpty {
            return ["ok": true, "already_member": true]
        }
        let response = try await client.xrpcPost(
            nsid: "com.atproto.repo.createRecord",
            body: [
                "repo": repo,
                "collection": "app.bsky.graph.listitem",
                "record": [
                    "$type": "app.bsky.graph.listitem",
                    "list": listURI,
                    "subject": subject,
                    "createdAt": ATProtoHelpers.utcNow(),
                ],
            ]
        )
        return ["ok": true, "uri": ATProtoHelpers.str(response["uri"])]
    }

    private func listRemoveMember(_ params: [String: Any]) async throws -> [String: Any] {
        let listURI = ATProtoHelpers.str(params["list_id"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !listURI.isEmpty else {
            throw ATProtoError(message: "list_remove_member requires a list_id.")
        }
        let subject = try await resolveActor(params["did"] ?? params["user_id"] ?? params["handle"])
        let repo = try await myDID()
        var removed = 0
        for uri in try await findListItemURIs(repo: repo, listURI: listURI, subjectDID: subject) {
            if let rkey = ATProtoHelpers.parseURI(uri)["rkey"], !rkey.isEmpty {
                _ = try await client.xrpcPost(
                    nsid: "com.atproto.repo.deleteRecord",
                    body: ["repo": repo, "collection": "app.bsky.graph.listitem", "rkey": rkey]
                )
                removed += 1
            }
        }
        return ["ok": true, "removed": removed]
    }

    private func listMembers(_ params: [String: Any]) async throws -> [String: Any] {
        let listURI = ATProtoHelpers.str(params["list_id"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !listURI.isEmpty else {
            throw ATProtoError(message: "list_members requires a list_id.")
        }
        let viewer = await viewerDID()
        let response = try await client.xrpcGet(
            nsid: "app.bsky.graph.getList",
            query: [
                ("list", listURI),
                ("limit", String(ATProtoHelpers.clampCount(params["count"], default: 50))),
                ("cursor", ATProtoHelpers.requestCursor(params)),
            ]
        )
        let users = ATProtoHelpers.array(response["items"]).map {
            ATProtoSerializers.serializeUser(ATProtoHelpers.dict($0)["subject"], viewerDID: viewer)
        }
        return ["users": users, "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull()]
    }

    // MARK: Profiles, Connections, Account Details, Thread Detail

    private func profileUser(_ params: [String: Any]) async throws -> [String: Any] {
        var handle = ATProtoHelpers.firstStr(params, ["handle", "user_id", "actor"])
        if handle.isEmpty { handle = try await myDID() }
        let actor = try await resolveActor(handle)
        let account = try await client.xrpcGet(nsid: "app.bsky.actor.getProfile", query: [("actor", actor)])
        let viewer = await viewerDID()
        return ["user": ATProtoSerializers.serializeUser(account, viewerDID: viewer)]
    }

    private func profile(_ params: [String: Any]) async throws -> [String: Any] {
        var handle = ATProtoHelpers.firstStr(params, ["handle", "user_id", "actor"])
        if handle.isEmpty { handle = try await myDID() }
        let actor = try await resolveActor(handle)
        let account = try await client.xrpcGet(nsid: "app.bsky.actor.getProfile", query: [("actor", actor)])

        var website = ""
        if let record = try? await client.xrpcGet(
            nsid: "com.atproto.repo.getRecord",
            query: [("repo", actor), ("collection", "app.bsky.actor.profile"), ("rkey", "self")]
        ) {
            let value = ATProtoHelpers.dict(record["value"])
            let candidate = ATProtoHelpers.str(value["website"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.hasPrefix("http://") || candidate.hasPrefix("https://") {
                website = candidate
            }
        }

        let viewer = await viewerDID()
        var result: [String: Any] = [
            "user": ATProtoSerializers.serializeUser(account, viewerDID: viewer, website: website)
        ]

        if params["skeet_type"] != nil || params["count"] != nil {
            var feedParams = params
            feedParams["handle"] = handle.isEmpty ? actor : handle
            if let feed = try? await profileSkeets(feedParams) {
                for (k, v) in feed { result[k] = v }
            } else {
                result["skeets"] = [] as [[String: Any]]
                result["next_cursor"] = NSNull()
            }
        }
        return result
    }

    private func setPinnedPost(_ params: [String: Any]) async throws -> [String: Any] {
        let did = try await myDID()
        let uri = ATProtoHelpers.str(params["uri"]).trimmingCharacters(in: .whitespacesAndNewlines)
        var pinned: [String: Any]? = nil
        if !uri.isEmpty {
            guard let rkey = uri.split(separator: "/").last.map(String.init), !rkey.isEmpty else {
                throw ATProtoError(message: "Invalid Skeet link for pinning.")
            }
            let post = try await client.xrpcGet(
                nsid: "com.atproto.repo.getRecord",
                query: [("repo", did), ("collection", "app.bsky.feed.post"), ("rkey", rkey)]
            )
            guard let cid = ATProtoHelpers.nonEmptyStr(post["cid"]) else {
                throw ATProtoError(message: "Could not resolve that Skeet for pinning.")
            }
            pinned = ["uri": uri, "cid": cid]
        }

        let profileRec = try await client.xrpcGet(
            nsid: "com.atproto.repo.getRecord",
            query: [("repo", did), ("collection", "app.bsky.actor.profile"), ("rkey", "self")]
        )
        var updated = ATProtoHelpers.dict(profileRec["value"])
        if updated["$type"] == nil {
            updated["$type"] = "app.bsky.actor.profile"
        }
        if let pinned {
            updated["pinnedPost"] = pinned
        } else {
            updated.removeValue(forKey: "pinnedPost")
        }

        var body: [String: Any] = [
            "repo": did,
            "collection": "app.bsky.actor.profile",
            "rkey": "self",
            "record": updated,
        ]
        if let swap = ATProtoHelpers.nonEmptyStr(profileRec["cid"]) {
            body["swapRecord"] = swap
        }
        _ = try await client.xrpcPost(nsid: "com.atproto.repo.putRecord", body: body)
        return ["pinned": !uri.isEmpty, "uri": uri]
    }

    private func profileConnections(_ params: [String: Any]) async throws -> [String: Any] {
        var handle = ATProtoHelpers.firstStr(params, ["handle", "user_id", "actor"])
        if handle.isEmpty { handle = try await myDID() }
        let actor = try await resolveActor(handle)
        let tab = ATProtoHelpers.str(params["tab"], default: "followers").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let followingOnly = ATProtoHelpers.asBool(params["following_only"]) || tab == "followersyouknow"
        let viewer = await viewerDID()
        let count = ATProtoHelpers.clampCount(params["count"], default: 40)
        let cursor = ATProtoHelpers.requestCursor(params)
        let force = ATProtoHelpers.asBool(params["force"])

        if tab == "onlists" || tab == "blockedby" {
            return await publicConnections(actor: actor, viewer: viewer, tab: tab, count: count, cursor: cursor, force: force)
        }

        if tab == "following" {
            let response = try await client.xrpcGet(
                nsid: "app.bsky.graph.getFollows",
                query: [("actor", actor), ("limit", String(count)), ("cursor", cursor)]
            )
            let actors = ATProtoHelpers.array(response["follows"])
            let hydrated = await hydrateConnectionRelationships(viewer: viewer, profiles: actors)
            let users = hydrated.map { ATProtoSerializers.serializeUser($0, viewerDID: viewer) }
            return ["users": users, "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull()]
        }

        if !followingOnly {
            let response = try await client.xrpcGet(
                nsid: "app.bsky.graph.getFollowers",
                query: [("actor", actor), ("limit", String(count)), ("cursor", cursor)]
            )
            let actors = ATProtoHelpers.array(response["followers"])
            let hydrated = await hydrateConnectionRelationships(viewer: viewer, profiles: actors)
            let users = hydrated.map { ATProtoSerializers.serializeUser($0, viewerDID: viewer) }
            return ["users": users, "next_cursor": ATProtoHelpers.resultCursor(response) ?? NSNull()]
        }

        let followingDIDs = await viewerFollowingDIDs(viewer: viewer, maxPages: 30, limit: 100)
        guard !followingDIDs.isEmpty else {
            return ["users": [] as [[String: Any]], "next_cursor": NSNull()]
        }

        var users: [[String: Any]] = []
        var nextCursor = cursor
        var pages = 0
        while true {
            let response = try await client.xrpcGet(
                nsid: "app.bsky.graph.getFollowers",
                query: [("actor", actor), ("limit", String(count)), ("cursor", nextCursor)]
            )
            for raw in ATProtoHelpers.array(response["followers"]) {
                var item = ATProtoHelpers.dict(raw)
                let did = ATProtoHelpers.firstStr(item, ["did", "id"])
                guard followingDIDs.contains(did) else { continue }
                var viewerState = ATProtoHelpers.dict(item["viewer"])
                viewerState["following"] = true
                item["viewer"] = viewerState
                users.append(ATProtoSerializers.serializeUser(item, viewerDID: viewer))
            }
            nextCursor = ATProtoHelpers.resultCursor(response)
            pages += 1
            if users.count >= count || nextCursor == nil || pages >= 30 {
                break
            }
        }
        return ["users": Array(users.prefix(count)), "next_cursor": nextCursor ?? NSNull()]
    }

    private func followerIDs(_ params: [String: Any]) async throws -> [String: Any] {
        var actorInput = ATProtoHelpers.firstStr(params, ["actor", "did", "handle"])
        if actorInput.isEmpty { actorInput = try await myDID() }
        let actor = try await resolveActor(actorInput)
        guard actor.hasPrefix("did:") else {
            throw ATProtoError(message: "follower_ids requires a DID actor.")
        }

        let maxIDs = min(ATProtoConstants.followerSnapshotMaxIDs, max(1, ATProtoHelpers.asInt(params["max_ids"], default: ATProtoConstants.followerSnapshotMaxIDs)))
        let maxPages = min(ATProtoConstants.followerSnapshotMaxPages, max(1, ATProtoHelpers.asInt(params["max_pages"], default: ATProtoConstants.followerSnapshotMaxPages)))
        let deadlineMs = min(ATProtoConstants.followerSnapshotDeadlineMs, max(1_000, ATProtoHelpers.asInt(params["deadline_ms"], default: ATProtoConstants.followerSnapshotDeadlineMs)))

        let started = Date()
        var cursor = ATProtoHelpers.requestCursor(params)
        var ids: [String] = []
        var seen: Set<String> = []
        var pages = 0
        var complete = true

        while pages < maxPages {
            if Int(Date().timeIntervalSince(started) * 1000) >= deadlineMs {
                complete = false
                break
            }
            let response = try await client.xrpcGet(
                nsid: "app.bsky.graph.getFollowers",
                query: [("actor", actor), ("limit", String(ATProtoConstants.followerSnapshotPageSize)), ("cursor", cursor)]
            )
            let profiles = ATProtoHelpers.array(response["followers"])
            pages += 1
            for raw in profiles {
                let did = ATProtoHelpers.str(ATProtoHelpers.dict(raw)["did"])
                if did.hasPrefix("did:") && !seen.contains(did) {
                    seen.insert(did)
                    ids.append(did)
                }
            }
            cursor = ATProtoHelpers.resultCursor(response)
            if profiles.isEmpty || cursor == nil {
                complete = (cursor == nil)
                break
            }
            if ids.count >= maxIDs || pages >= maxPages {
                complete = false
                break
            }
        }

        let nextCursorValue: Any = (!complete && cursor != nil) ? cursor! : NSNull()
        return [
            "actor": actor,
            "ids": Array(ids.prefix(maxIDs)),
            "next_cursor": nextCursorValue,
            "complete": complete,
            "page_count": pages,
            "elapsed_ms": Int(Date().timeIntervalSince(started) * 1000),
        ]
    }

    private func publicConnections(
        actor: String,
        viewer: String?,
        tab: String,
        count: Int,
        cursor: String?,
        force: Bool
    ) async -> [String: Any] {
        let pageSize = max(1, min(50, count))
        let url = ATProtoSerializers.skylensListURL(kind: tab, subject: actor, cursor: cursor, limit: pageSize)
        let payload = await publicCache.fetch(
            urlString: url,
            cacheKey: "skylens:\(tab):\(actor):\(cursor ?? ""):\(pageSize)",
            service: "Skylens",
            force: force
        )
        var available = ATProtoHelpers.asBool(payload["available"])
        var errorMsg: Any = payload["error"] ?? NSNull()
        var partial = !available
        var total: Any = NSNull()
        var nextCursor: Any = NSNull()
        var entries: [[String: Any]] = []

        if available, let data = payload["data"] as? [String: Any] {
            let records = ATProtoHelpers.array(data["records"])
            entries = records.map { ATProtoSerializers.serializeSkylensRecord($0, tab: tab) }
            if let c = ATProtoHelpers.nonEmptyStr(data["cursor"]) { nextCursor = c }
            total = ATProtoHelpers.asInt(data["total"])
            let gone = ATProtoHelpers.asInt(data["gone"])
            partial = (gone > 0) || entries.contains { !ATProtoHelpers.str($0["status"]).isEmpty }
            if gone > 0 {
                errorMsg = "\(gone) record(s) belong to unavailable accounts."
            }
        } else if available {
            available = false
            partial = true
            errorMsg = "Skylens returned an unexpected response."
        }

        entries = Array(entries.prefix(pageSize))
        if !entries.isEmpty {
            entries = await hydratePublicEntries(entries, viewer: viewer)
        }

        return [
            "items": entries,
            "next_cursor": nextCursor,
            "total": total,
            "source": "Skylens",
            "available": available,
            "partial": partial,
            "error": errorMsg,
        ]
    }

    private func accountDetails(_ params: [String: Any]) async throws -> [String: Any] {
        var handle = ATProtoHelpers.firstStr(params, ["handle", "actor", "did"])
        if handle.isEmpty { handle = try await myDID() }
        let actor = try await resolveActor(handle)
        let viewer = await viewerDID()
        let force = ATProtoHelpers.asBool(params["force"])

        let profileDict = try await client.xrpcGet(nsid: "app.bsky.actor.getProfile", query: [("actor", actor)])
        let did = ATProtoHelpers.nonEmptyStr(profileDict["did"]) ?? actor
        let viewerState = ATProtoHelpers.dict(profileDict["viewer"])

        func summarizeBlockListURI(_ uri: Any?) async -> [String: Any] {
            let uriText = ATProtoHelpers.str(uri).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !uriText.isEmpty else { return [:] }
            var listItem: Any = uriText
            if let detail = try? await client.xrpcGet(nsid: "app.bsky.graph.getList", query: [("list", uriText)]),
               let l = detail["list"] {
                listItem = l
            }
            var summary = ATProtoSerializers.serializeListSummary(listItem, isMember: true)
            if ATProtoHelpers.str(summary["id"]).isEmpty { summary["id"] = uriText }
            if ATProtoHelpers.str(summary["name"]).isEmpty { summary["name"] = "Block list" }
            return summary
        }

        let viewerListBlock = viewerState["blockingByList"] ?? viewerState["blocking_by_list"]
        var initialViewerListBlocks: [[String: Any]] = []
        if let viewerListBlock, !(viewerListBlock is NSNull) {
            initialViewerListBlocks.append(ATProtoSerializers.serializeListSummary(viewerListBlock, isMember: true))
        }

        let createdAt = ATProtoHelpers.isoString(profileDict["createdAt"] ?? profileDict["created_at"])
        let cleanHandle = ATProtoHelpers.firstStr(profileDict, ["handle"], default: handle).trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        let isSelf = viewer != nil && did == viewer

        var userDict = ATProtoSerializers.serializeUser(profileDict, viewerDID: viewer)
        var labels: [[String: Any]] = []
        var seenLabels: Set<String> = []
        for raw in ATProtoHelpers.array(profileDict["labels"]) {
            let item = ATProtoSerializers.serializeLabel(raw)
            let key = "\(item["value"] ?? "")|\(item["source"] ?? "")|\(item["uri"] ?? "")"
            if !seenLabels.contains(key) {
                seenLabels.insert(key)
                labels.append(item)
            }
        }

        var blockedByViewer = ATProtoHelpers.nonEmptyStr(viewerState["blocking"]) != nil
        var viewerBlocksAccount = blockedByViewer || (viewerListBlock != nil && !(viewerListBlock is NSNull))
        var accountBlocksViewer = ATProtoHelpers.asBool(viewerState["blockedBy"] ?? viewerState["blocked_by"])
        var viewerBlocksViaList = initialViewerListBlocks
        var accountBlocksViaList: [[String: Any]] = []

        if let viewer, did != viewer {
            if let relResp = try? await client.xrpcGet(
                nsid: "app.bsky.graph.getRelationships",
                query: [("actor", did), ("others", viewer)]
            ), let first = ATProtoHelpers.array(relResp["relationships"]).first {
                let rel = ATProtoHelpers.dict(first)
                userDict["is_following"] = ATProtoHelpers.nonEmptyStr(rel["followedBy"] ?? rel["followed_by"]) != nil
                userDict["is_followed_by"] = ATProtoHelpers.nonEmptyStr(rel["following"]) != nil
                let blockingList = rel["blockingByList"] ?? rel["blocking_by_list"]
                let blockedByList = rel["blockedByList"] ?? rel["blocked_by_list"]
                accountBlocksViewer = (ATProtoHelpers.nonEmptyStr(rel["blocking"]) != nil) || (blockingList != nil && !(blockingList is NSNull))
                viewerBlocksAccount = (ATProtoHelpers.nonEmptyStr(rel["blockedBy"] ?? rel["blocked_by"]) != nil) || (blockedByList != nil && !(blockedByList is NSNull))
                blockedByViewer = viewerBlocksAccount
                accountBlocksViaList = []
                viewerBlocksViaList = []
                if let blockingList, !(blockingList is NSNull) {
                    accountBlocksViaList.append(await summarizeBlockListURI(blockingList))
                }
                if let blockedByList, !(blockedByList is NSNull) {
                    viewerBlocksViaList.append(await summarizeBlockListURI(blockedByList))
                }
            }
        }

        var listsWithMembership: [[String: Any]] = []
        if let listsResp = try? await client.xrpcGet(
            nsid: "app.bsky.graph.getListsWithMembership",
            query: [("actor", did), ("limit", String(ATProtoConstants.maxPageSize)), ("purposes", "modlist"), ("purposes", "curatelist")]
        ) {
            for raw in ATProtoHelpers.array(listsResp["listsWithMembership"]) {
                let item = ATProtoHelpers.dict(raw)
                let listItem = ATProtoHelpers.dict(item["listItem"] ?? item["list_item"])
                listsWithMembership.append(ATProtoSerializers.serializeListSummary(item["list"], isMember: !listItem.isEmpty))
            }
        }

        var ownedLists: [[String: Any]] = []
        if let ownedResp = try? await client.xrpcGet(
            nsid: "app.bsky.graph.getLists",
            query: [("actor", did), ("limit", String(ATProtoConstants.maxPageSize)), ("purposes", "modlist"), ("purposes", "curatelist")]
        ) {
            for raw in ATProtoHelpers.array(ownedResp["lists"]) {
                ownedLists.append(ATProtoSerializers.serializeListSummary(raw, isMember: false))
            }
        }

        if let labelResp = try? await client.xrpcGet(
            nsid: "com.atproto.label.queryLabels",
            query: [("uriPatterns", "at://\(did)/*"), ("limit", String(ATProtoConstants.maxPageSize))]
        ) {
            for raw in ATProtoHelpers.array(labelResp["labels"]) {
                let item = ATProtoSerializers.serializeLabel(raw)
                let key = "\(item["value"] ?? "")|\(item["source"] ?? "")|\(item["uri"] ?? "")"
                if !seenLabels.contains(key) {
                    seenLabels.insert(key)
                    labels.append(item)
                }
            }
        }

        var joinedAt = createdAt
        var handleHistory: [[String: String]] = []
        var pdsHistory: [[String: String]] = []
        var currentPDS = ""
        var historyAvailable = false
        var historySource = ""
        var historyError = ""

        if did.hasPrefix("did:plc:") {
            let audit = await publicCache.fetch(
                urlString: "\(ATProtoConstants.plcBase)/\(did)/log/audit",
                cacheKey: "plc-audit:\(did)",
                service: "PLC directory",
                force: force
            )
            if ATProtoHelpers.asBool(audit["available"]), let data = audit["data"] as? [Any] {
                let history = ATProtoSerializers.parsePLCAudit(data)
                handleHistory = history.handles
                pdsHistory = history.pdses
                if !history.joinedAt.isEmpty { joinedAt = history.joinedAt }
                historyAvailable = true
                historySource = "PLC directory"
            } else {
                historyError = ATProtoHelpers.nonEmptyStr(audit["error"]) ?? "PLC history is unavailable."
            }

            let doc = await publicCache.fetch(
                urlString: "\(ATProtoConstants.plcBase)/\(did)",
                cacheKey: "plc-doc:\(did)",
                service: "PLC directory",
                force: force
            )
            if ATProtoHelpers.asBool(doc["available"]), let data = doc["data"] as? [String: Any] {
                currentPDS = ATProtoSerializers.currentPDSFromDoc(data)
            } else if historyError.isEmpty {
                historyError = ATProtoHelpers.nonEmptyStr(doc["error"]) ?? "Current PDS is unavailable."
            }
        } else {
            historyError = "Identity history is only published for did:plc accounts."
        }

        var lastActiveAt = ""
        if let recent = try? await client.xrpcGet(
            nsid: "app.bsky.feed.getAuthorFeed",
            query: [("actor", did), ("filter", "posts_with_replies"), ("limit", "1")]
        ), let first = ATProtoHelpers.array(recent["feed"]).first {
            let wrapper = ATProtoHelpers.dict(first)
            let post = ATProtoHelpers.dict(wrapper["post"] ?? wrapper)
            let record = ATProtoHelpers.dict(post["record"])
            lastActiveAt = ATProtoHelpers.isoString(record["createdAt"] ?? post["indexedAt"])
        }

        var result: [String: Any] = [
            "user": userDict,
            "did": did,
            "handle": cleanHandle,
            "created_at": createdAt,
            "is_self": isSelf,
            "labels": labels,
            "lists_with_membership": listsWithMembership,
            "owned_lists": ownedLists,
            "blocked_by_viewer": blockedByViewer,
            "viewer_blocks_account": viewerBlocksAccount,
            "account_blocks_viewer": accountBlocksViewer,
            "viewer_blocks_account_via_list": viewerBlocksViaList,
            "account_blocks_viewer_via_list": accountBlocksViaList,
            "joined_at": joinedAt,
            "last_active_at": lastActiveAt,
            "handle_history": handleHistory,
            "pds_history": pdsHistory,
            "current_pds": currentPDS,
            "history_available": historyAvailable,
            "history_source": historySource,
            "history_error": historyError,
        ]

        if isSelf, let blocksResp = try? await client.xrpcGet(
            nsid: "app.bsky.graph.getBlocks",
            query: [("limit", String(ATProtoConstants.maxPageSize))]
        ) {
            result["blocked_accounts"] = ATProtoHelpers.array(blocksResp["blocks"]).map {
                ATProtoSerializers.serializeUser($0, viewerDID: viewer)
            }
        }

        return result
    }

    private func profileSkeets(_ params: [String: Any]) async throws -> [String: Any] {
        var handle = ATProtoHelpers.firstStr(params, ["handle", "user_id", "actor"])
        if handle.isEmpty { handle = try await myDID() }
        let actor = try await resolveActor(handle)
        let tab = ATProtoHelpers.firstStr(params, ["skeet_type", "filter"], default: "skeets").lowercased()
        let viewer = await viewerDID()
        let bookmarks = await bookmarkedURIs()
        let count = ATProtoHelpers.clampCount(params["count"], default: 40)
        let cursor = ATProtoHelpers.requestCursor(params)

        if tab == "likes" || tab == "liked" {
            let mine = try await myDID()
            guard actor == mine else {
                throw ATProtoError(message: ATProtoConstants.unsupportedLikesTab)
            }
            let response = try await client.xrpcGet(
                nsid: "app.bsky.feed.getActorLikes",
                query: [("actor", actor), ("limit", String(count)), ("cursor", cursor)]
            )
            return ATProtoSerializers.serializeFeed(response, viewerDID: viewer, bookmarkedURIs: bookmarks)
        }

        var filterName = "posts_no_replies"
        var skeetFilter: (([String: Any]) -> Bool)? = nil
        var limit = count

        if ["reskeets", "reskeet", "reposts"].contains(tab) {
            skeetFilter = { ATProtoHelpers.asBool($0["is_reskeet"]) }
            limit = min(ATProtoConstants.maxPageSize, count * 3)
        } else if ["replies", "reply", "thread"].contains(tab) {
            filterName = "posts_with_replies"
        } else if ["media", "photos", "videos"].contains(tab) {
            filterName = "posts_with_media"
        }

        let response = try await client.xrpcGet(
            nsid: "app.bsky.feed.getAuthorFeed",
            query: [("actor", actor), ("filter", filterName), ("limit", String(limit)), ("cursor", cursor)]
        )
        var result = ATProtoSerializers.serializeFeed(response, viewerDID: viewer, bookmarkedURIs: bookmarks, filter: skeetFilter)
        if ["replies", "reply", "thread"].contains(tab), let skeets = result["skeets"] as? [[String: Any]] {
            let withCtx = await attachReplyContexts(skeets, viewer: viewer)
            result["skeets"] = withCtx.filter { ATProtoHelpers.nonEmptyStr($0["reply_to_id"]) != nil }
        }
        return result
    }

    private func skeetDetail(_ params: [String: Any]) async throws -> [String: Any] {
        let skeetID = ATProtoHelpers.firstStr(params, ["skeet_id", "id"])
        guard !skeetID.isEmpty else {
            throw ATProtoError(message: "skeet_detail requires a skeet_id.")
        }
        let viewer = await viewerDID()
        let bookmarks = await bookmarkedURIs()
        let (uri, _, _) = try await resolveSkeet(skeetID, fallbackDID: viewer)
        let response = try await client.xrpcGet(
            nsid: "app.bsky.feed.getPostThread",
            query: [
                ("uri", uri),
                ("depth", "6"),
                ("parentHeight", String(ATProtoConstants.detailAncestorLimit)),
            ]
        )
        let thread = response["thread"]
        var mainSerialized: [String: Any]
        if let mainPost = ATProtoSerializers.threadViewPost(thread) {
            mainSerialized = ATProtoSerializers.serializeSkeet(mainPost, viewerDID: viewer, bookmarkedURIs: bookmarks)
        } else if let blocked = ATProtoSerializers.blockedThreadSkeet(thread) {
            mainSerialized = blocked
        } else {
            throw ATProtoError(message: "That Bluesky skeet is no longer available.")
        }

        var ancestors: [[String: Any]] = []
        var ancestorNode = ATProtoHelpers.dict(thread)
        while ancestors.count < ATProtoConstants.detailAncestorLimit {
            guard let parentNode = ancestorNode["parent"], !(parentNode is NSNull) else { break }
            if let parentPost = ATProtoSerializers.threadViewPost(parentNode) {
                ancestors.append(ATProtoSerializers.serializeSkeet(parentPost, viewerDID: viewer, bookmarkedURIs: bookmarks))
            } else if let blocked = ATProtoSerializers.blockedThreadSkeet(parentNode) {
                ancestors.append(blocked)
            } else {
                break
            }
            ancestorNode = ATProtoHelpers.dict(parentNode)
        }
        ancestors.reverse()

        var replies: [[String: Any]] = []
        func collectReplies(_ value: Any?, depth: Int = 0) {
            guard depth <= 4, replies.count < 200 else { return }
            let node = ATProtoHelpers.dict(value)
            for replyNode in ATProtoHelpers.array(node["replies"]) {
                if let replyPost = ATProtoSerializers.threadViewPost(replyNode) {
                    replies.append(ATProtoSerializers.serializeSkeet(replyPost, viewerDID: viewer, bookmarkedURIs: bookmarks))
                }
                collectReplies(replyNode, depth: depth + 1)
            }
        }
        collectReplies(thread)

        let offset = max(0, ATProtoHelpers.asInt(params["cursor"], default: 0))
        let endIdx = min(offset + ATProtoConstants.replyPageSize, replies.count)
        let slice = offset < replies.count ? Array(replies[offset..<endIdx]) : []
        let page = await attachReplyContexts(slice, viewer: viewer)
        let nextOffset = offset + ATProtoConstants.replyPageSize

        if ancestors.isEmpty, let parentURI = ATProtoHelpers.nonEmptyStr(mainSerialized["reply_to_id"]) {
            let parents = await fetchSkeets([parentURI])
            if let parent = parents[parentURI] {
                ancestors = [ATProtoSerializers.serializeSkeet(parent, viewerDID: viewer, bookmarkedURIs: bookmarks)]
                mainSerialized["reply_context"] = ATProtoSerializers.embeddedSkeet(parent, viewerDID: viewer) ?? NSNull()
            }
        }

        return [
            "skeet": mainSerialized,
            "ancestors": ancestors,
            "replies": page,
            "next_cursor": nextOffset < replies.count ? String(nextOffset) : NSNull(),
        ]
    }
}
