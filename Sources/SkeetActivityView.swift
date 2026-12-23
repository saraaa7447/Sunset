import SwiftUI

/// Bluesky activity window for a skeet: who reskeeted, liked and quoted it.
struct SkeetActivityView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case reskeets
        case quotes
        case likes

        var id: String { rawValue }

        var title: String {
            switch self {
            case .reskeets: return "Reskeets"
            case .quotes: return "Quotes"
            case .likes: return "Likes"
            }
        }
    }

    let skeetID: String

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @ObservedObject private var reskeetsState: AccountListState
    @ObservedObject private var quotesState: AccountListState
    @ObservedObject private var likesState: AccountListState
    @State private var tab: Tab = .reskeets

    init(skeetID: String, live: LiveDataController) {
        self.skeetID = skeetID
        _reskeetsState = ObservedObject(
            wrappedValue: live.accountListState(for: .skeetReskeets(skeetID))
        )
        _quotesState = ObservedObject(
            wrappedValue: live.accountListState(for: .skeetQuotes(skeetID))
        )
        _likesState = ObservedObject(
            wrappedValue: live.accountListState(for: .skeetLikes(skeetID))
        )
    }

    private var currentState: AccountListState {
        switch tab {
        case .reskeets: return reskeetsState
        case .quotes: return quotesState
        case .likes: return likesState
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(Tab.allCases) { item in
                    Button {
                        tab = item
                    } label: {
                        VStack(spacing: 0) {
                            Text(item.title)
                                .font(Theme.inter(
                                    13,
                                    weight: tab == item ? .semibold : .regular
                                ))
                                .foregroundColor(
                                    tab == item ? Theme.textPrimary : Theme.textSecondary
                                )
                                .frame(maxWidth: .infinity)
                                .frame(height: 34)

                            Rectangle()
                                .fill(tab == item ? Theme.accent : .clear)
                                .frame(height: 2)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            content
        }
        .background(Theme.contentBackground)
        .task(id: "\(skeetID)-\(tab.rawValue)") {
            guard currentState.accounts.isEmpty else { return }
            guard live.isConnected else {
                currentState.fail("Not connected to Bluesky")
                return
            }
            _ = await live.loadAccountList(currentState.source)
        }
    }

    @ViewBuilder
    private var content: some View {
        let state = currentState
        if state.isLoadingInitial {
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading \(tab.title.lowercased())…")
                    .font(Theme.inter(13))
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = state.errorMessage {
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 26))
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
                Text("No \(tab.title.lowercased()) yet")
                    .font(Theme.inter(13))
                    .foregroundColor(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(state.accounts) { account in
                        AccountRow(account: account)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                model.openProfile(account)
                            }

                        Rectangle()
                            .fill(Theme.chromeSeparator)
                            .frame(height: 1)
                            .padding(.leading, 72)
                    }

                    if state.canLoadMore {
                        LoadMoreRow(isLoading: state.isLoadingMore) {
                            await live.loadMoreAccounts(for: state.source)
                        }
                    }
                }
                .padding(.bottom, 24)
            }
        }
    }
}
