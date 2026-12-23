import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
enum MediaDownload {
    static func menuTitle(for media: Media) -> String {
        switch media.kind {
        case .photo: return "Save Photo…"
        case .gif: return "Save GIF as Video…"
        case .video: return "Save Video…"
        }
    }

    static func save(_ media: Media) {
        guard let source = media.playbackURL ?? media.fullsizeURL else {
            presentError(message: "This media does not have a downloadable URL.")
            return
        }

        // Defer panel presentation so SwiftUI context menus have dismissed.
        DispatchQueue.main.async {
            let panel = NSSavePanel()
            panel.title = "Save Media"
            panel.canCreateDirectories = true
            panel.isExtensionHidden = false
            panel.nameFieldStringValue = suggestedFilename(for: media, source: source)

            if let type = contentType(for: media, source: source) {
                panel.allowedContentTypes = [type]
            }

            guard panel.runModal() == .OK, let destination = panel.url else { return }
            Task { @MainActor in
                do {
                    try await download(source, to: destination)
                    NSWorkspace.shared.activateFileViewerSelecting([destination])
                } catch {
                    presentError(
                        message: error.localizedDescription,
                        informativeText: "Sunset could not save this media."
                    )
                }
            }
        }
    }

    static func copyPhoto(_ media: Media) {
        guard media.kind == .photo, let source = media.fullsizeURL ?? media.playbackURL else { return }
        Task { @MainActor in
            do {
                let (data, response) = try await URLSession.shared.data(from: source)
                if let http = response as? HTTPURLResponse,
                   !(200..<300).contains(http.statusCode) {
                    throw MediaDownloadError.httpStatus(http.statusCode)
                }
                guard let image = NSImage(data: data) else {
                    presentError(message: "Could not decode image.")
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([image])
            } catch {
                presentError(
                    message: error.localizedDescription,
                    informativeText: "Sunset could not copy this photo."
                )
            }
        }
    }

    private static func download(_ source: URL, to destination: URL) async throws {
        let (temporaryURL, response) = try await URLSession.shared.download(from: source)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw MediaDownloadError.httpStatus(http.statusCode)
        }

        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: temporaryURL, to: destination)
    }

    private static func suggestedFilename(for media: Media, source: URL) -> String {
        let fileExtension = fileExtension(for: media, source: source)
        let identifier = media.mediaID
            ?? source.deletingPathExtension().lastPathComponent
        let safeIdentifier = identifier
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return "sunset-\(safeIdentifier).\(fileExtension)"
    }

    private static func contentType(for media: Media, source: URL) -> UTType? {
        if media.kind != .photo {
            return .mpeg4Movie
        }
        return UTType(filenameExtension: fileExtension(for: media, source: source))
            ?? .jpeg
    }

    private static func fileExtension(for media: Media, source: URL) -> String {
        guard media.kind == .photo else { return "mp4" }

        let pathExtension = source.pathExtension.lowercased()
        if !pathExtension.isEmpty, pathExtension.count <= 5 {
            return pathExtension == "jpeg" ? "jpg" : pathExtension
        }

        let format = URLComponents(
            url: source,
            resolvingAgainstBaseURL: false
        )?
        .queryItems?
        .first(where: { $0.name == "format" })?
        .value?
        .lowercased()

        if let format, ["jpg", "jpeg", "png", "webp"].contains(format) {
            return format == "jpeg" ? "jpg" : format
        }
        return "jpg"
    }

    private static func presentError(
        message: String,
        informativeText: String? = nil
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Could not save media"
        alert.informativeText = informativeText ?? message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

private enum MediaDownloadError: LocalizedError {
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .httpStatus(let status):
            return "Bluesky returned HTTP \(status)."
        }
    }
}
