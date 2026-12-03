import SwiftUI

struct UserListsView: View {
    let account: Account

    @EnvironmentObject private var live: LiveDataController
    @EnvironmentObject private var model: AppModel

    @State private var lists: [SunsetList] = []
    @State private var isLoading = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Lists")
                    .font(Theme.inter(18, weight: .bold))
                    .foregroundColor(Theme.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if lists.isEmpty {
                Text("@\(account.handle.lowercased()) isn't on any public lists")
                    .font(Theme.inter(14))
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(lists) { list in
                            Button {
                                model.openList(list)
                            } label: {
                                listRow(list)
                            }
                            .buttonStyle(.plain)
                            Rectangle()
                                .fill(Theme.chromeSeparator)
                                .frame(height: 1)
                                .padding(.leading, 16)
                        }
                    }
                }
            }
        }
        .background(Theme.contentBackground)
        .task {
            lists = await live.fetchUserLists(did: account.id, handle: account.handle)
            isLoading = false
        }
    }

    @ViewBuilder
    private func listRow(_ list: SunsetList) -> some View {
        HStack(spacing: 12) {
            Image(systemName: list.isModerationList ? "shield.lefthalf.filled" : "list.bullet.rectangle")
                .font(.system(size: 18))
                .foregroundColor(Theme.accent)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(list.name)
                    .font(Theme.inter(14, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)
                Text(list.purposeLabel)
                    .font(Theme.inter(11))
                    .foregroundColor(Theme.textSecondary)
                if !list.description.isEmpty {
                    Text(list.description)
                        .font(Theme.inter(12))
                        .foregroundColor(Theme.textSecondary)
                        .lineLimit(2)
                }
                Text("\(list.memberCount) members")
                    .font(Theme.inter(11))
                    .foregroundColor(Theme.textSecondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.textSecondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }
}

struct AddToListView: View {
    let account: Account

    @EnvironmentObject private var live: LiveDataController
    @EnvironmentObject private var model: AppModel

    @State private var lists: [SunsetList] = []
    @State private var working: Set<String> = []
    @State private var isLoading = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Add/remove from Lists")
                    .font(Theme.inter(18, weight: .bold))
                    .foregroundColor(Theme.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if lists.isEmpty {
                Text("You don't own any lists yet. Create one from the Lists panel.")
                    .font(Theme.inter(14))
                    .foregroundColor(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(lists) { list in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(list.name)
                                        .font(Theme.inter(14, weight: .semibold))
                                        .foregroundColor(Theme.textPrimary)
                                        .lineLimit(1)
                                    Text(list.purposeLabel)
                                        .font(Theme.inter(11))
                                        .foregroundColor(Theme.textSecondary)
                                    if list.isMember {
                                        Text("Member")
                                            .font(Theme.inter(11, weight: .semibold))
                                            .foregroundColor(Theme.reskeetColor)
                                    }
                                }
                                Spacer(minLength: 0)
                                if working.contains(list.id) {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Button("Add") {
                                        change(list, adding: true)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    Button("Remove") {
                                        change(list, adding: false)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            Rectangle()
                                .fill(Theme.chromeSeparator)
                                .frame(height: 1)
                                .padding(.leading, 16)
                        }
                    }
                }
            }
        }
        .background(Theme.contentBackground)
        .task {
            lists = await live.loadEditableLists(for: account, model: model)
            isLoading = false
        }
    }

    private func change(_ list: SunsetList, adding: Bool) {
        working.insert(list.id)
        Task {
            if adding {
                await live.addAccount(account, to: list, model: model)
            } else {
                await live.removeAccount(account, from: list, model: model)
            }
            working.remove(list.id)
        }
    }
}
