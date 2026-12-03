import SwiftUI

/// Inline translation block under a skeet. Requests are keyed by skeet, text,
/// and target language, so a change starts a fresh request.
struct SkeetTranslationView: View {
    let skeetID: String
    let text: String
    let sourceLanguageCode: String?
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    var allowsSelection = false
    let onHide: () -> Void

    @EnvironmentObject private var model: AppModel
    @ObservedObject private var translations = TranslationStore.shared

    @State private var entry: TranslationEntry?
    @State private var errorMessage: String?
    @State private var needsSettings = false
    @State private var isLoading = false

    private var requestKey: String {
        "\(skeetID)|\(translations.targetLanguage.rawValue)|\(text.hashValue)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "character.bubble")
                    .font(.system(size: 11, weight: .semibold))

                Text(headerText)
                    .font(Theme.inter(11, weight: .semibold))

                Spacer(minLength: 8)

                Button("Show original") {
                    onHide()
                }
                .buttonStyle(.plain)
                .font(Theme.inter(11, weight: .semibold))
                .foregroundColor(Theme.accent)
            }
            .foregroundColor(Theme.textSecondary)

            if isLoading {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.65)

                    Text("Translating…")
                        .font(Theme.inter(12))
                        .foregroundColor(Theme.textSecondary)
                }
                .padding(.vertical, 2)
            } else if let errorMessage {
                Text(errorMessage)
                    .font(Theme.inter(12))
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button("Try Again") {
                        Task { await load(force: true) }
                    }
                    .buttonStyle(.plain)
                    .font(Theme.inter(11, weight: .semibold))
                    .foregroundColor(Theme.accent)

                    if needsSettings {
                        Button("Open Settings") {
                            model.openSettingsAction?()
                        }
                        .buttonStyle(.plain)
                        .font(Theme.inter(11, weight: .semibold))
                        .foregroundColor(Theme.accent)
                    }
                }
            } else if let entry {
                translatedText(entry.translatedText)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.textPrimary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Theme.accent.opacity(0.22), lineWidth: 1)
        )
        .task(id: requestKey) {
            await load()
        }
    }

    private var headerText: String {
        if errorMessage != nil {
            return "Translation unavailable"
        }
        if let source = entry?.sourceLanguageCode,
           let name = TranslationLanguage.displayName(for: source) {
            return "Translated from \(name)"
        }
        if let source = sourceLanguageCode,
           let name = TranslationLanguage.displayName(for: source) {
            return "Translated from \(name)"
        }
        return "Translation"
    }

    @ViewBuilder
    private func translatedText(_ value: String) -> some View {
        let translated = Text(value)
            .font(Theme.inter(fontSize))
            .foregroundColor(Theme.textPrimary)
            .lineSpacing(lineSpacing)
            .fixedSize(horizontal: false, vertical: true)

        if allowsSelection {
            translated.textSelection(.enabled)
        } else {
            translated
        }
    }

    @MainActor
    private func load(force: Bool = false) async {
        if !force, let cached = translations.translation(for: skeetID, text: text) {
            entry = cached
            errorMessage = nil
            needsSettings = false
            isLoading = false
            return
        }

        entry = nil
        errorMessage = nil
        needsSettings = false
        isLoading = true

        do {
            let result = try await translations.translate(
                skeetID: skeetID,
                text: text,
                target: translations.targetLanguage
            )
            guard !Task.isCancelled else { return }
            entry = result
            isLoading = false
        } catch is CancellationError {
            // Another request key cancelled this task.
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            needsSettings = (error as? TranslationError)?.needsSettings ?? false
            isLoading = false
        }
    }
}
