import Foundation

/// Private notes stored per handle on this device. They are never sent to
/// Bluesky.
@MainActor
final class AccountNotesStore: ObservableObject {
    static let shared = AccountNotesStore()

    @Published private(set) var notes: [String: String] = [:]

    private let fileURL: URL

    private init(fileURL: URL? = nil) {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
        let base = fileURL ?? support.appendingPathComponent("Sunset", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: base,
            withIntermediateDirectories: true
        )
        self.fileURL = base.appendingPathComponent("account-notes.json")
        load()
    }

    func note(for handle: String) -> String {
        notes[handle.normalizedBlueskyHandle] ?? ""
    }

    func setNote(_ note: String, for handle: String) {
        let key = handle.normalizedBlueskyHandle
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            notes.removeValue(forKey: key)
        } else {
            notes[key] = note
        }
        save()
    }

    func hasNote(for handle: String) -> Bool {
        !note(for: handle).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return
        }
        notes = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(notes) else { return }
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }
}
