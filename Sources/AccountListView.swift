import SwiftUI

/// Reusable window for Bluesky account lists: server mutes, server blocks and
/// list members. A skeet's likes, reskeets and quotes live in SkeetActivityView.
struct AccountListView: View {
    let title: String
    @ObservedObject var state: AccountListState
    let onRemove: ((Account) -> Void)?
    let onLoadMore: () async -> Void

    @State private var query = ""

    private var filtered: [Account] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !term.isEmpty else { return state.accounts }
        return state.accounts.filter { account in
            account.handle.lowercased().contains(term)
                || account.name.lowercased().contains(term)
        }
    }

    private var removeLabel: String {
        if title.localizedCaseInsensitiveContains("Muted") {
            return "Unmute"
        }
        if title.localizedCaseInsensitiveContains("Blocked") {
            return "Unblock"
        }
        return "Remove"
    }

    var body: some View {
        VStack(spacing: 0) {
            if state.isLoadingInitial {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading accounts…")
                        .font(Theme.inter(13))
                        .foregroundColor(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = state.errorMessage {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 28))
                        .foregroundColor(Theme.textSecondary)
                    Text(error)
                        .font(Theme.inter(13))
                        .foregroundColor(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 24)
            } else if state.accounts.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "person.2")
                        .font(.system(size: 28))
                        .foregroundColor(Theme.textSecondary)
                    Text("No accounts to show")
                        .font(Theme.inter(13))
                        .foregroundColor(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TextField("Filter accounts", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .font(Theme.inter(12))
                    .padding(.horizontal, 16)
                    .padding(.top, 10)

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered) { account in
                            VStack(alignment: .leading, spacing: 4) {
                                AccountRow(account: account)

                                if let onRemove {
                                    HStack {
                                        Spacer()
                                        Button(removeLabel) {
                                            onRemove(account)
                                        }
                                        .buttonStyle(.plain)
                                        .font(Theme.inter(11, weight: .semibold))
                                        .foregroundColor(Theme.accent)
                                        .padding(.trailing, 16)
                                        .padding(.bottom, 8)
                                    }
                                }
                            }

                            Rectangle()
                                .fill(Theme.chromeSeparator)
                                .frame(height: 1)
                        }

                        if state.canLoadMore {
                            LoadMoreRow(isLoading: state.isLoadingMore) {
                                await onLoadMore()
                            }
                        }

                        if let error = state.errorMessage {
                            Text(error)
                                .font(Theme.inter(11))
                                .foregroundColor(.red)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                        }
                    }
                    .padding(.top, 8)
                }
            }
        }
        .background(Theme.contentBackground)
    }
}
