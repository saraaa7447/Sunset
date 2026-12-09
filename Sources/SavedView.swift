import SwiftUI

struct SavedView: View {
    private enum Tab: String, CaseIterable, Identifiable {
        case unsorted
        case folders

        var id: String { rawValue }
        var title: String {
            switch self {
            case .unsorted: return "Unsorted"
            case .folders: return "Folders"
            }
        }
    }

    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @ObservedObject private var folders = SavedFolderStore.shared

    @State private var selectedTab: Tab = .unsorted
    @State private var openFolderID: String?
    @State private var showNewFolderPrompt = false
    @State private var folderToRename: SavedFolder?
    @State private var newFolderName = ""

    var body: some View {
        VStack(spacing: 0) {
            if let openFolderID {
                folderTimeline(folderID: openFolderID)
            } else {
                tabBar
                Rectangle()
                    .fill(Theme.chromeSeparator)
                    .frame(height: 1)
                tabContent
            }
        }
        .background(Theme.contentBackground)
        .task {
            await live.loadBookmarks(showLoading: store.bookmarks().isEmpty)
        }
        .alert("New Folder", isPresented: $showNewFolderPrompt) {
            TextField("Folder name", text: $newFolderName)
            Button("Create") {
                folders.createFolder(name: newFolderName)
                newFolderName = ""
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert(
            "Rename Folder",
            isPresented: Binding(
                get: { folderToRename != nil },
                set: { if !$0 { folderToRename = nil } }
            )
        ) {
            TextField("Folder name", text: $newFolderName)
            Button("Save") {
                if let folderToRename {
                    folders.renameFolder(id: folderToRename.id, name: newFolderName)
                }
                self.folderToRename = nil
                newFolderName = ""
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(Tab.allCases) { tab in
                Button {
                    selectedTab = tab
                } label: {
                    VStack(spacing: 0) {
                        Text(tab.title)
                            .font(Theme.inter(14, weight: selectedTab == tab ? .semibold : .regular))
                            .foregroundColor(selectedTab == tab ? Theme.textPrimary : Theme.textSecondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                        Rectangle()
                            .fill(selectedTab == tab ? Theme.accent : .clear)
                            .frame(height: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .unsorted:
            savedList(
                store.bookmarks(),
                emptyTitle: "Nothing saved yet",
                emptyMessage: "Saved skeets will appear here."
            )
        case .folders:
            folderList
        }
    }

    private var folderList: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button {
                    newFolderName = ""
                    showNewFolderPrompt = true
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                        .font(Theme.inter(12, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            if folders.folders.isEmpty {
                VStack(spacing: 8) {
                    Text("No folders yet")
                        .font(Theme.inter(15, weight: .semibold))
                        .foregroundColor(Theme.textPrimary)
                    Text("Create a folder to organize your saved skeets.")
                        .font(Theme.inter(13))
                        .foregroundColor(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        PullToRefreshHeader(
                            progress: model.pullToRefreshProgress,
                            isReady: model.isPullToRefreshReady,
                            isRefreshing: model.isPullRefreshing
                        )

                        ForEach(folders.folders) { folder in
                            Button {
                                openFolderID = folder.id
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder")
                                        .font(.system(size: 18))
                                        .foregroundColor(Theme.accent)
                                        .frame(width: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(folder.name)
                                            .font(Theme.inter(14, weight: .semibold))
                                            .foregroundColor(Theme.textPrimary)
                                        Text("\(folders.skeetIDs(in: folder.id).count) saved")
                                            .font(Theme.inter(12))
                                            .foregroundColor(Theme.textSecondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(Theme.textSecondary)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Rename Folder") {
                                    newFolderName = folder.name
                                    folderToRename = folder
                                }
                                Button("Delete Folder", role: .destructive) {
                                    folders.deleteFolder(id: folder.id)
                                }
                            }
                            Rectangle()
                                .fill(Theme.chromeSeparator)
                                .frame(height: 1)
                                .padding(.leading, 56)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func folderTimeline(folderID: String) -> some View {
        let title = folders.folders.first(where: { $0.id == folderID })?.name ?? "Folder"
        let skeets = folders.skeetIDs(in: folderID).compactMap { store.skeet(withID: $0) }

        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    openFolderID = nil
                } label: {
                    Label("Back", systemImage: "chevron.left")
                        .font(Theme.inter(13, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundColor(Theme.accent)

                Text(title)
                    .font(Theme.inter(18, weight: .bold))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(1)

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Rectangle()
                .fill(Theme.chromeSeparator)
                .frame(height: 1)

            savedList(
                skeets,
                emptyTitle: "No skeets in this folder",
                emptyMessage: "Add saved skeets to this folder to see them here."
            )
        }
    }

    @ViewBuilder
    private func savedList(
        _ skeets: [Skeet],
        emptyTitle: String,
        emptyMessage: String
    ) -> some View {
        Group {
            if live.isLoadingBookmarks && skeets.isEmpty && openFolderID == nil && selectedTab == .unsorted {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if skeets.isEmpty {
                VStack(spacing: 8) {
                    Text(emptyTitle)
                        .font(Theme.inter(15, weight: .semibold))
                        .foregroundColor(Theme.textPrimary)
                    Text(emptyMessage)
                        .font(Theme.inter(13))
                        .foregroundColor(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        PullToRefreshHeader(
                            progress: model.pullToRefreshProgress,
                            isReady: model.isPullToRefreshReady,
                            isRefreshing: model.isPullRefreshing
                        )

                        ForEach(skeets) { skeet in
                            SkeetRowView(skeet: skeet)
                                .contextMenu {
                                    savedFolderMenu(for: skeet)
                                }
                            Rectangle()
                                .fill(Theme.chromeSeparator)
                                .frame(height: 1)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func savedFolderMenu(for skeet: Skeet) -> some View {
        if !folders.folders.isEmpty {
            Menu("Add to Saved Folder") {
                ForEach(folders.folders) { folder in
                    Button(folder.name) {
                        folders.addSkeet(skeet.id, to: folder.id)
                        model.showToast("Added to \(folder.name)")
                    }
                }
            }
        }
        if let folderID = openFolderID {
            Button("Remove from this Folder", role: .destructive) {
                folders.removeSkeet(skeet.id, from: folderID)
                model.showToast("Removed from folder")
            }
        }
    }
}
