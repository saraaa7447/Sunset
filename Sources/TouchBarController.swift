import AppKit
import SwiftUI

extension NSTouchBarItem.Identifier {
    static let sunsetNewSkeet = NSTouchBarItem.Identifier("app.sunset.touchbar.newSkeet")
}

/// The app-wide Touch Bar. It is set on `NSApp`, the end of the responder
/// chain, so it shows whenever nothing with focus supplies its own bar. Views
/// that do (such as the composer's text view) include `.otherItemsProxy`, so
/// these items stay visible next to theirs.
@MainActor
final class TouchBarController: NSObject, NSTouchBarDelegate {
    private let onNewSkeet: () -> Void

    init(onNewSkeet: @escaping () -> Void) {
        self.onNewSkeet = onNewSkeet
    }

    func makeTouchBar() -> NSTouchBar {
        let touchBar = NSTouchBar()
        touchBar.delegate = self
        touchBar.defaultItemIdentifiers = [.sunsetNewSkeet]
        return touchBar
    }

    func touchBar(
        _ touchBar: NSTouchBar,
        makeItemForIdentifier identifier: NSTouchBarItem.Identifier
    ) -> NSTouchBarItem? {
        switch identifier {
        case .sunsetNewSkeet:
            let item = NSButtonTouchBarItem(
                identifier: identifier,
                title: "New Skeet",
                image: NSImage(
                    systemSymbolName: "square.and.pencil",
                    accessibilityDescription: "New Skeet"
                ) ?? NSImage(),
                target: self,
                action: #selector(newSkeet(_:))
            )
            item.bezelColor = NSColor(Theme.accent)
            item.customizationLabel = "New Skeet"
            return item
        default:
            return nil
        }
    }

    @objc private func newSkeet(_ sender: Any?) {
        onNewSkeet()
    }
}
