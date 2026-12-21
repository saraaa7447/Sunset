import AppKit
import SwiftUI

private struct LoginContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct LoginView: View {
    private enum Field: Hashable {
        case handle
        case appPassword
        case service
    }

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var live: LiveDataController
    @EnvironmentObject private var windows: WindowCoordinator
    @ObservedObject private var savedAccounts = SavedAccountsStore.shared

    @State private var handle = ""
    @State private var appPassword = ""
    @State private var service = ""
    @FocusState private var focusedField: Field?
    var onContentHeightChange: ((CGFloat) -> Void)?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header

                if !savedAccounts.accounts.isEmpty {
                    savedAccountsSection
                }

                VStack(alignment: .leading, spacing: 12) {
                    credentialField(
                        title: "Handle",
                        prompt: "example.bsky.app",
                        text: $handle,
                        field: .handle,
                        secure: false
                    )

                    VStack(alignment: .leading, spacing: 5) {
                        credentialField(
                            title: "App password (optional)",
                            prompt: "xxxx-xxxx-xxxx-xxxx",
                            text: $appPassword,
                            field: .appPassword,
                            secure: true
                        )
                        Text("Leave empty to sign in through your provider’s browser.")
                            .font(Theme.inter(10))
                            .foregroundColor(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .onChange(of: appPassword) { _, _ in
                        live.prepareLoginRetry()
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        credentialField(
                            title: "Service (optional)",
                            prompt: "https://bsky.social",
                            text: $service,
                            field: .service,
                            secure: false
                        )
                        Text("Leave blank to detect the service from your handle.")
                            .font(Theme.inter(10))
                            .foregroundColor(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if let message = live.loginError ?? live.loginMessage {
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text(message)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(Theme.inter(12))
                    .foregroundColor(.red)
                }

                Button(action: signIn) {
                    HStack(spacing: 8) {
                        if live.isLoggingIn {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        }
                        Text(buttonTitle)
                            .font(Theme.inter(14, weight: .bold))
                    }
                    .foregroundColor(Theme.accentForeground)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(
                        Capsule()
                            .fill(Theme.accent.opacity(canSubmit ? 1 : 0.45))
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!canSubmit)
                .padding(.top, 12)

                if live.loginError != nil, !live.isLoggingIn {
                    Button("Retry") {
                        live.prepareLoginRetry()
                        focusedField = trimmedHandle.isEmpty
                            ? .handle
                            : (usesAppPassword ? .appPassword : nil)
                    }
                    .buttonStyle(.plain)
                    .font(Theme.inter(12, weight: .semibold))
                    .foregroundColor(Theme.accent)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 36)
            .padding(.bottom, 24)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: LoginContentHeightKey.self,
                        value: proxy.size.height
                    )
                }
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.contentBackground)
        .onPreferenceChange(LoginContentHeightKey.self) { height in
            onContentHeightChange?(height)
        }
        .onAppear {
            focusedField = handle.isEmpty ? .handle : nil
            savedAccounts.hydrateAvatarsFromArchive()
        }
    }

    private var appIcon: NSImage? {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return NSApp.applicationIconImage
    }

    private var header: some View {
        VStack(spacing: 10) {
            if let appIcon {
                Image(nsImage: appIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 80, height: 80)
                    .accessibilityHidden(true)
            } else {
                ZStack {
                    Circle()
                        .fill(Theme.accent)
                        .frame(width: 64, height: 64)

                    Image(systemName: "bubble.left.and.bubble.right.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundColor(Theme.accentForeground)
                }
            }

            Text("Sign in to Sunset")
                .font(Theme.inter(20, weight: .bold))
                .foregroundColor(Theme.textPrimary)
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 2)
    }

    private var savedAccountsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Saved accounts")
                .font(Theme.inter(11, weight: .bold))
                .foregroundColor(Theme.textSecondary)

            ForEach(savedAccounts.accounts) { account in
                HStack(spacing: 8) {
                    HStack(spacing: 9) {
                        savedAccountAvatar(for: account)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(account.name)
                                .font(Theme.inter(12, weight: .semibold))
                                .foregroundColor(Theme.textPrimary)
                                .lineLimit(1)

                            Text(serviceLabel(for: account))
                                .font(Theme.inter(10))
                                .foregroundColor(Theme.textSecondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 0)

                    Button {
                        signIn(with: account)
                    } label: {
                        Text("Sign In")
                            .font(Theme.inter(11, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(live.isLoggingIn)
                    .help("Sign in as @\(account.handle)")

                    Button {
                        forget(account)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help("Forget @\(account.handle)")
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Theme.textPrimary.opacity(0.04))
                )
            }
        }
    }

    @ViewBuilder
    private func credentialField(
        title: String,
        prompt: String,
        text: Binding<String>,
        field: Field,
        secure: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(Theme.inter(11, weight: .bold))
                .foregroundColor(Theme.textSecondary)

            Group {
                if secure {
                    SecureField(prompt, text: text)
                } else {
                    TextField(prompt, text: text)
                }
            }
            .textFieldStyle(.plain)
            .font(.system(size: 13))
            .disableAutocorrection(true)
            .foregroundColor(Theme.textPrimary)
            .focused($focusedField, equals: field)
            .disabled(live.isLoggingIn)
            .onSubmit {
                if field == .handle {
                    focusedField = .appPassword
                } else {
                    signIn()
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Theme.textPrimary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        focusedField == field
                            ? Theme.accent.opacity(0.8)
                            : Theme.chromeSeparator,
                        lineWidth: 1
                    )
            )
        }
    }

    private var trimmedHandle: String {
        handle.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedAppPassword: String {
        appPassword.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// An empty app password means browser sign-in; anything else uses it.
    private var usesAppPassword: Bool {
        !trimmedAppPassword.isEmpty
    }

    private var buttonTitle: String {
        if usesAppPassword {
            return live.isLoggingIn ? "Signing in…" : "Sign in"
        }
        return live.isLoggingIn ? "Waiting for browser…" : "Continue in browser"
    }

    private var canSubmit: Bool {
        !trimmedHandle.isEmpty && !live.isLoggingIn
    }

    private func signIn() {
        guard canSubmit else { return }
        Task { @MainActor in
            if usesAppPassword {
                await live.login(handle: trimmedHandle, appPassword: trimmedAppPassword, service: service)
            } else {
                await live.loginWithOAuth(handle: trimmedHandle, service: service)
            }
            completeSignInIfNeeded()
        }
    }

    private func signIn(with account: SavedAccount) {
        guard !live.isLoggingIn else { return }
        Task { @MainActor in
            await live.login(savedAccount: account)
            completeSignInIfNeeded()
        }
    }

    private func completeSignInIfNeeded() {
        guard live.isAuthenticated else { return }
        // The main window may already have been signed in (for example when
        // adding another account), so isAuthenticated alone cannot close this
        // window. Always dismiss it on a successful sign-in.
        windows.closeLoginWindow()
        model.selectPanel(.home)
        model.updateWindowTitle()
    }

    private func forget(_ account: SavedAccount) {
        savedAccounts.remove(handle: account.handle)
        if handle == account.handle {
            handle = ""
            appPassword = ""
            service = ""
            focusedField = .handle
        }
    }

    @ViewBuilder
    private func savedAccountAvatar(for account: SavedAccount) -> some View {
        Group {
            if let url = account.avatarURL {
                CachedAsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image
                            .resizable()
                            .scaledToFill()
                    } else {
                        savedAccountInitials(for: account)
                    }
                }
            } else {
                savedAccountInitials(for: account)
            }
        }
        .frame(width: 30, height: 30)
        .clipShape(Circle())
    }

    private func savedAccountInitials(for account: SavedAccount) -> some View {
        ZStack {
            Circle()
                .fill(Theme.accent.opacity(0.18))

            Text(initials(for: account.name))
                .font(Theme.inter(11, weight: .bold))
                .foregroundColor(Theme.accent)
        }
        .frame(width: 30, height: 30)
    }

    private func initials(for name: String) -> String {
        let parts = name.split(whereSeparator: { $0 == " " || $0 == "." || $0 == "_" }).prefix(2)
        let value = parts.map { String($0.prefix(1)) }.joined().uppercased()
        return value.isEmpty ? "?" : value
    }

    private func serviceLabel(for account: SavedAccount) -> String {
        let handleLabel = "@\(account.handle)"
        let modeLabel = account.authMode == .oauth ? " · Browser" : ""
        guard let raw = account.service, !raw.isEmpty,
              let url = URL(string: raw.contains("://") ? raw : "https://\(raw)"),
              let host = url.host, !host.isEmpty else {
            return handleLabel + modeLabel
        }
        return "\(handleLabel) · \(host)\(modeLabel)"
    }
}
