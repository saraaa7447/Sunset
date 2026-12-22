import SwiftUI

struct AccountSwitcherView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @EnvironmentObject private var windows: WindowCoordinator
    @ObservedObject private var savedAccounts = SavedAccountsStore.shared

    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Accounts")
                .font(Theme.inter(12, weight: .semibold))
                .foregroundColor(Theme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 6)

            if savedAccounts.accounts.isEmpty {
                Text("No saved accounts yet.")
                    .font(Theme.inter(11))
                    .foregroundColor(Theme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
            } else {
                ForEach(savedAccounts.accounts) { account in
                    accountRow(account)
                }
            }

            Divider()
                .padding(.vertical, 6)

            actionRow("Add existing account", symbol: "plus.circle") {
                onClose()
                windows.openLoginWindow()
            }
        }
        .padding(8)
        .frame(width: 300)
        .onAppear {
            savedAccounts.hydrateAvatarsFromArchive()
        }
    }

    private func isCurrent(_ account: SavedAccount) -> Bool {
        account.handle.normalizedBlueskyHandle
            == store.currentAccount.handle.normalizedBlueskyHandle
    }

    private func accountRow(_ account: SavedAccount) -> some View {
        let current = isCurrent(account)

        return HStack(spacing: 10) {
            Button {
                guard !current, !live.isLoggingIn else { return }
                onClose()
                Task { @MainActor in
                    await live.login(savedAccount: account)
                    guard live.isAuthenticated else { return }
                    model.showToast("Switched to @\(account.handle)")
                }
            } label: {
                HStack(spacing: 10) {
                    savedAvatar(for: account)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(account.name)
                            .font(Theme.inter(13, weight: .bold))
                            .foregroundColor(Theme.textPrimary)
                            .lineLimit(1)

                        Text(subtitle(for: account))
                            .font(Theme.inter(11))
                            .foregroundColor(Theme.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)

                    if current {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(Theme.accent)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(AccountRowButtonStyle())
            .disabled(current || live.isLoggingIn)

            if current {
                Button("Log out") {
                    onClose()
                    Task { @MainActor in
                        await live.logout()
                    }
                }
                .controlSize(.small)
                .disabled(live.isLoggingIn)
                .padding(.trailing, 10)
            }
        }
    }

    private func subtitle(for account: SavedAccount) -> String {
        "@\(account.handle)"
    }

    private func actionRow(
        _ title: String,
        symbol: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)
                Text(title)
                    .font(Theme.inter(12, weight: .medium))
                Spacer(minLength: 0)
            }
            .foregroundColor(Theme.textPrimary)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func savedAvatar(for account: SavedAccount) -> some View {
        Group {
            if let url = account.avatarURL {
                CachedAsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image
                            .resizable()
                            .scaledToFill()
                    } else {
                        initialsAvatar(for: account)
                    }
                }
            } else {
                initialsAvatar(for: account)
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(Circle())
    }

    private func initialsAvatar(for account: SavedAccount) -> some View {
        ZStack {
            Circle()
                .fill(Theme.accent.opacity(0.18))

            Text(Account.initials(for: account.name))
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(Theme.accent)
        }
    }
}

private struct AccountRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(configuration.isPressed ? Theme.accent.opacity(0.12) : Color.clear)
            )
    }
}
