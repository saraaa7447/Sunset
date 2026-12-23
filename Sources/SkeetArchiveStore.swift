import Foundation
import SQLite3

/// SQLite archive of local skeet, account, and relationship history. All
/// database work runs on one serial queue.
@MainActor
final class SkeetArchiveStore {
    static let shared = SkeetArchiveStore()

    struct ArchivedSkeet: Sendable {
        let skeet: Skeet
        let deletedAt: Date?
        let deletedReason: String?
        let lastSeenAt: Date
    }

    /// A locally observed relationship between two accounts, like "blocked_by".
    /// Archive history only, never an authorization signal.
    struct ArchivedRelationship: Sendable {
        let ownerID: String
        let targetID: String
        let type: String
        let source: String
        let observedAt: Date
        let removedAt: Date?
        let hasUnfollowed: Bool
        let target: Account?
    }

    /// Metadata for the last bounded follower snapshot. A partial snapshot is
    /// still useful as a baseline but never drives unfollower diffs.
    struct FollowerSnapshotInfo: Sendable {
        let hasBaseline: Bool
        let lastUpdatedAt: Date?
        let isComplete: Bool
        let entryCount: Int
        let pageCount: Int

        static let empty = FollowerSnapshotInfo(
            hasBaseline: false,
            lastUpdatedAt: nil,
            isComplete: false,
            entryCount: 0,
            pageCount: 0
        )
    }

    private nonisolated(unsafe) var db: OpaquePointer?
    private let queue = DispatchQueue(label: "Sunset.skeet-archive", qos: .utility)

    private nonisolated(unsafe) let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private nonisolated(unsafe) let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    private nonisolated(unsafe) static let schemaVersion = 3
    private nonisolated(unsafe) static let directoryName = "Sunset"
    private nonisolated(unsafe) static let fileName = "archive.sqlite"
    private nonisolated(unsafe) static let sideFileNames = ["archive.sqlite-wal", "archive.sqlite-shm"]

    private init() {
        openArchive()
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    func upsert(account: Account, seenAt: Date = Date()) {
        upsert(accounts: [account], seenAt: seenAt)
    }

    func upsert(skeet: Skeet, viewerID: String? = nil, seenAt: Date = Date()) {
        upsert(skeets: [skeet], viewerID: viewerID, seenAt: seenAt)
    }

    /// Writes every author and skeet in one queue task and transaction. Only
    /// `skeet.author` has a DID, quoted and reply authors stay in the skeet JSON.
    ///
    /// `viewerID` is the account the skeets were loaded as. Their liked,
    /// reskeeted and bookmarked state is recorded for that account; without it
    /// no viewer state is written.
    func upsert(skeets: [Skeet], viewerID: String? = nil, seenAt: Date = Date()) {
        guard !skeets.isEmpty else { return }
        let authors = uniqueAuthors(in: skeets)
        let now = Self.isoString(from: seenAt)
        let viewer = Self.validViewerID(viewerID)
        queue.async { [weak self] in
            self?.performUpsert(accounts: authors, skeets: skeets, viewerID: viewer, now: now)
        }
    }

    /// Records one account's own action state on a skeet, e.g. after a like,
    /// reskeet or bookmark from this app.
    func recordViewerState(
        viewerID: String,
        skeetID: String,
        isLiked: Bool,
        isReskeeted: Bool,
        isBookmarked: Bool,
        at date: Date = Date()
    ) {
        guard let viewer = Self.validViewerID(viewerID) else { return }
        let id = SkeetID.uri(skeetID.trimmingCharacters(in: .whitespacesAndNewlines))
        guard id.hasPrefix("at://") else { return }
        let now = Self.isoString(from: date)
        let state = ViewerState(isLiked: isLiked, isReskeeted: isReskeeted, isBookmarked: isBookmarked)
        queue.async { [weak self] in
            guard let self, self.db != nil else { return }
            _ = self.writeViewerState(state, viewerID: viewer, skeetID: id, now: now)
        }
    }

    func upsert(accounts: [Account], seenAt: Date = Date()) {
        guard !accounts.isEmpty else { return }
        let now = Self.isoString(from: seenAt)
        queue.async { [weak self] in
            self?.performUpsert(accounts: accounts, skeets: [], viewerID: nil, now: now)
        }
    }

    /// Records a local relationship observation, like "blocked_by" from account
    /// details. First observation wins and this is never an authorization signal.
    func recordRelationship(
        ownerID: String,
        targetID: String,
        type: String,
        source: String = "api",
        target: Account? = nil,
        observedAt: Date = Date()
    ) {
        let owner = ownerID.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetKey = targetID.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = type.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty, !targetKey.isEmpty, !kind.isEmpty, owner != targetKey else { return }
        let now = Self.isoString(from: observedAt)
        queue.async { [weak self] in
            self?.performRecordRelationship(
                ownerID: owner,
                targetID: targetKey,
                type: kind,
                source: source,
                target: target,
                now: now
            )
        }
    }

    /// Local-only cleanup, this does not change anything on Bluesky.
    func removeRelationship(ownerID: String, targetID: String, type: String) {
        let owner = ownerID.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetKey = targetID.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = type.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty, !targetKey.isEmpty, !kind.isEmpty else { return }
        queue.async { [weak self] in
            self?.performRemoveRelationship(ownerID: owner, targetID: targetKey, type: kind)
        }
    }

    /// Accepts a canonical AT URI or the `uri|cid` status alias. With a
    /// `viewerID`, the copy carries that account's recorded action state.
    func archivedSkeet(id: String, viewerID: String? = nil) async -> ArchivedSkeet? {
        let requested = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requested.isEmpty else { return nil }
        let viewer = Self.validViewerID(viewerID)
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.performFetch(id: requested, viewerID: viewer))
            }
        }
    }

    /// Reads archived skeets for one author handle, newest first, with the
    /// same deletion metadata as a single fetch.
    func archivedSkeets(authorHandle: String, limit: Int = 500, offset: Int = 0) async -> [Skeet] {
        let handle = authorHandle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !handle.isEmpty else { return [] }
        let capped = min(max(limit, 1), 1000)
        let skipped = min(max(offset, 0), Int(Int32.max))
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(
                    returning: self?.performFetchSkeets(authorHandle: handle, limit: capped, offset: skipped) ?? []
                )
            }
        }
    }

    func markDeleted(skeetID: String, reason: String = "Deleted from Bluesky", at: Date = Date()) {
        let id = skeetID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        let now = Self.isoString(from: at)
        queue.async { [weak self] in
            self?.performMarkDeleted(id: id, reason: reason, now: now)
        }
    }

    func clearDeleted(skeetID: String) {
        let id = skeetID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        queue.async { [weak self] in
            self?.performClearDeleted(id: id)
        }
    }

    func skeetCount() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(
                    returning: self?.performCount("SELECT COUNT(*) FROM skeets;") ?? 0
                )
            }
        }
    }

    func accountCount() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(
                    returning: self?.performCount("SELECT COUNT(*) FROM accounts;") ?? 0
                )
            }
        }
    }

    /// Reads the most recent archived profile for each handle. Local-only.
    func accounts(handles: [String]) async -> [String: Account] {
        let keys = Array(Set(handles.map { $0.normalizedBlueskyHandle }.filter { !$0.isEmpty }))
        guard !keys.isEmpty else { return [:] }
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.performAccounts(handles: keys) ?? [:])
            }
        }
    }

    /// Reads a cached profile header snapshot. Nil means there is nothing to
    /// paint yet while callers refresh in the background.
    func profileHeaderExtras(
        viewerID: String,
        accountID: String,
        handle: String
    ) async -> ProfileHeaderExtras? {
        let viewer = viewerID.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        let handleKey = handle
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !viewer.isEmpty, !account.isEmpty || !handleKey.isEmpty else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(
                    returning: self?.performFetchProfileHeaderExtras(
                        viewerID: viewer,
                        accountID: account,
                        handle: handleKey
                    )
                )
            }
        }
    }

    /// Fire-and-forget cache write. Pass nil for a field to keep the stored
    /// value, or an empty array to cache a real empty.
    func saveProfileHeaderExtras(
        viewerID: String,
        accountID: String,
        handle: String,
        details: AccountDetails? = nil,
        followersYouKnow: [Account]? = nil,
        seenAt: Date = Date()
    ) {
        let viewer = viewerID.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        let handleKey = handle
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !viewer.isEmpty, !account.isEmpty || !handleKey.isEmpty else { return }

        let detailsJSON = details.flatMap { encodeValue($0, context: "account details") } ?? ""
        let followersJSON = followersYouKnow.flatMap {
            encodeValue($0, context: "followers you know")
        } ?? ""
        let now = Self.isoString(from: seenAt)
        queue.async { [weak self] in
            self?.performSaveProfileHeaderExtras(
                viewerID: viewer,
                accountID: account,
                handle: handleKey,
                detailsJSON: detailsJSON,
                followersJSON: followersJSON,
                now: now
            )
        }
    }

    /// Reads local relationship observations for one owner and type, newest
    /// first. Archive history only, never an authorization signal.
    func relationships(
        ownerID: String,
        type: String,
        limit: Int = 500,
        unfollowedOnly: Bool = false
    ) async -> [ArchivedRelationship] {
        let owner = ownerID.trimmingCharacters(in: .whitespacesAndNewlines)
        let kind = type.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty, !kind.isEmpty else { return [] }
        let capped = min(max(limit, 1), 1000)
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(
                    returning: self?.performFetchRelationships(
                        ownerID: owner,
                        type: kind,
                        limit: capped,
                        unfollowedOnly: unfollowedOnly
                    ) ?? []
                )
            }
        }
    }

    func unfollowerRelationships(ownerID: String, limit: Int = 500) async -> [ArchivedRelationship] {
        await relationships(
            ownerID: ownerID,
            type: "follower",
            limit: limit,
            unfollowedOnly: true
        )
    }

    func followerSnapshotInfo(ownerID: String) async -> FollowerSnapshotInfo {
        let owner = ownerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !owner.isEmpty else { return .empty }
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.performFollowerSnapshotInfo(ownerID: owner) ?? .empty)
            }
        }
    }

    /// Applies one bounded follower snapshot. Partial snapshots update the local
    /// record but never produce unfollower diffs, and never affect authorization.
    func applyFollowerSnapshot(
        ownerID: String,
        handle: String = "",
        followerDIDs: [String],
        knownAccounts: [Account] = [],
        pageCount: Int,
        complete: Bool,
        seenAt: Date = Date()
    ) async -> [String] {
        let owner = ownerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard owner.hasPrefix("did:") else { return [] }
        var seen: Set<String> = []
        let dids = followerDIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("did:") && seen.insert($0).inserted }
            .sorted()
        var accountsByDID: [String: Account] = [:]
        for account in knownAccounts where account.id.hasPrefix("did:") {
            accountsByDID[account.id] = account
        }
        let now = Self.isoString(from: seenAt)
        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(returning: self?.performApplyFollowerSnapshot(
                    ownerID: owner,
                    handle: handle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                    dids: dids,
                    accountsByDID: accountsByDID,
                    pageCount: pageCount,
                    complete: complete,
                    now: now
                ) ?? [])
            }
        }
    }

    /// Clears local snapshot metadata and unfollower observations for every
    /// account. Follower and following records stay as relationship history.
    func clearFollowerSnapshots() async {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                _ = self.exec("DELETE FROM follower_snapshots;")
                _ = self.exec(
                    "UPDATE relationships SET has_unfollowed = 0, removed_at = NULL WHERE type = 'follower';"
                )
                self.protectArchiveFiles()
                continuation.resume()
            }
        }
    }

    /// Dismisses one local unfollower observation. Does not follow anyone.
    func clearUnfollower(ownerID: String, targetID: String) {
        let owner = ownerID.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = targetID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard owner.hasPrefix("did:"), !target.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, let stmt = self.prepare("""
                UPDATE relationships
                SET has_unfollowed = 0, removed_at = NULL
                WHERE owner_account_id = ? AND target_account_id = ? AND type = 'follower';
                """) else { return }
            defer { sqlite3_finalize(stmt) }
            guard self.bind(stmt, 1, owner), self.bind(stmt, 2, target),
                  self.stepWrite(stmt, operation: "clear unfollower") else { return }
            self.protectArchiveFiles()
        }
    }

    func relationshipCount() async -> Int {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                continuation.resume(
                    returning: self?.performCount("SELECT COUNT(*) FROM relationships;") ?? 0
                )
            }
        }
    }

    /// Pure file-size check: no database access and no queue hop.
    func databaseSizeBytes() -> Int64 {
        let fileManager = FileManager.default
        let directory = Self.archiveDirectoryURL()
        let names = [Self.fileName] + Self.sideFileNames
        return names.reduce(Int64(0)) { total, name in
            let url = directory.appendingPathComponent(name)
            guard let size = try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber else {
                return total
            }
            return total + size.int64Value
        }
    }

    func clearAllSkeets() async {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                self?.performClear(includeAccounts: false, authorHandle: nil)
                continuation.resume()
            }
        }
    }

    func clearSkeets(authorHandle: String) async {
        let handle = authorHandle.lowercased()
        guard !handle.isEmpty else { return }
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                self?.performClear(includeAccounts: false, authorHandle: handle)
                continuation.resume()
            }
        }
    }

    func clearAllArchive() async {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                self?.performClear(includeAccounts: true, authorHandle: nil)
                continuation.resume()
            }
        }
    }

    /// Waits until every queued archive task has finished.
    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async(flags: .barrier) { [weak self] in
                self?.protectArchiveFiles()
                continuation.resume()
            }
        }
    }

    /// Termination-only. A short bound stops a hung disk from blocking exit forever.
    func flushSync() {
        let semaphore = DispatchSemaphore(value: 0)
        queue.async(flags: .barrier) { [weak self] in
            self?.protectArchiveFiles()
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + 2.0) == .timedOut {
            NSLog("Sunset skeet archive: timed out draining archive writes at termination")
        }
    }

    private nonisolated func openArchive() {
        let fileManager = FileManager.default
        let directory = Self.archiveDirectoryURL()
        do {
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fileManager.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory.path
            )
        } catch {
            NSLog("Sunset skeet archive: could not prepare archive directory: \(error.localizedDescription)")
        }

        let url = directory.appendingPathComponent(Self.fileName)
        var opened: OpaquePointer?
        let status = sqlite3_open(url.path, &opened)
        guard status == SQLITE_OK, let opened else {
            if let opened { sqlite3_close(opened) }
            NSLog("Sunset skeet archive: could not open archive database (code \(status))")
            return
        }
        db = opened
        sqlite3_busy_timeout(opened, 5_000)
        _ = exec("PRAGMA journal_mode=WAL;")
        _ = exec("PRAGMA synchronous=NORMAL;")
        let journalMode = scalarString("PRAGMA journal_mode;")
        if journalMode.lowercased() != "wal" {
            NSLog("Sunset skeet archive: WAL was not enabled (mode: \(journalMode))")
        }
        createSchema()
        protectArchiveFiles()
    }

    private nonisolated func createSchema() {
        _ = exec("""
        CREATE TABLE IF NOT EXISTS schema_info (
            key TEXT PRIMARY KEY,
            value INTEGER NOT NULL
        );
        """)
        _ = exec("INSERT OR REPLACE INTO schema_info(key, value) VALUES ('version', \(Self.schemaVersion));")

        _ = exec("""
        CREATE TABLE IF NOT EXISTS accounts (
            id TEXT PRIMARY KEY,
            handle TEXT NOT NULL DEFAULT '',
            name TEXT NOT NULL DEFAULT '',
            json TEXT NOT NULL DEFAULT '',
            first_seen_at TEXT NOT NULL,
            last_seen_at TEXT NOT NULL,
            last_refreshed_at TEXT NOT NULL
        );
        """)
        _ = exec("CREATE INDEX IF NOT EXISTS idx_accounts_handle ON accounts(handle);")

        // Display cache for slow profile header extras, keyed by signed-in viewer
        // so one account's social graph never leaks into another's. Local-only.
        _ = exec("""
        CREATE TABLE IF NOT EXISTS profile_header_extras (
            viewer_account_id TEXT NOT NULL,
            account_id TEXT NOT NULL,
            handle TEXT NOT NULL DEFAULT '',
            account_details_json TEXT NOT NULL DEFAULT '',
            account_details_refreshed_at TEXT,
            followers_you_know_json TEXT NOT NULL DEFAULT '',
            followers_you_know_refreshed_at TEXT,
            PRIMARY KEY (viewer_account_id, account_id)
        );
        """)
        _ = exec("""
        CREATE INDEX IF NOT EXISTS idx_profile_header_extras_account
        ON profile_header_extras(account_id, handle);
        """)

        _ = exec("""
        CREATE TABLE IF NOT EXISTS skeets (
            id TEXT PRIMARY KEY,
            cid TEXT NOT NULL DEFAULT '',
            status_id TEXT NOT NULL DEFAULT '',
            author_id TEXT NOT NULL DEFAULT '',
            author_handle TEXT NOT NULL DEFAULT '',
            created_at TEXT NOT NULL DEFAULT '',
            text TEXT NOT NULL DEFAULT '',
            json TEXT NOT NULL DEFAULT '',
            schema_version INTEGER NOT NULL DEFAULT \(Self.schemaVersion),
            first_seen_at TEXT NOT NULL,
            last_seen_at TEXT NOT NULL,
            last_refreshed_at TEXT NOT NULL,
            deleted_at TEXT,
            deleted_reason TEXT
        );
        """)
        _ = exec("CREATE INDEX IF NOT EXISTS idx_skeets_author_handle ON skeets(author_handle);")
        _ = exec("CREATE INDEX IF NOT EXISTS idx_skeets_created_at ON skeets(created_at);")
        _ = exec("CREATE INDEX IF NOT EXISTS idx_skeets_status_id ON skeets(status_id);")

        // Local relationship observations. The table is created if missing, so
        // existing data stays.
        _ = exec("""
        CREATE TABLE IF NOT EXISTS relationships (
            owner_account_id TEXT NOT NULL,
            target_account_id TEXT NOT NULL,
            type TEXT NOT NULL,
            source TEXT NOT NULL DEFAULT '',
            observed_at TEXT NOT NULL,
            target_json TEXT,
            PRIMARY KEY (owner_account_id, target_account_id, type)
        );
        """)
        _ = exec("CREATE INDEX IF NOT EXISTS idx_relationships_owner_type ON relationships(owner_account_id, type);")

        // Each account's own actions on a skeet. The skeets table keeps content
        // shared by every account, so liked, reskeeted and bookmarked live here,
        // one row per account and skeet. A row with nothing set is deleted.
        _ = exec("""
        CREATE TABLE IF NOT EXISTS viewer_states (
            account_id TEXT NOT NULL,
            skeet_id TEXT NOT NULL,
            is_liked INTEGER NOT NULL DEFAULT 0,
            is_reskeeted INTEGER NOT NULL DEFAULT 0,
            is_bookmarked INTEGER NOT NULL DEFAULT 0,
            updated_at TEXT NOT NULL,
            PRIMARY KEY (account_id, skeet_id)
        );
        """)
        _ = exec("CREATE INDEX IF NOT EXISTS idx_viewer_states_skeet ON viewer_states(skeet_id);")

        // Follower-snapshot bookkeeping. The columns and table are created if
        // missing, so relationship rows stay as they are.
        for statement in [
            "ALTER TABLE relationships ADD COLUMN has_unfollowed INTEGER NOT NULL DEFAULT 0;",
            "ALTER TABLE relationships ADD COLUMN removed_at TEXT;",
            """
            CREATE TABLE IF NOT EXISTS follower_snapshots (
                owner_account_id TEXT PRIMARY KEY,
                handle TEXT NOT NULL DEFAULT '',
                last_snapshot_at TEXT NOT NULL,
                page_count INTEGER NOT NULL DEFAULT 0,
                entry_count INTEGER NOT NULL DEFAULT 0,
                complete INTEGER NOT NULL DEFAULT 0
            );
            """,
            """
            CREATE INDEX IF NOT EXISTS idx_relationships_owner_type_state
            ON relationships(owner_account_id, type, has_unfollowed);
            """,
        ] {
            _ = exec(statement)
        }
    }

    private nonisolated func protectArchiveFiles() {
        let fileManager = FileManager.default
        let directory = Self.archiveDirectoryURL()
        let names = [Self.fileName] + Self.sideFileNames
        for name in names {
            let url = directory.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: url.path) else { continue }
            do {
                try fileManager.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: url.path
                )
            } catch {
                NSLog("Sunset skeet archive: could not protect \(name): \(error.localizedDescription)")
            }
        }
    }

    private nonisolated func performUpsert(
        accounts: [Account],
        skeets: [Skeet],
        viewerID: String?,
        now: String
    ) {
        guard let db, beginTransaction() else { return }
        var succeeded = true

        for account in accounts {
            guard !account.id.isEmpty else {
                NSLog("Sunset skeet archive: skipped an account without a DID")
                continue
            }
            guard let json = encodeAccount(account) else {
                succeeded = false
                break
            }
            succeeded = upsertAccountRow(
                db,
                id: account.id,
                handle: account.handle.lowercased(),
                name: account.name,
                json: json,
                now: now
            )
            if !succeeded { break }
        }

        if succeeded {
            for skeet in skeets {
                guard !Self.isBlockedPlaceholder(skeet) else { continue }
                guard let id = canonicalID(for: skeet) else {
                    NSLog("Sunset skeet archive: skipped a skeet without a canonical AT URI")
                    continue
                }
                guard let json = encodeSkeet(skeet) else {
                    succeeded = false
                    break
                }
                succeeded = upsertSkeetRow(
                    db,
                    id: id,
                    cid: SkeetID.cid(skeet.statusID),
                    statusID: skeet.statusID,
                    authorID: skeet.author.id,
                    authorHandle: skeet.author.handle.lowercased(),
                    createdAt: Self.isoString(from: skeet.date),
                    text: skeet.text,
                    json: json,
                    now: now,
                    replaceExisting: !Self.isPartialCopy(skeet)
                )
                if !succeeded { break }
                // A partial copy was not loaded with viewer state, so its
                // flags say nothing about the account's actions.
                if let viewerID, !Self.isPartialCopy(skeet) {
                    succeeded = writeViewerState(
                        ViewerState(
                            isLiked: skeet.isLiked,
                            isReskeeted: skeet.isReskeeted,
                            isBookmarked: skeet.isBookmarked
                        ),
                        viewerID: viewerID,
                        skeetID: id,
                        now: now
                    )
                    if !succeeded { break }
                }
            }
        }

        guard succeeded else {
            rollbackTransaction()
            return
        }
        if commitTransaction() {
            protectArchiveFiles()
        } else {
            rollbackTransaction()
        }
    }

    private nonisolated func upsertAccountRow(
        _ db: OpaquePointer,
        id: String,
        handle: String,
        name: String,
        json: String,
        now: String
    ) -> Bool {
        let sql = """
        INSERT INTO accounts (id, handle, name, json, first_seen_at, last_seen_at, last_refreshed_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            handle = excluded.handle,
            name = excluded.name,
            json = excluded.json,
            last_seen_at = excluded.last_seen_at,
            last_refreshed_at = excluded.last_refreshed_at;
        """
        guard let stmt = prepare(sql) else { return false }
        defer { sqlite3_finalize(stmt) }
        let values = [id, handle, name, json, now, now, now]
        for (offset, value) in values.enumerated() {
            guard bind(stmt, Int32(offset + 1), value) else { return false }
        }
        return stepWrite(stmt, operation: "upsert account")
    }

    private nonisolated func upsertSkeetRow(
        _ db: OpaquePointer,
        id: String,
        cid: String,
        statusID: String,
        authorID: String,
        authorHandle: String,
        createdAt: String,
        text: String,
        json: String,
        now: String,
        replaceExisting: Bool = true
    ) -> Bool {
        let onConflict = replaceExisting ? """
        ON CONFLICT(id) DO UPDATE SET
            cid = excluded.cid,
            status_id = excluded.status_id,
            author_id = excluded.author_id,
            author_handle = excluded.author_handle,
            created_at = excluded.created_at,
            text = excluded.text,
            json = excluded.json,
            schema_version = excluded.schema_version,
            last_seen_at = excluded.last_seen_at,
            last_refreshed_at = excluded.last_refreshed_at,
            deleted_at = COALESCE(skeets.deleted_at, excluded.deleted_at),
            deleted_reason = COALESCE(skeets.deleted_reason, excluded.deleted_reason);
        """ : """
        ON CONFLICT(id) DO UPDATE SET
            last_seen_at = excluded.last_seen_at;
        """
        let sql = """
        INSERT INTO skeets (
            id, cid, status_id, author_id, author_handle, created_at, text, json,
            schema_version, first_seen_at, last_seen_at, last_refreshed_at,
            deleted_at, deleted_reason
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL)
        \(onConflict)
        """
        guard let stmt = prepare(sql) else { return false }
        defer { sqlite3_finalize(stmt) }
        let values = [
            id, cid, statusID, authorID, authorHandle, createdAt, text, json,
            "\(Self.schemaVersion)", now, now, now
        ]
        for (offset, value) in values.enumerated() {
            guard bind(stmt, Int32(offset + 1), value) else { return false }
        }
        return stepWrite(stmt, operation: "upsert skeet")
    }

    private nonisolated func performRecordRelationship(
        ownerID: String,
        targetID: String,
        type: String,
        source: String,
        target: Account?,
        now: String
    ) {
        guard let db, beginTransaction() else { return }

        var targetJSON: String?
        if let target {
            guard let json = encodeAccount(target) else {
                rollbackTransaction()
                return
            }
            targetJSON = json
        }

        var succeeded = upsertRelationshipRow(
            db,
            ownerID: ownerID,
            targetID: targetID,
            type: type,
            source: source,
            targetJSON: targetJSON,
            now: now
        )

        if succeeded, let target, let targetJSON {
            if target.id.isEmpty {
                NSLog("Sunset skeet archive: skipped a relationship target without a DID")
            } else {
                succeeded = upsertAccountRow(
                    db,
                    id: target.id,
                    handle: target.handle.lowercased(),
                    name: target.name,
                    json: targetJSON,
                    now: now
                )
            }
        }

        guard succeeded else {
            rollbackTransaction()
            return
        }
        if commitTransaction() {
            protectArchiveFiles()
        } else {
            rollbackTransaction()
        }
    }

    /// `observed_at` stays out of the conflict update, so the first observation
    /// wins. A NULL incoming `target_json` keeps the stored snapshot.
    private nonisolated func upsertRelationshipRow(
        _ db: OpaquePointer,
        ownerID: String,
        targetID: String,
        type: String,
        source: String,
        targetJSON: String?,
        now: String
    ) -> Bool {
        let sql = """
        INSERT INTO relationships (owner_account_id, target_account_id, type, source, observed_at, target_json)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(owner_account_id, target_account_id, type) DO UPDATE SET
            source = excluded.source,
            target_json = COALESCE(excluded.target_json, relationships.target_json);
        """
        guard let stmt = prepare(sql) else { return false }
        defer { sqlite3_finalize(stmt) }
        let values = [ownerID, targetID, type, source, now]
        for (offset, value) in values.enumerated() {
            guard bind(stmt, Int32(offset + 1), value) else { return false }
        }
        if let targetJSON {
            guard bind(stmt, 6, targetJSON) else { return false }
        } else {
            let status = sqlite3_bind_null(stmt, 6)
            guard status == SQLITE_OK else {
                logSQLite(operation: "bind relationship target_json", status: status)
                return false
            }
        }
        return stepWrite(stmt, operation: "upsert relationship")
    }

    private nonisolated func performRemoveRelationship(ownerID: String, targetID: String, type: String) {
        guard db != nil else { return }
        let sql = """
        DELETE FROM relationships
        WHERE owner_account_id = ? AND target_account_id = ? AND type = ?;
        """
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        let values = [ownerID, targetID, type]
        for (offset, value) in values.enumerated() {
            guard bind(stmt, Int32(offset + 1), value) else { return }
        }
        guard stepWrite(stmt, operation: "remove relationship") else { return }
        protectArchiveFiles()
    }

    private nonisolated func performMarkDeleted(id requested: String, reason: String, now: String) {
        guard let db else { return }
        let base = SkeetID.uri(requested)
        let sql = """
        UPDATE skeets
        SET deleted_at = COALESCE(deleted_at, ?),
            deleted_reason = COALESCE(deleted_reason, ?),
            last_seen_at = ?
        WHERE id = ? OR status_id = ? OR id = ? OR status_id = ?;
        """
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        let values = [now, reason, now, requested, requested, base, base]
        for (offset, value) in values.enumerated() {
            guard bind(stmt, Int32(offset + 1), value) else { return }
        }
        guard stepWrite(stmt, operation: "mark skeet deleted") else { return }
        if sqlite3_changes(db) == 0 {
            NSLog("Sunset skeet archive: no archived skeet matched deletion marker for \(requested)")
        }
        protectArchiveFiles()
    }

    private nonisolated func performClearDeleted(id requested: String) {
        guard let db else { return }
        let base = SkeetID.uri(requested)
        let sql = """
        UPDATE skeets
        SET deleted_at = NULL, deleted_reason = NULL
        WHERE id = ? OR status_id = ? OR id = ? OR status_id = ?;
        """
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        let values = [requested, requested, base, base]
        for (offset, value) in values.enumerated() {
            guard bind(stmt, Int32(offset + 1), value) else { return }
        }
        guard stepWrite(stmt, operation: "clear deletion marker") else { return }
        if sqlite3_changes(db) == 0 {
            NSLog("Sunset skeet archive: no archived skeet matched clear request for \(requested)")
        }
        protectArchiveFiles()
    }

    private nonisolated func performFetch(id requested: String, viewerID: String?) -> ArchivedSkeet? {
        guard db != nil else { return nil }
        let base = SkeetID.uri(requested)
        let sql = """
        SELECT json, deleted_at, deleted_reason, last_seen_at, id
        FROM skeets
        WHERE id = ? OR status_id = ? OR id = ? OR status_id = ?
        ORDER BY CASE WHEN id = ? THEN 0 ELSE 1 END
        LIMIT 1;
        """
        guard let stmt = prepare(sql) else { return nil }
        defer { sqlite3_finalize(stmt) }
        let values = [requested, requested, base, base, requested]
        for (offset, value) in values.enumerated() {
            guard bind(stmt, Int32(offset + 1), value) else { return nil }
        }

        let status = sqlite3_step(stmt)
        guard status == SQLITE_ROW else {
            if status != SQLITE_DONE { logSQLite(operation: "fetch skeet", status: status) }
            return nil
        }
        let json = columnString(stmt, 0)
        let deletedAt = Self.date(from: columnString(stmt, 1))
        let reason = columnString(stmt, 2)
        let deletedReason = reason.isEmpty ? nil : reason
        let lastSeenAt = Self.date(from: columnString(stmt, 3)) ?? Date()
        let rowID = columnString(stmt, 4)

        guard var skeet = decodeSkeet(
            from: json,
            deletedAt: deletedAt,
            deletedReason: deletedReason,
            context: requested
        ) else { return nil }
        if let viewerID, let state = fetchViewerState(viewerID: viewerID, skeetID: rowID) {
            skeet.isLiked = state.isLiked
            skeet.isReskeeted = state.isReskeeted
            skeet.isBookmarked = state.isBookmarked
        }
        return ArchivedSkeet(
            skeet: skeet,
            deletedAt: deletedAt,
            deletedReason: deletedReason,
            lastSeenAt: lastSeenAt
        )
    }

    private nonisolated func performFetchRelationships(
        ownerID: String,
        type: String,
        limit: Int,
        unfollowedOnly: Bool
    ) -> [ArchivedRelationship] {
        guard db != nil else { return [] }
        let filter = unfollowedOnly ? " AND has_unfollowed = 1" : ""
        let sql = """
        SELECT owner_account_id, target_account_id, type, source, observed_at, target_json,
               removed_at, has_unfollowed
        FROM relationships
        WHERE owner_account_id = ? AND type = ?\(filter)
        ORDER BY COALESCE(removed_at, observed_at) DESC
        LIMIT ?;
        """
        guard let stmt = prepare(sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        guard bind(stmt, 1, ownerID), bind(stmt, 2, type) else { return [] }
        let limitStatus = sqlite3_bind_int(stmt, 3, Int32(limit))
        guard limitStatus == SQLITE_OK else {
            logSQLite(operation: "bind relationship limit", status: limitStatus)
            return []
        }

        var relationships: [ArchivedRelationship] = []
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            let observedAt = Self.date(from: columnString(stmt, 4)) ?? Date()
            relationships.append(ArchivedRelationship(
                ownerID: columnString(stmt, 0),
                targetID: columnString(stmt, 1),
                type: columnString(stmt, 2),
                source: columnString(stmt, 3),
                observedAt: observedAt,
                removedAt: Self.date(from: columnString(stmt, 6)),
                hasUnfollowed: sqlite3_column_int64(stmt, 7) != 0,
                target: decodeAccount(from: columnString(stmt, 5))
            ))
            status = sqlite3_step(stmt)
        }
        if status != SQLITE_DONE { logSQLite(operation: "fetch relationships", status: status) }
        return relationships
    }

    private nonisolated func performFetchSkeets(authorHandle: String, limit: Int, offset: Int) -> [Skeet] {
        guard db != nil else { return [] }
        let sql = """
        SELECT json, deleted_at, deleted_reason
        FROM skeets
        WHERE author_handle = ?
        ORDER BY created_at DESC
        LIMIT ? OFFSET ?;
        """
        guard let stmt = prepare(sql) else { return [] }
        defer { sqlite3_finalize(stmt) }
        guard bind(stmt, 1, authorHandle) else { return [] }
        let limitStatus = sqlite3_bind_int(stmt, 2, Int32(limit))
        guard limitStatus == SQLITE_OK else {
            logSQLite(operation: "bind skeet limit", status: limitStatus)
            return []
        }
        let offsetStatus = sqlite3_bind_int(stmt, 3, Int32(offset))
        guard offsetStatus == SQLITE_OK else {
            logSQLite(operation: "bind skeet offset", status: offsetStatus)
            return []
        }

        var skeets: [Skeet] = []
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            let deletedAt = Self.date(from: columnString(stmt, 1))
            let reason = columnString(stmt, 2)
            let deletedReason = reason.isEmpty ? nil : reason
            if let skeet = decodeSkeet(
                from: columnString(stmt, 0),
                deletedAt: deletedAt,
                deletedReason: deletedReason,
                context: authorHandle
            ) {
                skeets.append(skeet)
            }
            status = sqlite3_step(stmt)
        }
        if status != SQLITE_DONE { logSQLite(operation: "fetch skeets by author", status: status) }
        return skeets
    }

    private nonisolated func performCount(_ sql: String) -> Int {
        guard db != nil, let stmt = prepare(sql) else { return 0 }
        defer { sqlite3_finalize(stmt) }
        let status = sqlite3_step(stmt)
        guard status == SQLITE_ROW else {
            if status != SQLITE_DONE { logSQLite(operation: "count rows", status: status) }
            return 0
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private nonisolated func performClear(includeAccounts: Bool, authorHandle: String?) {
        guard db != nil, beginTransaction() else { return }
        var succeeded = true

        if let handle = authorHandle {
            // Viewer state goes with the skeets it belongs to.
            guard let states = prepare("""
            DELETE FROM viewer_states
            WHERE skeet_id IN (SELECT id FROM skeets WHERE author_handle = ?);
            """) else {
                rollbackTransaction()
                return
            }
            succeeded = bind(states, 1, handle) && stepWrite(states, operation: "clear viewer states by author")
            sqlite3_finalize(states)
            if succeeded {
                guard let stmt = prepare("DELETE FROM skeets WHERE author_handle = ?;") else {
                    rollbackTransaction()
                    return
                }
                succeeded = bind(stmt, 1, handle) && stepWrite(stmt, operation: "clear skeets by author")
                sqlite3_finalize(stmt)
            }
        } else {
            succeeded = exec("DELETE FROM viewer_states;") && exec("DELETE FROM skeets;")
        }
        if succeeded && includeAccounts {
            succeeded = exec("DELETE FROM accounts;")
            if succeeded {
                // Relationship observations are account-scoped history, so they
                // go with a full archive clear but survive a skeet-only clear.
                succeeded = exec("DELETE FROM relationships;")
            }
            if succeeded {
                succeeded = exec("DELETE FROM follower_snapshots;")
            }
        }

        guard succeeded else {
            rollbackTransaction()
            return
        }
        guard commitTransaction() else {
            rollbackTransaction()
            return
        }
        if authorHandle == nil { _ = exec("VACUUM;") }
        protectArchiveFiles()
    }

    private nonisolated func performApplyFollowerSnapshot(
        ownerID: String,
        handle: String,
        dids: [String],
        accountsByDID: [String: Account],
        pageCount: Int,
        complete: Bool,
        now: String
    ) -> [String] {
        guard let db, beginTransaction() else { return [] }
        var succeeded = true
        var newlyUnfollowed: [String] = []

        for account in accountsByDID.values {
            guard let json = encodeAccount(account) else {
                succeeded = false
                break
            }
            succeeded = upsertAccountRow(
                db,
                id: account.id,
                handle: account.handle.lowercased(),
                name: account.name,
                json: json,
                now: now
            )
            if !succeeded { break }
        }
        guard succeeded else {
            rollbackTransaction()
            return []
        }

        let hadBaseline = performHasFollowerBaseline(ownerID: ownerID)
        let upsertSQL = """
        INSERT INTO relationships
            (owner_account_id, target_account_id, type, source, observed_at, removed_at, has_unfollowed, target_json)
        VALUES (?, ?, 'follower', 'snapshot', ?, NULL, 0, ?)
        ON CONFLICT(owner_account_id, target_account_id, type) DO UPDATE SET
            source = 'snapshot',
            observed_at = excluded.observed_at,
            removed_at = NULL,
            has_unfollowed = 0,
            target_json = COALESCE(excluded.target_json, relationships.target_json);
        """
        var upStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, upsertSQL, -1, &upStmt, nil) == SQLITE_OK, let upStmt {
            for did in dids {
                sqlite3_reset(upStmt)
                sqlite3_clear_bindings(upStmt)
                guard bind(upStmt, 1, ownerID), bind(upStmt, 2, did), bind(upStmt, 3, now) else {
                    succeeded = false
                    break
                }
                if let json = accountsByDID[did].flatMap({ encodeAccount($0) }) {
                    guard bind(upStmt, 4, json) else { succeeded = false; break }
                } else {
                    let status = sqlite3_bind_null(upStmt, 4)
                    guard status == SQLITE_OK else {
                        logSQLite(operation: "bind snapshot target_json", status: status)
                        succeeded = false
                        break
                    }
                }
                guard stepWrite(upStmt, operation: "upsert snapshot follower") else {
                    succeeded = false
                    break
                }
            }
            sqlite3_finalize(upStmt)
        } else {
            succeeded = false
        }
        guard succeeded else {
            rollbackTransaction()
            return []
        }

        // Only a complete snapshot after a baseline can establish an unfollow.
        if hadBaseline && complete {
            succeeded = exec("CREATE TEMP TABLE IF NOT EXISTS temp_follower_snapshot(id TEXT PRIMARY KEY);")
                && exec("DELETE FROM temp_follower_snapshot;")
            if succeeded {
                let insertSQL = "INSERT OR IGNORE INTO temp_follower_snapshot(id) VALUES (?);"
                var insertStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, insertSQL, -1, &insertStmt, nil) == SQLITE_OK, let insertStmt {
                    for did in dids {
                        sqlite3_reset(insertStmt)
                        sqlite3_clear_bindings(insertStmt)
                        guard bind(insertStmt, 1, did) else { succeeded = false; break }
                        guard stepWrite(insertStmt, operation: "stage snapshot DID") else {
                            succeeded = false
                            break
                        }
                    }
                } else {
                    succeeded = false
                }
                if let insertStmt { sqlite3_finalize(insertStmt) }
            }
            if succeeded {
                let findSQL = """
                SELECT target_account_id FROM relationships
                WHERE owner_account_id = ? AND type = 'follower' AND has_unfollowed = 0
                  AND target_account_id NOT IN (SELECT id FROM temp_follower_snapshot);
                """
                var findStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, findSQL, -1, &findStmt, nil) == SQLITE_OK, let findStmt {
                    succeeded = bind(findStmt, 1, ownerID)
                    var status = sqlite3_step(findStmt)
                    while status == SQLITE_ROW {
                        newlyUnfollowed.append(columnString(findStmt, 0))
                        status = sqlite3_step(findStmt)
                    }
                    if status != SQLITE_DONE { succeeded = false }
                } else {
                    succeeded = false
                }
                if let findStmt { sqlite3_finalize(findStmt) }
            }
            if succeeded && !newlyUnfollowed.isEmpty {
                let markSQL = """
                UPDATE relationships
                SET has_unfollowed = 1, removed_at = COALESCE(removed_at, ?)
                WHERE owner_account_id = ? AND type = 'follower' AND has_unfollowed = 0
                  AND target_account_id NOT IN (SELECT id FROM temp_follower_snapshot);
                """
                var markStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, markSQL, -1, &markStmt, nil) == SQLITE_OK, let markStmt {
                    succeeded = bind(markStmt, 1, now) && bind(markStmt, 2, ownerID)
                        && stepWrite(markStmt, operation: "mark unfollowers")
                } else {
                    succeeded = false
                }
                if let markStmt { sqlite3_finalize(markStmt) }
            }
            _ = exec("DELETE FROM temp_follower_snapshot;")
        }
        guard succeeded else {
            rollbackTransaction()
            return []
        }

        let metaSQL = """
        INSERT INTO follower_snapshots
            (owner_account_id, handle, last_snapshot_at, page_count, entry_count, complete)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(owner_account_id) DO UPDATE SET
            handle = excluded.handle,
            last_snapshot_at = excluded.last_snapshot_at,
            page_count = excluded.page_count,
            entry_count = excluded.entry_count,
            complete = excluded.complete;
        """
        var metaStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, metaSQL, -1, &metaStmt, nil) == SQLITE_OK, let metaStmt {
            let values = [ownerID, handle, now]
            for (offset, value) in values.enumerated() {
                guard bind(metaStmt, Int32(offset + 1), value) else { succeeded = false; break }
            }
            if succeeded {
                let b1 = sqlite3_bind_int64(metaStmt, 4, Int64(min(max(pageCount, 0), Int(Int32.max))))
                let b2 = sqlite3_bind_int64(metaStmt, 5, Int64(dids.count))
                let b3 = sqlite3_bind_int64(metaStmt, 6, complete ? 1 : 0)
                succeeded = b1 == SQLITE_OK && b2 == SQLITE_OK && b3 == SQLITE_OK
                    && stepWrite(metaStmt, operation: "record follower snapshot")
            }
        } else {
            succeeded = false
        }
        if let metaStmt { sqlite3_finalize(metaStmt) }
        guard succeeded, commitTransaction() else {
            rollbackTransaction()
            return []
        }
        protectArchiveFiles()
        return newlyUnfollowed
    }

    private nonisolated func performHasFollowerBaseline(ownerID: String) -> Bool {
        guard let stmt = prepare("SELECT 1 FROM follower_snapshots WHERE owner_account_id = ?;") else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        guard bind(stmt, 1, ownerID) else { return false }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private nonisolated func performFollowerSnapshotInfo(ownerID: String) -> FollowerSnapshotInfo {
        guard let stmt = prepare("""
            SELECT last_snapshot_at, page_count, entry_count, complete
            FROM follower_snapshots WHERE owner_account_id = ?;
            """) else { return .empty }
        defer { sqlite3_finalize(stmt) }
        guard bind(stmt, 1, ownerID), sqlite3_step(stmt) == SQLITE_ROW else { return .empty }
        return FollowerSnapshotInfo(
            hasBaseline: true,
            lastUpdatedAt: Self.date(from: columnString(stmt, 0)),
            isComplete: sqlite3_column_int64(stmt, 3) != 0,
            entryCount: Int(sqlite3_column_int64(stmt, 2)),
            pageCount: Int(sqlite3_column_int64(stmt, 1))
        )
    }

    private nonisolated func beginTransaction() -> Bool {
        exec("BEGIN IMMEDIATE TRANSACTION;")
    }

    private nonisolated func commitTransaction() -> Bool {
        exec("COMMIT;")
    }

    private nonisolated func rollbackTransaction() {
        _ = exec("ROLLBACK;")
    }

    private nonisolated func exec(_ sql: String) -> Bool {
        guard let db else { return false }
        var errorMessage: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        guard status == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "unknown error"
            if let errorMessage { sqlite3_free(UnsafeMutableRawPointer(errorMessage)) }
            NSLog("Sunset skeet archive: SQL \(status) failed (\(message)): \(sql)")
            return false
        }
        return true
    }

    private nonisolated func prepare(_ sql: String) -> OpaquePointer? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        let status = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard status == SQLITE_OK else {
            logSQLite(operation: "prepare \(sql)", status: status)
            if let stmt { sqlite3_finalize(stmt) }
            return nil
        }
        return stmt
    }

    private nonisolated func stepWrite(_ stmt: OpaquePointer, operation: String) -> Bool {
        let status = sqlite3_step(stmt)
        guard status == SQLITE_DONE else {
            logSQLite(operation: operation, status: status)
            return false
        }
        return true
    }

    /// SQLITE_TRANSIENT copies the bytes, so the string's storage can go away
    /// when the closure exits.
    private nonisolated func bind(_ stmt: OpaquePointer, _ index: Int32, _ value: String) -> Bool {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let status = value.withCString { sqlite3_bind_text(stmt, index, $0, -1, transient) }
        guard status == SQLITE_OK else {
            logSQLite(operation: "bind text", status: status)
            return false
        }
        return true
    }

    private nonisolated func columnString(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let cString = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cString)
    }

    private nonisolated func scalarString(_ sql: String) -> String {
        guard let stmt = prepare(sql) else { return "" }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return "" }
        return columnString(stmt, 0)
    }

    private nonisolated func logSQLite(operation: String, status: Int32) {
        let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "no open database"
        NSLog("Sunset skeet archive: \(operation) failed (code \(status)): \(message)")
    }

    private nonisolated func performAccounts(handles: [String]) -> [String: Account] {
        guard db != nil else { return [:] }
        let sql = """
        SELECT json FROM accounts
        WHERE handle = ?
        ORDER BY last_seen_at DESC
        LIMIT 1;
        """
        var result: [String: Account] = [:]
        for handle in handles {
            guard let stmt = prepare(sql) else { continue }
            defer { sqlite3_finalize(stmt) }
            guard bind(stmt, 1, handle) else { continue }
            guard sqlite3_step(stmt) == SQLITE_ROW else { continue }
            guard let account = decodeAccount(from: columnString(stmt, 0)) else { continue }
            result[handle] = account
        }
        return result
    }

    private nonisolated func performFetchProfileHeaderExtras(
        viewerID: String,
        accountID: String,
        handle: String
    ) -> ProfileHeaderExtras? {
        guard db != nil else { return nil }
        let sql = """
        SELECT account_details_json, account_details_refreshed_at,
               followers_you_know_json, followers_you_know_refreshed_at
        FROM profile_header_extras
        WHERE viewer_account_id = ?
          AND (account_id = ? OR handle = ?)
        ORDER BY CASE WHEN account_id = ? THEN 0 ELSE 1 END
        LIMIT 1;
        """
        guard let stmt = prepare(sql) else { return nil }
        defer { sqlite3_finalize(stmt) }
        for (offset, value) in [viewerID, accountID, handle, accountID].enumerated() {
            guard bind(stmt, Int32(offset + 1), value) else { return nil }
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }

        let detailsJSON = columnString(stmt, 0)
        let detailsAt = columnString(stmt, 1)
        let followersJSON = columnString(stmt, 2)
        let followersAt = columnString(stmt, 3)

        let details: AccountDetails? = decodeOptionalValue(
            detailsJSON,
            context: "cached account details"
        )
        let followers: [Account]? = decodeOptionalValue(
            followersJSON,
            context: "cached followers you know"
        )
        guard details != nil || followers != nil else { return nil }
        return ProfileHeaderExtras(
            details: details,
            detailsRefreshedAt: Self.date(from: detailsAt),
            followersYouKnow: followers,
            followersYouKnowRefreshedAt: Self.date(from: followersAt)
        )
    }

    private nonisolated func performSaveProfileHeaderExtras(
        viewerID: String,
        accountID: String,
        handle: String,
        detailsJSON: String,
        followersJSON: String,
        now: String
    ) {
        guard db != nil else { return }
        let sql = """
        INSERT INTO profile_header_extras (
            viewer_account_id, account_id, handle,
            account_details_json, account_details_refreshed_at,
            followers_you_know_json, followers_you_know_refreshed_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(viewer_account_id, account_id) DO UPDATE SET
            handle = excluded.handle,
            account_details_json = COALESCE(
                NULLIF(excluded.account_details_json, ''),
                profile_header_extras.account_details_json
            ),
            account_details_refreshed_at = COALESCE(
                NULLIF(excluded.account_details_refreshed_at, ''),
                profile_header_extras.account_details_refreshed_at
            ),
            followers_you_know_json = COALESCE(
                NULLIF(excluded.followers_you_know_json, ''),
                profile_header_extras.followers_you_know_json
            ),
            followers_you_know_refreshed_at = COALESCE(
                NULLIF(excluded.followers_you_know_refreshed_at, ''),
                profile_header_extras.followers_you_know_refreshed_at
            );
        """
        guard let stmt = prepare(sql) else { return }
        defer { sqlite3_finalize(stmt) }
        let values = [
            viewerID, accountID, handle, detailsJSON,
            detailsJSON.isEmpty ? "" : now,
            followersJSON,
            followersJSON.isEmpty ? "" : now
        ]
        for (offset, value) in values.enumerated() {
            guard bind(stmt, Int32(offset + 1), value) else { return }
        }
        _ = stepWrite(stmt, operation: "save profile header extras")
    }

    private nonisolated func encodeValue<T: Encodable>(_ value: T, context: String) -> String? {
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private nonisolated func decodeOptionalValue<T: Decodable>(
        _ json: String,
        context: String
    ) -> T? {
        guard !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            NSLog("Sunset skeet archive: could not decode \(context): \(error.localizedDescription)")
            return nil
        }
    }

    private nonisolated func encodeSkeet(_ skeet: Skeet) -> String? {
        do {
            let stored = Self.contentOnly(skeet)
            let data = try encoder.encode(stored)
            return String(data: data, encoding: .utf8)
        } catch {
            NSLog("Sunset skeet archive: could not encode skeet \(skeet.id): \(error.localizedDescription)")
            return nil
        }
    }

    /// The archive keeps a post's content and public counts. Feed context
    /// (shown as a reskeet, blocked in this thread) and viewer state (liked,
    /// reskeeted, bookmarked) depend on where and by which account the post was
    /// last seen, and the archive is shared by every account.
    nonisolated static func contentOnly(_ skeet: Skeet) -> Skeet {
        var stored = skeet
        stored.isBlocked = false
        stored.isReskeet = false
        stored.isLiked = false
        stored.isReskeeted = false
        stored.isBookmarked = false
        return stored
    }

    struct ViewerState: Sendable, Equatable {
        var isLiked: Bool
        var isReskeeted: Bool
        var isBookmarked: Bool

        var isEmpty: Bool { !isLiked && !isReskeeted && !isBookmarked }
    }

    /// Only a signed-in account's DID keys viewer state, never the signed-out
    /// placeholder.
    private nonisolated static func validViewerID(_ id: String?) -> String? {
        guard let id = id?.trimmingCharacters(in: .whitespacesAndNewlines),
              id.hasPrefix("did:") else { return nil }
        return id
    }

    private nonisolated func writeViewerState(
        _ state: ViewerState,
        viewerID: String,
        skeetID: String,
        now: String
    ) -> Bool {
        if state.isEmpty {
            guard let stmt = prepare(
                "DELETE FROM viewer_states WHERE account_id = ? AND skeet_id = ?;"
            ) else { return false }
            defer { sqlite3_finalize(stmt) }
            guard bind(stmt, 1, viewerID), bind(stmt, 2, skeetID) else { return false }
            return stepWrite(stmt, operation: "clear viewer state")
        }
        let sql = """
        INSERT INTO viewer_states (account_id, skeet_id, is_liked, is_reskeeted, is_bookmarked, updated_at)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(account_id, skeet_id) DO UPDATE SET
            is_liked = excluded.is_liked,
            is_reskeeted = excluded.is_reskeeted,
            is_bookmarked = excluded.is_bookmarked,
            updated_at = excluded.updated_at;
        """
        guard let stmt = prepare(sql) else { return false }
        defer { sqlite3_finalize(stmt) }
        let values = [
            viewerID, skeetID,
            state.isLiked ? "1" : "0",
            state.isReskeeted ? "1" : "0",
            state.isBookmarked ? "1" : "0",
            now
        ]
        for (offset, value) in values.enumerated() {
            guard bind(stmt, Int32(offset + 1), value) else { return false }
        }
        return stepWrite(stmt, operation: "upsert viewer state")
    }

    private nonisolated func fetchViewerState(viewerID: String, skeetID: String) -> ViewerState? {
        guard let stmt = prepare("""
        SELECT is_liked, is_reskeeted, is_bookmarked
        FROM viewer_states WHERE account_id = ? AND skeet_id = ?;
        """) else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard bind(stmt, 1, viewerID), bind(stmt, 2, skeetID),
              sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return ViewerState(
            isLiked: sqlite3_column_int(stmt, 0) != 0,
            isReskeeted: sqlite3_column_int(stmt, 1) != 0,
            isBookmarked: sqlite3_column_int(stmt, 2) != 0
        )
    }

    /// Bluesky's stand-in for a blocked post: no text, no record, no counts.
    /// It must never be saved, or it would erase the real copy.
    private nonisolated static func isBlockedPlaceholder(_ skeet: Skeet) -> Bool {
        skeet.author.handle == "blocked"
    }

    /// A copy without a CID was not served by Bluesky as a full post, e.g. a
    /// skeet rebuilt from a quote embed. It has no counts or reply data, so it
    /// may start a row but never replace one.
    private nonisolated static func isPartialCopy(_ skeet: Skeet) -> Bool {
        SkeetID.cid(skeet.statusID).isEmpty
    }

    private nonisolated func encodeAccount(_ account: Account) -> String? {
        do {
            let data = try encoder.encode(account)
            return String(data: data, encoding: .utf8)
        } catch {
            NSLog("Sunset skeet archive: could not encode account \(account.id): \(error.localizedDescription)")
            return nil
        }
    }

    /// Decodes an archived skeet and applies deletion metadata from the SQLite
    /// columns, which are the source of truth for deletion.
    private nonisolated func decodeSkeet(
        from json: String,
        deletedAt: Date?,
        deletedReason: String?,
        context: String
    ) -> Skeet? {
        guard let data = json.data(using: .utf8) else {
            NSLog("Sunset skeet archive: archived skeet \(context) has no UTF-8 JSON")
            return nil
        }
        do {
            // Rows written before content-only storage still carry feed and
            // viewer state, so strip it on read too.
            var skeet = Self.contentOnly(try decoder.decode(Skeet.self, from: data))
            skeet.deletedAt = deletedAt
            skeet.deletedReason = deletedReason
            return skeet
        } catch {
            NSLog("Sunset skeet archive: could not decode archived skeet \(context): \(error.localizedDescription)")
            return nil
        }
    }

    /// Tolerant snapshot decode. A missing or stale `target_json` yields nil
    /// instead of failing the whole relationship read.
    private nonisolated func decodeAccount(from json: String) -> Account? {
        guard !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
        do {
            return try decoder.decode(Account.self, from: data)
        } catch {
            NSLog("Sunset skeet archive: could not decode archived relationship target: \(error.localizedDescription)")
            return nil
        }
    }

    /// Only skeet authors carry a DID. Quoted and reply authors stay in the
    /// skeet JSON and are not archived as separate accounts.
    private func uniqueAuthors(in skeets: [Skeet]) -> [Account] {
        var authors: [Account] = []
        var seenIDs: Set<String> = []
        for skeet in skeets {
            let author = skeet.author
            guard !author.id.isEmpty,
                  !author.id.hasPrefix("handle:"),
                  seenIDs.insert(author.id).inserted else { continue }
            authors.append(author)
        }
        return authors
    }

    /// Bluesky posts use an AT URI as their canonical key. Rows with only the
    /// `uri|cid` alias use the URI part as the key.
    private nonisolated func canonicalID(for skeet: Skeet) -> String? {
        let id = skeet.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.hasPrefix("at://") { return id }
        let alias = SkeetID.uri(skeet.statusID)
        let key = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    private nonisolated static func archiveDirectoryURL() -> URL {
        let fileManager = FileManager.default
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
        return base.appendingPathComponent(directoryName, isDirectory: true)
    }

    private nonisolated static func isoString(from date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    private nonisolated static func date(from string: String) -> Date? {
        guard !string.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }
}
