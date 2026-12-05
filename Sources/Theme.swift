import AppKit
import CoreText
import SwiftUI

enum FontLoader {
    static func registerFonts() {
        guard let resourceURL = Bundle.main.resourceURL else { return }
        let fontsURL = resourceURL.appendingPathComponent("Inter", isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: fontsURL,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in urls where url.pathExtension.lowercased() == "otf" {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }
}

enum ThemeColor: String, CaseIterable, Identifiable, Hashable {
    case blue
    case yellow
    case pink
    case purple
    case orange
    case green

    var id: String { rawValue }

    var title: String {
        switch self {
        case .blue: return "Blue"
        case .yellow: return "Yellow"
        case .pink: return "Pink"
        case .purple: return "Purple"
        case .orange: return "Orange"
        case .green: return "Green"
        }
    }

    var color: Color {
        switch self {
        case .blue: return Color(hex: 0x0085FF)
        case .yellow: return Color(hex: 0xFFD400)
        case .pink: return Color(hex: 0xF91880)
        case .purple: return Color(hex: 0x7856FF)
        case .orange: return Color(hex: 0xFF7A00)
        case .green: return Color(hex: 0x10B981)
        }
    }
}

final class ThemeColorStore: ObservableObject {
    static let shared = ThemeColorStore()

    private static let key = "Sunset.themeColor"

    @Published var selected: ThemeColor {
        didSet {
            UserDefaults.standard.set(selected.rawValue, forKey: Self.key)
        }
    }

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.key)
        selected = ThemeColor(rawValue: saved ?? "") ?? .blue
    }
}

/// Recreates a window's content when the accent color changes so open windows
/// stay in sync with the Settings selection.
struct ThemeRefresh<Content: View>: View {
    @ObservedObject private var colors = ThemeColorStore.shared
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content.id(colors.selected)
    }
}

enum Theme {
    static var accent: Color { ThemeColorStore.shared.selected.color }
    static var accentForeground: Color {
        ThemeColorStore.shared.selected == .yellow ? .black : .white
    }
    static let likeColor = Color(hex: 0xF91880)
    static let reskeetColor = Color(hex: 0x10B981)
    static var bookmarkColor: Color { accent }

    /// The title bar is transparent and content extends under it. Every column
    /// adds this inset so the traffic lights and title stay clear.
    static let titleBarHeight: CGFloat = 32

    static let sidebarCompactWidth: CGFloat = 72
    static let sidebarDefaultWidth: CGFloat = 236
    static let sidebarMinExpandedWidth: CGFloat = 204
    static let sidebarMaxWidth: CGFloat = 268
    static let minimumDetailWidth: CGFloat = 420

    static let chromeSeparator = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(hex: isDark ? 0x26282C : 0xE2E4E8)
    })

    static let surfaceBorder = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor.white.withAlphaComponent(0.10)
            : NSColor.black.withAlphaComponent(0.08)
    })

    static let contentBackgroundNSColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(hex: isDark ? 0x141518 : 0xFFFFFF)
    }

    static let contentBackground = Color(nsColor: contentBackgroundNSColor)

    static let sidebarDarkOverlay = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark ? NSColor(hex: 0x0C0D10).withAlphaComponent(0.45) : .clear
    })

    static let textPrimary = Color(nsColor: .labelColor)
    static let textSecondary = Color(nsColor: .secondaryLabelColor)

    static func inter(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .custom(interFontName(weight), size: size)
    }

    private static func interFontName(_ weight: Font.Weight) -> String {
        if weight == .ultraLight { return "Inter-Thin" }
        if weight == .thin { return "Inter-ExtraLight" }
        if weight == .light { return "Inter-Light" }
        if weight == .medium { return "Inter-Medium" }
        if weight == .semibold { return "Inter-SemiBold" }
        if weight == .bold { return "Inter-Bold" }
        if weight == .heavy { return "Inter-ExtraBold" }
        if weight == .black { return "Inter-Black" }
        return "Inter-Regular"
    }
}

extension View {
    /// Standard pointer-hover tint shared by timeline and list rows.
    func rowHoverBackground(_ isHovered: Bool, opacity: Double = 0.03) -> some View {
        background(isHovered ? Theme.textPrimary.opacity(opacity) : Color.clear)
    }
}
