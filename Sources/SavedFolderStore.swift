import Foundation
import Combine

struct SavedFolder: Identifiable, Hashable, Codable, Sendable {
    let id: String
    var name: String

    init(id: String = UUID().uuidString, name: String) {
        self.id = id
        self.name = name
    }
}

/// Local folders for organizing saved posts. These stay on this Mac because
/// Bluesky has no public bookmark-folder API.
@MainActor
final class SavedFolderStore: ObservableObject {
    static let shared = SavedFolderStore()

    @Published private(set) var folders: [SavedFolder] = []
    /// folderID -> skeetIDs
    @Published private(set) var membership: [String: [String]] = [:]

    private let fileURL: URL

    private init() {
        let dir = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0].appendingPathComponent("Sunset", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("saved-folders.json")
        load()
    }

    private struct Payload: Codable {
        var folders: [SavedFolder]
        var membership: [String: [String]]
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return }
        folders = payload.folders
        membership = payload.membership
    }

    private func save() {
        let payload = Payload(folders: folders, membership: membership)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    func createFolder(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        folders.append(SavedFolder(name: trimmed))
        save()
    }

    func renameFolder(id: String, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].name = trimmed
        save()
    }

    func deleteFolder(id: String) {
        folders.removeAll { $0.id == id }
        membership.removeValue(forKey: id)
        save()
    }

    func addSkeet(_ skeetID: String, to folderID: String) {
        var ids = membership[folderID] ?? []
        if !ids.contains(skeetID) {
            ids.insert(skeetID, at: 0)
        }
        membership[folderID] = ids
        save()
    }

    func removeSkeet(_ skeetID: String, from folderID: String) {
        membership[folderID] = (membership[folderID] ?? []).filter { $0 != skeetID }
        save()
    }

    func skeetIDs(in folderID: String) -> [String] {
        membership[folderID] ?? []
    }
}
