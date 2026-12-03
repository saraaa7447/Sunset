import SwiftUI

/// Shared chrome for every settings pane: a plain grouped form like macOS Settings.
private struct SettingsForm<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        Form {
            content()
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct RedButtonLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .foregroundStyle(.red)
    }
}

struct ArchiveSettingsPane: View {
    @EnvironmentObject private var store: AppStore
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController

    @State private var skeetCount = 0
    @State private var accountCount = 0
    @State private var relationshipCount = 0
    @State private var sizeBytes: Int64 = 0
    @State private var clearHandle = ""
    @State private var showClearAllSkeets = false
    @State private var showClearSnapshots = false
    @State private var showClearArchive = false

    var body: some View {
        SettingsForm {
            Section {
                LabeledContent("Skeets", value: "\(skeetCount)")
                LabeledContent("Accounts", value: "\(accountCount)")
                LabeledContent("Links", value: "\(relationshipCount)")
                LabeledContent(
                    "Size",
                    value: ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
                )

                HStack {
                    Button("Refresh") {
                        Task { await refreshStats() }
                    }
                    Spacer()
                    Button("Archive This Profile") {
                        Task { await live.archiveAccountData(account: store.currentAccount) }
                    }
                    .disabled(!live.isConnected)
                }
            } header: {
                Text("Local archive")
            } footer: {
                Text("Sunset keeps a local archive of skeets, accounts and relationship observations for faster loading and deleted-skeet recovery. It stays on your Mac and is never used for sign-in, follows, blocks or access decisions.")
            }

            Section {
                HStack(spacing: 8) {
                    TextField("", text: $clearHandle, prompt: Text("@handle"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 120, maxWidth: .infinity)

                    Button("Export CSV") {
                        let handle = normalizedHandle()
                        guard !handle.isEmpty else { return }
                        Task { await live.exportArchivedSkeetsCSV(authorHandle: handle) }
                    }
                    .fixedSize()
                    .disabled(normalizedHandle().isEmpty)

                    Button(role: .destructive) {
                        let handle = normalizedHandle()
                        guard !handle.isEmpty else { return }
                        clearHandle = ""
                        Task {
                            await SkeetArchiveStore.shared.clearSkeets(authorHandle: handle)
                            await refreshStats()
                            model.showToast("Cleared archived skeets for @\(handle)")
                        }
                    } label: {
                        RedButtonLabel(title: "Clear Skeets")
                    }
                    .fixedSize()
                    .disabled(normalizedHandle().isEmpty)
                }
            } header: {
                Text("Export or clear by author")
            } footer: {
                Text("Clearing removes archived skeets for that author. The account record stays.")
            }

            Section {
                HStack(spacing: 16) {
                    Button(role: .destructive) {
                        showClearAllSkeets = true
                    } label: {
                        RedButtonLabel(title: "Clear All Skeets")
                    }
                    Spacer(minLength: 8)
                    Button(role: .destructive) {
                        showClearSnapshots = true
                    } label: {
                        RedButtonLabel(title: "Clear Snapshots")
                    }
                    Spacer(minLength: 8)
                    Button(role: .destructive) {
                        showClearArchive = true
                    } label: {
                        RedButtonLabel(title: "Clear Entire Archive")
                    }
                }
            } header: {
                Text("Danger zone")
            } footer: {
                Text("Snapshots power the Unfollowers tab. Clearing skeets or the whole archive does not remove snapshots unless you clear the whole archive.")
            }
        }
        .task { await refreshStats() }
        .alert("Clear all archived skeets?", isPresented: $showClearAllSkeets) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Skeets", role: .destructive) {
                Task {
                    await SkeetArchiveStore.shared.clearAllSkeets()
                    await refreshStats()
                    model.showToast("Archived skeets cleared")
                }
            }
        } message: {
            Text("This removes all locally archived skeets. Accounts and links are kept.")
        }
        .alert("Clear follower snapshots?", isPresented: $showClearSnapshots) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Snapshots", role: .destructive) {
                Task {
                    await SkeetArchiveStore.shared.clearFollowerSnapshots()
                    await live.reloadUnfollowers(ownerID: store.currentAccount.id)
                    await refreshStats()
                    model.showToast("Local follower snapshots cleared")
                }
            }
        } message: {
            Text("This removes local Unfollowers observations and snapshot metadata on this Mac.")
        }
        .alert("Clear entire local archive?", isPresented: $showClearArchive) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Archive", role: .destructive) {
                Task {
                    await SkeetArchiveStore.shared.clearAllArchive()
                    await refreshStats()
                    model.showToast("Local archive cleared")
                }
            }
        } message: {
            Text("This removes all archived skeets, accounts, relationship links and follower snapshots from this Mac.")
        }
    }

    private func normalizedHandle() -> String {
        clearHandle.normalizedBlueskyHandle
    }

    @MainActor
    private func refreshStats() async {
        skeetCount = await SkeetArchiveStore.shared.skeetCount()
        accountCount = await SkeetArchiveStore.shared.accountCount()
        relationshipCount = await SkeetArchiveStore.shared.relationshipCount()
        sizeBytes = SkeetArchiveStore.shared.databaseSizeBytes()
    }
}

struct TimelineSettingsPane: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var filters = TimelineFilterStore.shared

    var body: some View {
        SettingsForm {
            Section {
                Toggle("Hide reskeets", isOn: $filters.hideReskeets)
                Toggle("Hide replies", isOn: $filters.hideReplies)
                Toggle("Media only", isOn: $filters.mediaOnly)
                Toggle("Verified only", isOn: $filters.verifiedOnly)
            } header: {
                Text("Timeline filters")
            } footer: {
                Text("Applies to Home, Following, Saved, Lists, Search and profile timelines.")
            }

            Section {
                LabeledContent("Reading position") {
                    Button("Clear") {
                        ReadMarkerStore.clearAll()
                        ScrollPositionStore.clearAll()
                        model.showToast("Read markers and scroll positions cleared")
                    }
                }
            } footer: {
                Text("Last-read markers and scroll positions are stored locally for each account.")
            }
        }
    }
}

struct NotificationsSettingsPane: View {
    @EnvironmentObject private var systemNotifications: SystemNotificationController

    var body: some View {
        SettingsForm {
            Section {
                Toggle("System notifications", isOn: $systemNotifications.notificationsEnabled)
                Toggle("Dock badge", isOn: $systemNotifications.dockBadgeEnabled)
            }

            Section {
                HStack(spacing: 8) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    Text(systemNotifications.permissionDescription)
                        .foregroundStyle(systemNotifications.authorizationStatus == .denied ? .red : .secondary)
                    Spacer(minLength: 0)
                    if systemNotifications.authorizationStatus == .denied {
                        Button("Open System Settings") {
                            systemNotifications.openNotificationSettings()
                        }
                    } else {
                        Button("Send Test") {
                            Task { await systemNotifications.sendTestNotification() }
                        }
                        .disabled(!systemNotifications.notificationsEnabled)
                    }
                }

                if let error = systemNotifications.lastError,
                   systemNotifications.authorizationStatus != .denied {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Permission")
            }
        }
    }

    private var statusColor: Color {
        if systemNotifications.authorizationStatus == .denied {
            return .red
        }
        return systemNotifications.permissionGranted ? .green : .secondary
    }
}

struct ModerationSettingsPane: View {
    let onOpenMuteFilters: () -> Void

    @EnvironmentObject private var live: LiveDataController
    @ObservedObject private var serverModeration = ServerModerationStore.shared
    @AppStorage(DefaultsKey.moderationMode) private var moderationMode = "server"

    var body: some View {
        SettingsForm {
            Section {
                if !live.isAuthenticated {
                    Text("Sign in to Bluesky to view server mutes and blocks.")
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        Task { await live.showServerMutedAccounts() }
                    } label: {
                        LabeledContent(
                            "Muted Accounts",
                            value: "\(serverModeration.muted.count)\(serverModeration.mutedHasMore ? "+" : "")"
                        )
                    }
                    .disabled(!live.isConnected)

                    Button {
                        Task { await live.showServerBlockedAccounts() }
                    } label: {
                        LabeledContent(
                            "Blocked Accounts",
                            value: "\(serverModeration.blocked.count)\(serverModeration.blockedHasMore ? "+" : "")"
                        )
                    }
                    .disabled(!live.isConnected)

                    HStack {
                        Button {
                            onOpenMuteFilters()
                        } label: {
                            Label("Mute Filters", systemImage: "line.3.horizontal.decrease.circle")
                        }
                        Spacer(minLength: 0)
                        Button("Refresh") {
                            Task { await live.loadServerModeration() }
                        }
                        .disabled(!live.isConnected)
                    }
                }
            } header: {
                Text("Server lists")
            }

            Section {
                Picker("Mute mode", selection: $moderationMode) {
                    Text("This device").tag("local")
                    Text("Bluesky").tag("server")
                }
                .pickerStyle(.segmented)

                Text(moderationMode == "server"
                     ? "Mutes sync through Bluesky and apply wherever you sign in."
                     : "Mutes stay on this Mac. Blocks always sync through Bluesky.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Mute behavior")
            }
        }
    }
}

struct AppearanceSettingsPane: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        SettingsForm {
            Section {
                LabeledContent("Appearance") {
                    Picker("Appearance", selection: $model.appearance) {
                        ForEach(Appearance.allCases) { appearance in
                            Text(appearance.title).tag(appearance)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
            }

            Section {
                HStack(spacing: 8) {
                    ForEach(ThemeColor.allCases) { color in
                        Button {
                            model.themeColor = color
                        } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    Circle()
                                        .fill(color.color)
                                        .frame(width: 26, height: 26)
                                    if model.themeColor == color {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundColor(color == .yellow ? .black : .white)
                                    }
                                }
                                .overlay(
                                    Circle()
                                        .stroke(
                                            model.themeColor == color
                                                ? Color.primary.opacity(0.25)
                                                : Color.clear,
                                            lineWidth: 2
                                        )
                                        .padding(-3)
                                )

                                Text(color.title)
                                    .font(.caption2)
                                    .foregroundStyle(model.themeColor == color ? .primary : .secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(color.title)
                    }
                }
            } header: {
                Text("Accent color")
            }
        }
    }
}

struct ExtrasSettingsPane: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject private var translations = TranslationStore.shared
    @ObservedObject private var shinigamiEyes = ShinigamiEyesStore.shared

    var body: some View {
        SettingsForm {
            Section {
                LabeledContent("Translate into") {
                    Picker("Translate into", selection: $translations.targetLanguage) {
                        ForEach(TranslationLanguage.allCases) { language in
                            Text(language.title).tag(language)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }

                LabeledContent("Service") {
                    Picker("Service", selection: $translations.provider) {
                        ForEach(TranslationProvider.allCases) { provider in
                            Text(provider.title).tag(provider)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }

                switch translations.provider {
                case .quick:
                    EmptyView()
                case .googleCloud:
                    SecureField("Google Cloud API key", text: $translations.googleAPIKey)
                        .textFieldStyle(.roundedBorder)
                    if translations.googleAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("Add a Google Cloud API key to use this service.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                case .azure:
                    SecureField("Azure Translator key", text: $translations.azureAPIKey)
                        .textFieldStyle(.roundedBorder)
                    TextField("Resource region (for example, eastus)", text: $translations.azureRegion)
                        .textFieldStyle(.roundedBorder)
                    if translations.azureAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("Add an Azure Translator key to use this service.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                if let keychainError = translations.keychainError {
                    Text(keychainError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Text("Cached translations: \(translations.cacheCount)")
                    Spacer(minLength: 0)
                    Button("Clear Cache") {
                        translations.clearCache()
                        model.showToast("Translation cache cleared")
                    }
                    .disabled(translations.cacheCount == 0)
                }
            } header: {
                Text("Translation")
            } footer: {
                Text(translations.provider.detail)
            }

            Section {
                HStack(spacing: 8) {
                    LabeledContent("Skeet share link") {
                        TextField("", text: $model.skeetLinkDomain)
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                            .multilineTextAlignment(.leading)
                            .onSubmit {
                                model.skeetLinkDomain = SkeetLinkSettings.normalizedDomain(model.skeetLinkDomain)
                            }
                    }
                    .fixedSize()

                    Button("Reset") {
                        model.skeetLinkDomain = SkeetLinkSettings.defaultDomain
                    }
                    .fixedSize()

                    Spacer(minLength: 0)
                }
            } header: {
                Text("Sharing")
            }

            Section {
                Toggle("Shinigami Eyes", isOn: $shinigamiEyes.isEnabled)
            } footer: {
                Text("Shows community labels on account names and enables marking tools.")
            }
        }
    }
}

struct AboutSettingsPane: View {
    var body: some View {
        VStack(spacing: 12) {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 64, height: 64)
            }

            Text(AboutInfo.appName)
                .font(.title2.weight(.bold))
            Text(AboutInfo.versionText)
                .font(.callout)
                .foregroundStyle(.secondary)

            Divider()
                .frame(width: 320)

            VStack(spacing: 4) {
                Text(AboutInfo.creator)
                    .font(.callout.weight(.medium))
                Text(AboutInfo.donationNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 12) {
                Button("Website") {
                    NSWorkspace.shared.open(AboutInfo.websiteURL)
                }
                Button("Donate") {
                    NSWorkspace.shared.open(AboutInfo.donateURL)
                }
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
