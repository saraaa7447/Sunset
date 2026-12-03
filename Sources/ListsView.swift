import SwiftUI

struct ListsView: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @State private var isWaitingForNavigation = false
    @State private var visibleItemID: String?
    @State private var restoredItemID: String?
    @State private var scrollSaveTask: Task<Void, Never>?
    @State private var showCreateList = false
    @State private var newListName = ""
    @State private var newListDescription = ""
    @State private var newListPurpose = "curatelist"

    private var scrollContextKey: String {
        "\(store.currentAccount.id)|lists"
    }

    private var isActiveDestination: Bool {
        guard model.selectedSkeet == nil,
              model.selectedProfile == nil,
              model.selectedListName == nil else {
            return false
        }
        return model.selectedPanel == .lists
    }

    private func refreshIfBecameActive() {
        guard isActiveDestination, !store.lists.isEmpty else { return }
        Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(80))
            } catch {
                return
            }
            guard isActiveDestination else { return }
            await live.refreshActiveContentIfNeeded(model: model)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()

                if live.isLoadingLists {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                }

                Button {
                    newListName = ""
                    newListDescription = ""
                    newListPurpose = "curatelist"
                    showCreateList = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.accent)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(Theme.accent.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .help("Create list")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            ScrollView {
                LazyVStack(spacing: 0) {
                    if store.lists.isEmpty {
                        emptyState
                    } else {
                        ForEach(store.lists) { list in
                            ListRow(list: list)
                                .id(list.id)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    // TimelineView owns the list load so rapid
                                    // clicks cannot queue a stale list request.
                                    model.openList(list)
                                }
                                .contextMenu {
                                    Button("View Members") {
                                        Task { await live.showListMembers(list) }
                                    }
                                    if list.isOwner {
                                        Divider()
                                        Button("Delete List", role: .destructive) {
                                            Task { await live.deleteList(list, model: model) }
                                        }
                                    }
                                }

                            Rectangle()
                                .fill(Theme.chromeSeparator)
                                .frame(height: 1)
                                .padding(.leading, 64)
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.bottom, 24)
            }
            .scrollPosition(id: $visibleItemID, anchor: .top)
            .onChange(of: visibleItemID) { _, newValue in
                scheduleScrollSave(newValue)
            }
            .onChange(of: store.lists.count) { _, _ in
                restoreScrollIfPossible()
            }
            .onChange(of: restoredItemID) { _, _ in
                restoreScrollIfPossible()
            }
            .onDisappear {
                scrollSaveTask?.cancel()
                saveScrollPosition(visibleItemID)
            }
        }
        .background(Theme.contentBackground)
        .sheet(isPresented: $showCreateList) {
            VStack(alignment: .leading, spacing: 12) {
                Text("New list")
                    .font(Theme.inter(16, weight: .bold))
                    .foregroundColor(Theme.textPrimary)

                TextField("Name", text: $newListName)
                    .textFieldStyle(.roundedBorder)
                TextField("Description", text: $newListDescription)
                    .textFieldStyle(.roundedBorder)

                Picker("Type", selection: $newListPurpose) {
                    Text("User list").tag("curatelist")
                    Text("Moderation list").tag("modlist")
                }
                .pickerStyle(.segmented)

                HStack {
                    Spacer()
                    Button("Cancel") { showCreateList = false }
                    Button("Create") {
                        let name = newListName
                        let description = newListDescription
                        let purpose = newListPurpose
                        showCreateList = false
                        Task { await live.createList(name: name, description: description, purpose: purpose, model: model) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(newListName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 380)
            .background(Theme.contentBackground)
        }
        .task(id: scrollContextKey) {
            loadScrollPosition()
            if store.lists.isEmpty {
                isWaitingForNavigation = true
                defer { isWaitingForNavigation = false }
                guard let token = await model.navigationGate.waitForSettled() else {
                    return
                }
                guard model.navigationGate.isCurrent(token),
                      store.lists.isEmpty else {
                    return
                }
                await live.loadLists()
            } else if live.shouldRefresh(feed: "lists") {
                guard let token = await model.navigationGate.waitForSettled() else {
                    return
                }
                guard model.navigationGate.isCurrent(token) else { return }
                await live.refreshActiveContentIfNeeded(model: model)
            }
        }
        .onChange(of: model.selectedSkeet?.id) { _, _ in
            refreshIfBecameActive()
        }
        .onChange(of: model.selectedPanel) { _, _ in
            refreshIfBecameActive()
        }
        .onChange(of: model.selectedListName) { _, _ in
            refreshIfBecameActive()
        }
    }

    private func loadScrollPosition() {
        scrollSaveTask?.cancel()
        restoredItemID = nil
        visibleItemID = nil
        guard let saved = ScrollPositionStore.lastVisible(
            accountID: store.currentAccount.id,
            scope: model.scrollScope,
            feed: "lists"
        ) else {
            return
        }
        restoredItemID = saved
        restoreScrollIfPossible()
    }

    private func restoreScrollIfPossible() {
        guard visibleItemID == nil,
              let restoredItemID,
              store.lists.contains(where: { $0.id == restoredItemID }) else {
            return
        }
        visibleItemID = restoredItemID
        self.restoredItemID = nil
    }

    private func scheduleScrollSave(_ itemID: String?) {
        guard let itemID else { return }
        scrollSaveTask?.cancel()
        scrollSaveTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 900_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            ScrollPositionStore.setLastVisible(
                accountID: store.currentAccount.id,
                scope: model.scrollScope,
                feed: "lists",
                itemID: itemID
            )
        }
    }

    private func saveScrollPosition(_ itemID: String?) {
        guard let itemID else { return }
        ScrollPositionStore.setLastVisible(
            accountID: store.currentAccount.id,
            scope: model.scrollScope,
            feed: "lists",
            itemID: itemID
        )
    }

    private var emptyState: some View {
        Group {
            if live.isLoadingLists || isWaitingForNavigation {
                FeedLoadingState(title: "Loading lists…")
            } else {
                FeedEmptyState(
                    symbol: "list.bullet",
                    title: "No lists yet",
                    message: "Lists you create or follow on Bluesky will appear here."
                )
            }
        }
    }
}

private struct ListRow: View {
    let list: SunsetList
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Theme.accent.opacity(0.12))
                    .frame(width: 42, height: 42)
                Image(systemName: list.icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundColor(Theme.accent)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(list.name)
                    .font(Theme.inter(15, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                Text(list.description)
                    .font(Theme.inter(13))
                    .foregroundColor(Theme.textSecondary)
                    .lineLimit(1)
                Text("\(list.memberCount) members")
                    .font(Theme.inter(12))
                    .foregroundColor(Theme.textSecondary)
            }

            Spacer(minLength: 0)

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.textSecondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .rowHoverBackground(isHovered)
        .onHover { isHovered = $0 }
    }
}
