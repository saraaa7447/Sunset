import AppKit
import SwiftUI

/// About metadata shared by the About window and the Settings pane so they
/// stay in sync.
enum AboutInfo {
    static let appName: String =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Sunset"

    static let tagline = "A native Bluesky client for macOS."
    static let creator = "Created by SaraPPC"
    static let donationNote =
        "Donations are appreciated so I can continue to maintain and work on this."
    static let websiteURL = URL(string: "https://sarascafe.lenowo.org")!
    static let donateURL = URL(string: "https://ko-fi.com/saraaa7447")!

    static var versionText: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        switch (short, build) {
        case let (short?, build?) where !short.isEmpty && !build.isEmpty && short != build:
            return "Version \(short) (\(build))"
        case let (short?, _) where !short.isEmpty:
            return "Version \(short)"
        case let (_, build?) where !build.isEmpty:
            return "Version \(build)"
        default:
            return "Version 0.2.0"
        }
    }
}

struct AboutWindowView: View {
    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 96, height: 96)

            VStack(spacing: 4) {
                Text(AboutInfo.appName)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(Theme.textPrimary)

                Text(AboutInfo.versionText)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textSecondary)

                Text(AboutInfo.tagline)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: 10) {
                Text(AboutInfo.creator)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.center)

                HStack(spacing: 12) {
                    Button("Website") {
                        NSWorkspace.shared.open(AboutInfo.websiteURL)
                    }

                    Button("Donate") {
                        NSWorkspace.shared.open(AboutInfo.donateURL)
                    }
                }

                Text(AboutInfo.donationNote)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 300)
            }
            .padding(.top, 4)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 28)
        .frame(width: 340)
        .frame(maxHeight: .infinity, alignment: .center)
        .background(Theme.contentBackground)
    }
}
