import Foundation

/// UserDefaults keys shared by more than one file. Single-store keys stay
/// private to that store.
enum DefaultsKey {
    static let showSidebar = "Sunset.showSidebar"
    static let moderationMode = "Sunset.moderationMode"
}
