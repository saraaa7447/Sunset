import Foundation

/// Stops short-lived destinations from starting network work. Each navigation
/// bumps a generation and old loads are dropped when it changes.
@MainActor
final class NavigationLoadGate {
    private(set) var generation = 0
    private var lastNavigationAt = Date.distantPast

    /// Long enough to merge a burst of sidebar clicks, short enough that a
    /// deliberate tab switch still feels immediate.
    private let settleDelay: UInt64 = 200_000_000

    init() {}

    func beginNavigation() {
        generation &+= 1
        lastNavigationAt = Date()
    }

    /// Background refresh waits until the user stops navigating so it cannot
    /// queue work ahead of the screen they just picked.
    func hasBeenStable(for interval: TimeInterval) -> Bool {
        Date().timeIntervalSince(lastNavigationAt) >= interval
    }

    /// Returns the generation this load belongs to, or nil when it was cancelled
    /// or another navigation happened first.
    func waitForSettled() async -> Int? {
        let start = generation
        do {
            try await Task.sleep(nanoseconds: settleDelay)
        } catch {
            return nil
        }
        guard !Task.isCancelled, start == generation else { return nil }
        return start
    }

    func isCurrent(_ token: Int) -> Bool {
        token == generation
    }
}
