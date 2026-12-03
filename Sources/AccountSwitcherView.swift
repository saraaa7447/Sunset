import SwiftUI

struct AccountSwitcherView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @EnvironmentObject private var windows: WindowCoordinator

    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Accounts")
                .font(Theme.inter(12, weight: .semibold))
                .foregroundColor(Theme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 6)

            ForEach(store.accounts) { account in
                accountRow(account)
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
    }

    private func accountRow(_ account: Account) -> some View {
        let isCurrent = account.id == store.currentAccount.id

        return HStack(spacing: 10) {
            Button {
                guard !isCurrent else { return }
                store.selectAccount(account)
                model.showToast("Switched to @\(account.handle)")
                onClose()
            } label: {
                HStack(spacing: 10) {
                    AvatarView(account: account, size: 36)

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(account.name)
                                .font(Theme.inter(13, weight: .bold))
                                .shinigamiEyesNameColor(for: account.handle)
                                .lineLimit(1)

                            if account.isVerified {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.accent)
                            }
                        }

                        Text("@\(account.handle)")
                            .font(Theme.inter(11))
                            .foregroundColor(Theme.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button("Log out") {
                logout(account)
            }
            .controlSize(.small)

            if isCurrent {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Theme.accent)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isCurrent ? Theme.accent.opacity(0.12) : Color.clear)
        )
    }

    private func logout(_ account: Account) {
        if account.id == store.currentAccount.id {
            onClose()
            live.logout()
        } else {
            model.showToast("Only the active account can be logged out")
        }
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
}
