import Foundation

struct ScheduledSkeet: Identifiable, Codable, Hashable {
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
    var scheduledAt: Date
    var lastAttemptAt: Date?
    var lastError: String?

    var preview: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if poll != nil {
            return "Poll"
        }
        guard !attachments.isEmpty else {
            return "Scheduled Skeet"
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

/// Local queue for posts that should go out later. The app checks it on the
/// same background cadence as notifications, with no server-side scheduling.
@MainActor
final class ScheduledSkeetStore: ObservableObject {
    static let shared = ScheduledSkeetStore()

    static let retryInterval: TimeInterval = 300

    @Published private(set) var scheduledSkeets: [ScheduledSkeet] = []

    private let fileURL: URL

    private init() {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
        fileURL = support
            .appendingPathComponent("Sunset", isDirectory: true)
            .appendingPathComponent("scheduled_skeets.json")
        load()
    }

    func scheduled(for accountHandle: String) -> [ScheduledSkeet] {
        let handle = accountHandle.normalizedBlueskyHandle
        return scheduledSkeets
            .filter { $0.accountHandle.normalizedBlueskyHandle == handle }
            .sorted { $0.scheduledAt < $1.scheduledAt }
    }

    func due(for accountHandle: String, at date: Date = Date()) -> [ScheduledSkeet] {
        scheduled(for: accountHandle).filter { skeet in
            guard skeet.scheduledAt <= date else { return false }
            guard let lastAttemptAt = skeet.lastAttemptAt else { return true }
            return date.timeIntervalSince(lastAttemptAt) >= Self.retryInterval
        }
    }

    func save(_ skeet: ScheduledSkeet) {
        let previous = scheduledSkeets.first { $0.id == skeet.id }
        var stored = skeet
        stored.attachments = skeet.attachments.map(DraftMediaStore.externalize)

        if let index = scheduledSkeets.firstIndex(where: { $0.id == skeet.id }) {
            scheduledSkeets[index] = stored
        } else {
            scheduledSkeets.append(stored)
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
        guard let skeet = scheduledSkeets.first(where: { $0.id == id }) else {
            return
        }
        DraftMediaStore.removeFiles(for: skeet.attachments)
        scheduledSkeets.removeAll { $0.id == id }
        persist()
    }

    func delete(_ skeet: ScheduledSkeet) {
        delete(skeet.id)
    }

    func markAttempt(_ id: UUID, error: String?) {
        guard let index = scheduledSkeets.firstIndex(where: { $0.id == id }) else {
            return
        }
        scheduledSkeets[index].lastAttemptAt = Date()
        scheduledSkeets[index].lastError = error
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        scheduledSkeets = (try? decoder.decode([ScheduledSkeet].self, from: data)) ?? []
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(scheduledSkeets) else { return }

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
