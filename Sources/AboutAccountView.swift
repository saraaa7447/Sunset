import SwiftUI

/// The "About this account" page. Facts come from ATProto and, when available,
/// the account's public PLC history.
struct AboutAccountView: View {
    let account: Account

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @ObservedObject private var shinigamiEyes = ShinigamiEyesStore.shared

    private var key: String {
        account.handle
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private var current: Account {
        account
    }

    private var details: AccountDetails? {
        live.accountDetails[key]
    }

    private var loadError: String? {
        live.accountDetailsErrors[key]
    }

    private var nameColor: Color {
        let url = ShinigamiEyesStore.blueskyProfileURLString(forHandle: current.handle)
        return (url.flatMap { shinigamiEyes.label(forBlueskyProfileURL: $0) }
            ?? shinigamiEyes.label(forHandle: current.handle))?.color ?? Theme.textPrimary
    }

    var body: some View {
        VStack(spacing: 0) {
            BackButtonRow { model.goBack() }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    header

                    if details == nil, loadError == nil {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Loading account details…")
                                .font(Theme.inter(13))
                                .foregroundColor(Theme.textSecondary)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 24)
                    } else if let loadError, details == nil {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(loadError)
                                .font(Theme.inter(13))
                            Button("Try again") {
                                Task { await live.loadAccountDetails(account, force: true) }
                            }
                            .buttonStyle(.plain)
                            .font(Theme.inter(13, weight: .semibold))
                            .foregroundColor(Theme.accent)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 24)
                    } else if let details {
                        detailsContent(details)
                    }
                }
            }
        }
        .background(Theme.contentBackground)
        .task(id: key) {
            await live.loadAccountDetails(account)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                AvatarView(account: current, size: 50)

                VStack(alignment: .leading, spacing: 2) {
                    Text(current.name)
                        .font(Theme.inter(19, weight: .bold))
                        .foregroundColor(nameColor)
                        .shinigamiEyesMarkContextMenu(
                            for: current,
                            enabled: details?.isSelf == false
                        )
                    Text("@\(current.handle)")
                        .font(Theme.inter(13))
                        .foregroundColor(Theme.textSecondary)
                }

                Spacer()
            }

            Text("Details come from Bluesky and public PLC history. List and block information is on the Followers/Following tabs.")
                .font(Theme.inter(11))
                .foregroundColor(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }

    @ViewBuilder
    private func detailsContent(_ details: AccountDetails) -> some View {
        detailRow("Joined", value: joinedValue(details.joinedAt))

        if !details.lastActiveAt.isEmpty {
            Divider().padding(.horizontal, 20)
            detailRow("Last active", value: joinedValue(details.lastActiveAt))
        }

        Divider().padding(.horizontal, 20)

        detailRow(
            "Past usernames",
            value: historyText(details.handleHistory, empty: "No past usernames published.")
        )

        Divider().padding(.horizontal, 20)

        detailRow(
            "Server history (PDS)",
            value: historyText(details.pdsHistory, empty: "No PDS history available.")
        )

        if !details.currentPDS.isEmpty {
            Divider().padding(.horizontal, 20)
            detailRow("Current PDS", value: details.currentPDS)
        }

        Divider().padding(.horizontal, 20)

        detailRow("Labels", value: labelsText(details))

        if !details.historyAvailable && !details.historyError.isEmpty {
            Divider().padding(.horizontal, 20)
            detailRow("Identity history", value: details.historyError)
        }

        Spacer(minLength: 24)
    }

    private func detailRow(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(Theme.inter(11, weight: .semibold))
                .foregroundColor(Theme.textSecondary)
            Text(value)
                .font(Theme.inter(13))
                .foregroundColor(Theme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func joinedValue(_ value: String) -> String {
        let formatted = formattedJoinedDate(value, includeTime: true)
        return formatted.isEmpty ? (value.isEmpty ? "Not available" : value) : formatted
    }

    private func historyText(_ entries: [AccountHistoryEntry], empty: String) -> String {
        guard !entries.isEmpty else { return empty }
        return entries.reversed().compactMap { entry in
            let date = formattedJoinedDate(entry.at, includeTime: true)
            return date.isEmpty ? entry.value : "\(entry.value) — \(date)"
        }
        .joined(separator: "\n")
    }

    private func labelsText(_ details: AccountDetails) -> String {
        guard !details.labels.isEmpty else { return "No labels" }
        return details.labels.map { label in
            let source = label.source.isEmpty ? "Bluesky" : shortDID(label.source)
            return label.value.isEmpty ? source : "\(label.value) (\(source))"
        }
        .joined(separator: ", ")
    }

    private func shortDID(_ did: String) -> String {
        guard did.hasPrefix("did:"), did.count > 18 else { return did }
        return String(did.prefix(18)) + "…"
    }
}
