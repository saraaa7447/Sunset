import AppKit

/// Animates a finished composer window away with a Mail-style fly-off and sound.
@MainActor
enum ComposeSwoosh {
    private static let travelDuration: TimeInterval = 0.30
    private static var activeSound: NSSound?

    static func animateAndClose(
        window: NSWindow,
        close: @escaping () -> Void
    ) {
        let frame = window.frame
        let screen = window.screen ?? NSScreen.main
        let snapshot = snapshot(of: window)

        close()

        if let snapshot {
            present(
                snapshot: snapshot,
                from: frame,
                on: screen
            )
        }
        playSound()
    }

    static func playSound() {
        let soundURLs = [
            Bundle.main.url(forResource: "Swoosh", withExtension: "aiff"),
            Bundle.main.url(forResource: "Swoosh", withExtension: "caf"),
            Bundle.main.url(forResource: "Swoosh", withExtension: "wav"),
            Bundle.main.url(forResource: "Swoosh", withExtension: "mp3"),
            URL(fileURLWithPath: "/System/Applications/Mail.app/Contents/Resources/Mail Sent.aiff")
        ]

        for case let url? in soundURLs {
            guard let sound = NSSound(contentsOf: url, byReference: true) else {
                continue
            }
            activeSound = sound
            sound.volume = 0.55
            sound.play()
            return
        }
    }

    private static func snapshot(of window: NSWindow) -> NSImage? {
        guard let view = window.contentView else { return nil }
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0,
              let representation = view.bitmapImageRepForCachingDisplay(in: bounds) else {
            return nil
        }

        view.cacheDisplay(in: bounds, to: representation)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(representation)
        return image
    }

    private static func present(
        snapshot: NSImage,
        from frame: NSRect,
        on screen: NSScreen?
    ) {
        let screenFrame = (screen ?? NSScreen.main)?.frame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // Fixed overlay covers the travel area so we animate a layer, not the window.
        let overlayFrame = NSRect(
            x: frame.origin.x,
            y: frame.origin.y,
            width: frame.width,
            height: max(frame.height, screenFrame.maxY - frame.origin.y)
        )
        let overlay = NSWindow(
            contentRect: overlayFrame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.hasShadow = false
        overlay.ignoresMouseEvents = true
        overlay.isReleasedWhenClosed = false
        overlay.level = .floating
        overlay.animationBehavior = .none
        overlay.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]

        let container = NSView(frame: NSRect(origin: .zero, size: overlayFrame.size))
        container.wantsLayer = true

        let imageFrame = NSRect(
            x: 0,
            y: 0,
            width: frame.width,
            height: frame.height
        )
        let imageView = NSImageView(frame: imageFrame)
        imageView.image = snapshot
        imageView.imageScaling = .scaleAxesIndependently
        imageView.wantsLayer = true
        imageView.layer?.contentsGravity = .resize
        container.addSubview(imageView)

        overlay.contentView = container
        overlay.orderFrontRegardless()

        let travel = screenFrame.maxY - frame.origin.y
        NSAnimationContext.runAnimationGroup { context in
            context.duration = travelDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            context.allowsImplicitAnimation = true
            imageView.animator().frame.origin.y = travel
            imageView.animator().alphaValue = 0.9
        } completionHandler: {
            overlay.orderOut(nil)
            overlay.close()
        }
    }
}
