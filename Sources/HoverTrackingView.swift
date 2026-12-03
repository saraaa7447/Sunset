import AppKit
import SwiftUI

/// Reports pointer entry and exit, even when the window opens under a
/// stationary pointer.
struct HoverTrackingView: NSViewRepresentable {
    var onChange: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingNSView {
        let view = TrackingNSView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: TrackingNSView, context: Context) {
        nsView.onChange = onChange
    }
}

final class TrackingNSView: NSView {
    var onChange: ((Bool) -> Void)?

    private var lastInside: Bool?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()

        if let trackingArea {
            removeTrackingArea(trackingArea)
        }

        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
        refreshHoverState()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshHoverState()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func mouseEntered(with event: NSEvent) {
        setInside(true)
    }

    override func mouseExited(with event: NSEvent) {
        setInside(false)
    }

    func refreshHoverState() {
        guard let window else {
            setInside(false)
            return
        }

        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setInside(bounds.contains(point))
    }

    private func setInside(_ inside: Bool) {
        guard lastInside != inside else { return }
        lastInside = inside
        onChange?(inside)
    }
}
