import Foundation

struct DraftAttachment: Identifiable, Codable, Hashable {
    let id: UUID
    var data: Data
    let mimeType: String
    let filename: String
    var altText: String? = nil
    var isSensitive: Bool? = nil
    var kind: ComposeAttachmentKind? = nil
    var durationSeconds: Double? = nil
    var storedFilename: String? = nil

    var resolvedKind: ComposeAttachmentKind {
        kind ?? ComposeMedia.kind(forMimeType: mimeType, filename: filename)
    }

    func resolvedData() -> Data? {
        if !data.isEmpty {
            return data
        }
        guard let storedFilename else { return nil }
        return DraftMediaStore.read(filename: storedFilename)
    }
}

extension Array where Element == DraftAttachment {
    var mediaSummary: String? {
        guard !isEmpty else { return nil }
        let kinds = map(\.resolvedKind)
        if kinds.contains(.video) {
            return "Video"
        }
        if kinds.contains(.gif) {
            return "GIF"
        }
        return "\(count) image\(count == 1 ? "" : "s")"
    }

    var mediaIconName: String {
        let kinds = map(\.resolvedKind)
        if kinds.contains(.video) {
            return "film"
        }
        return "photo"
    }
}

struct SkeetDraft: Identifiable, Codable, Hashable {
    let id: UUID
    let accountHandle: String
    var text: String
    var attachments: [DraftAttachment]
    var poll: SkeetPoll?
    var replyToID: String?
    var replyToHandle: String?
    var replyToAuthorName: String? = nil
    var replyToAuthorAvatarURL: URL? = nil
    var replyToAuthorIsVerified: Bool? = nil
    var replyToText: String? = nil
    var replyToCreatedAt: Date? = nil
    var replyToStatusID: String? = nil
    var quoteURL: String?
    var quoteAuthorName: String?
    var quoteAuthorHandle: String?
    var quoteAuthorAvatarURL: URL? = nil
    var quoteAuthorIsVerified: Bool? = nil
    var quoteCreatedAt: Date? = nil
    var quoteStatusID: String? = nil
    var quoteText: String?
    var quoteMedia: [Media]? = nil
    let createdAt: Date
    var updatedAt: Date

    var preview: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if poll != nil {
            return "Poll"
        }
        guard !attachments.isEmpty else {
            return "Empty draft"
        }
        let kinds = attachments.map(\.resolvedKind)
        if kinds.contains(.video) {
            return "Video Skeet"
        }
        if kinds.contains(.gif) {
            return "GIF Skeet"
        }
        return "Image Skeet"
    }
}

/// Keeps large media bytes out of the drafts JSON. Metadata stays in
/// drafts.json and the bytes live in a private support folder.
enum DraftMediaStore {
    private static var directory: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
        return support
            .appendingPathComponent("Sunset", isDirectory: true)
            .appendingPathComponent("media", isDirectory: true)
    }

    static func externalize(_ attachment: DraftAttachment) -> DraftAttachment {
        var stored = attachment
        guard stored.storedFilename == nil, !stored.data.isEmpty else {
            return stored
        }
        guard stored.resolvedKind.isPlayable || stored.data.count > 2_000_000 else {
            return stored
        }

        let ext = ComposeMedia.fileExtension(
            forMimeType: stored.mimeType,
            filename: stored.filename
        )
        let filename = "\(UUID().uuidString).\(ext)"
        guard let url = write(stored.data, filename: filename) else {
            return stored
        }

        stored.data = Data()
        stored.storedFilename = url.lastPathComponent
        return stored
    }

    static func read(filename: String) -> Data? {
        let safeName = (filename as NSString).lastPathComponent
        guard !safeName.isEmpty else { return nil }
        return try? Data(contentsOf: directory.appendingPathComponent(safeName))
    }

    static func removeFiles(for attachments: [DraftAttachment]) {
        for attachment in attachments {
            guard let filename = attachment.storedFilename else { continue }
            remove(filename: filename)
        }
    }

    static func removeFiles(
        from previous: [DraftAttachment],
        keeping current: [DraftAttachment]
    ) {
        let keep = Set(current.compactMap(\.storedFilename))
        for attachment in previous {
            guard let filename = attachment.storedFilename,
                  !keep.contains(filename) else {
                continue
            }
            remove(filename: filename)
        }
    }

    private static func write(_ data: Data, filename: String) -> URL? {
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let url = directory.appendingPathComponent(filename)
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
            return url
        } catch {
            return nil
        }
    }

    private static func remove(filename: String) {
        let safeName = (filename as NSString).lastPathComponent
        guard !safeName.isEmpty else { return }
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(safeName)
        )
    }
}

/// Saves unfinished posts locally. Drafts belong to the account that created
/// them and are removed once the post is sent or deleted.
@MainActor
final class DraftStore: ObservableObject {
    static let shared = DraftStore()

    @Published private(set) var drafts: [SkeetDraft] = []

    private let fileURL: URL

    private init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
        fileURL = support
            .appendingPathComponent("Sunset", isDirectory: true)
            .appendingPathComponent("drafts.json")
        load()
    }

    func drafts(for accountHandle: String) -> [SkeetDraft] {
        let handle = accountHandle.normalizedBlueskyHandle
        return drafts
            .filter { $0.accountHandle.normalizedBlueskyHandle == handle }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    func save(_ draft: SkeetDraft) {
        let previous = drafts.first { $0.id == draft.id }
        var stored = draft
        stored.attachments = draft.attachments.map(DraftMediaStore.externalize)

        if let index = drafts.firstIndex(where: { $0.id == draft.id }) {
            drafts[index] = stored
        } else {
            drafts.append(stored)
        }

        if let previous {
            DraftMediaStore.removeFiles(
                from: previous.attachments,
                keeping: stored.attachments
            )
        }
        persist()
    }

    func delete(_ id: UUID) {
        guard let draft = drafts.first(where: { $0.id == id }) else { return }
        DraftMediaStore.removeFiles(for: draft.attachments)
        drafts.removeAll { $0.id == id }
        persist()
    }

    func delete(_ draft: SkeetDraft) {
        delete(draft.id)
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        drafts = (try? decoder.decode([SkeetDraft].self, from: data)) ?? []
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(drafts) else { return }

        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }
}
