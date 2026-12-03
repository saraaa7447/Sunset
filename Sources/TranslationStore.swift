import Foundation
import Security
import SwiftUI

enum TranslationLanguage: String, CaseIterable, Identifiable, Codable {
    case arabic = "ar"
    case chineseSimplified = "zh-Hans"
    case chineseTraditional = "zh-Hant"
    case dutch = "nl"
    case english = "en"
    case french = "fr"
    case german = "de"
    case hindi = "hi"
    case indonesian = "id"
    case italian = "it"
    case japanese = "ja"
    case korean = "ko"
    case polish = "pl"
    case portuguese = "pt"
    case russian = "ru"
    case spanish = "es"
    case thai = "th"
    case turkish = "tr"
    case ukrainian = "uk"
    case vietnamese = "vi"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .arabic: return "Arabic"
        case .chineseSimplified: return "Chinese (Simplified)"
        case .chineseTraditional: return "Chinese (Traditional)"
        case .dutch: return "Dutch"
        case .english: return "English"
        case .french: return "French"
        case .german: return "German"
        case .hindi: return "Hindi"
        case .indonesian: return "Indonesian"
        case .italian: return "Italian"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .polish: return "Polish"
        case .portuguese: return "Portuguese"
        case .russian: return "Russian"
        case .spanish: return "Spanish"
        case .thai: return "Thai"
        case .turkish: return "Turkish"
        case .ukrainian: return "Ukrainian"
        case .vietnamese: return "Vietnamese"
        }
    }

    /// The base language code used for comparisons against Bluesky's `lang`.
    var languageCode: String {
        rawValue.split(separator: "-").first.map(String.init) ?? rawValue
    }

    /// Google uses CN/TW region codes for the two Chinese scripts.
    var googleCode: String {
        switch self {
        case .chineseSimplified: return "zh-CN"
        case .chineseTraditional: return "zh-TW"
        default: return rawValue
        }
    }

    /// Azure accepts the script-qualified BCP-47 tags.
    var azureCode: String { rawValue }

    static var systemDefault: TranslationLanguage {
        guard let preferred = Locale.preferredLanguages.first else {
            return .english
        }
        let normalized = preferred
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()

        if normalized.hasPrefix("zh") {
            let isTraditional = normalized.contains("hant")
                || normalized.contains("-tw")
                || normalized.contains("-hk")
                || normalized.contains("-mo")
            return isTraditional ? .chineseTraditional : .chineseSimplified
        }

        let base = normalized.split(separator: "-").first.map(String.init) ?? "en"
        return allCases.first { $0.languageCode == base } ?? .english
    }

    static func displayName(for identifier: String?) -> String? {
        guard let identifier, !identifier.isEmpty else { return nil }
        let normalized = identifier
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()

        if normalized.hasPrefix("zh") {
            let isTraditional = normalized.contains("hant")
                || normalized.contains("-tw")
                || normalized.contains("-hk")
                || normalized.contains("-mo")
            return isTraditional
                ? TranslationLanguage.chineseTraditional.title
                : TranslationLanguage.chineseSimplified.title
        }

        let base = normalized.split(separator: "-").first.map(String.init) ?? normalized
        if let match = allCases.first(where: { $0.languageCode == base }) {
            return match.title
        }
        return Locale(identifier: "en_US")
            .localizedString(forLanguageCode: base)?
            .capitalized
    }
}

enum TranslationProvider: String, CaseIterable, Identifiable {
    case quick
    case googleCloud
    case azure

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quick: return "Quick (no setup)"
        case .googleCloud: return "Google Cloud"
        case .azure: return "Azure Translator"
        }
    }

    var detail: String {
        switch self {
        case .quick:
            return "Uses Google's public translation endpoint. It works without an API key, but it is not an official, guaranteed service."
        case .googleCloud:
            return "Uses the official Google Cloud Translation API. Add a key from the Google Cloud console."
        case .azure:
            return "Uses the official Azure AI Translator API. Add a key and the matching resource region."
        }
    }
}

struct TranslationEntry: Codable, Hashable {
    let sourceText: String
    let translatedText: String
    let sourceLanguageCode: String?
    let targetLanguageCode: String
    let createdAt: Date
}

private struct TranslationResult {
    let text: String
    let sourceLanguageCode: String?
}

enum TranslationError: LocalizedError {
    case emptyText
    case missingAPIKey(TranslationProvider)
    case invalidResponse
    case server(String)

    var errorDescription: String? {
        switch self {
        case .emptyText:
            return "There is no text to translate."
        case .missingAPIKey(let provider):
            return "Add a \(provider.title) API key in Settings to translate Skeets."
        case .invalidResponse:
            return "The translation service returned an unexpected response."
        case .server(let message):
            return message
        }
    }

    var needsSettings: Bool {
        if case .missingAPIKey = self {
            return true
        }
        return false
    }
}

/// Keeps translated skeets on disk and reuses a translation for the same skeet
/// and language. Text and language don't depend on the account.
@MainActor
final class TranslationStore: ObservableObject {
    static let shared = TranslationStore()

    @Published var targetLanguage: TranslationLanguage {
        didSet {
            UserDefaults.standard.set(
                targetLanguage.rawValue,
                forKey: Self.targetLanguageKey
            )
        }
    }

    @Published var provider: TranslationProvider {
        didSet {
            UserDefaults.standard.set(
                provider.rawValue,
                forKey: Self.providerKey
            )
        }
    }

    @Published private(set) var keychainError: String?

    @Published var googleAPIKey: String {
        didSet {
            guard googleAPIKey != oldValue else { return }
            keychainError = Keychain.set(googleAPIKey, for: Self.googleKeyAccount)
                ? nil
                : "Couldn’t save the Google Cloud API key to the macOS Keychain."
        }
    }

    @Published var azureAPIKey: String {
        didSet {
            guard azureAPIKey != oldValue else { return }
            keychainError = Keychain.set(azureAPIKey, for: Self.azureKeyAccount)
                ? nil
                : "Couldn’t save the Azure Translator key to the macOS Keychain."
        }
    }

    @Published var azureRegion: String {
        didSet {
            UserDefaults.standard.set(
                azureRegion,
                forKey: Self.azureRegionKey
            )
        }
    }

    @Published private(set) var entries: [String: TranslationEntry] = [:]

    private static let targetLanguageKey = "Sunset.translationTargetLanguage"
    private static let providerKey = "Sunset.translationProvider"
    private static let azureRegionKey = "Sunset.translationAzureRegion"
    private static let googleKeyAccount = "translation.googleAPIKey"
    private static let azureKeyAccount = "translation.azureAPIKey"
    private static let maximumCacheEntries = 500

    private let fileURL: URL
    private let session: URLSession

    private init() {
        let defaults = UserDefaults.standard
        targetLanguage = TranslationLanguage(
            rawValue: defaults.string(forKey: Self.targetLanguageKey) ?? ""
        ) ?? .systemDefault
        provider = TranslationProvider(
            rawValue: defaults.string(forKey: Self.providerKey) ?? ""
        ) ?? .quick
        googleAPIKey = Keychain.string(for: Self.googleKeyAccount)
        azureAPIKey = Keychain.string(for: Self.azureKeyAccount)
        azureRegion = defaults.string(forKey: Self.azureRegionKey) ?? ""

        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
        fileURL = support
            .appendingPathComponent("Sunset", isDirectory: true)
            .appendingPathComponent("translations.json")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration)

        load()
    }

    var cacheCount: Int { entries.count }

    func translation(for skeetID: String, text: String) -> TranslationEntry? {
        let key = cacheKey(skeetID: skeetID, target: targetLanguage)
        guard let entry = entries[key], entry.sourceText == text else {
            return nil
        }
        return entry
    }

    func translate(
        skeetID: String,
        text: String,
        target: TranslationLanguage
    ) async throws -> TranslationEntry {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TranslationError.emptyText
        }

        let result: TranslationResult
        switch provider {
        case .quick:
            result = try await quickTranslate(text: text, target: target)
        case .googleCloud:
            result = try await googleTranslate(text: text, target: target)
        case .azure:
            result = try await azureTranslate(text: text, target: target)
        }

        let entry = TranslationEntry(
            sourceText: text,
            translatedText: result.text,
            sourceLanguageCode: result.sourceLanguageCode,
            targetLanguageCode: target.rawValue,
            createdAt: Date()
        )
        entries[cacheKey(skeetID: skeetID, target: target)] = entry
        trimCache()
        persist()
        return entry
    }

    func clearCache() {
        entries.removeAll()
        persist()
    }

    private func quickTranslate(
        text: String,
        target: TranslationLanguage
    ) async throws -> TranslationResult {
        var components = URLComponents(
            string: "https://translate.googleapis.com/translate_a/single"
        )
        components?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: target.googleCode),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: text)
        ]
        guard let url = components?.url else {
            throw TranslationError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "0.2.0"
        request.setValue("Sunset/\(version)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        try validate(response: response, data: data)

        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [Any],
              let segments = root.first as? [Any] else {
            throw TranslationError.invalidResponse
        }

        let translated = segments.compactMap { segment -> String? in
            guard let parts = segment as? [Any],
                  let value = parts.first as? String else {
                return nil
            }
            return value
        }.joined()

        guard !translated.isEmpty else {
            throw TranslationError.invalidResponse
        }

        let source = root.count > 2 ? root[2] as? String : nil
        return TranslationResult(
            text: translated.decodedHTMLEntities,
            sourceLanguageCode: source
        )
    }

    private func googleTranslate(
        text: String,
        target: TranslationLanguage
    ) async throws -> TranslationResult {
        let key = googleAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw TranslationError.missingAPIKey(.googleCloud)
        }

        var components = URLComponents(
            string: "https://translation.googleapis.com/language/translate/v2"
        )
        components?.queryItems = [
            URLQueryItem(name: "key", value: key)
        ]
        guard let url = components?.url else {
            throw TranslationError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: [
                "q": text,
                "target": target.googleCode,
                "format": "text"
            ]
        )

        let (data, response) = try await session.data(for: request)
        try validate(response: response, data: data)

        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let translations = payload["translations"] as? [[String: Any]],
              let first = translations.first,
              let translated = first["translatedText"] as? String else {
            throw TranslationError.invalidResponse
        }

        return TranslationResult(
            text: translated.decodedHTMLEntities,
            sourceLanguageCode: first["detectedSourceLanguage"] as? String
        )
    }

    private func azureTranslate(
        text: String,
        target: TranslationLanguage
    ) async throws -> TranslationResult {
        let key = azureAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw TranslationError.missingAPIKey(.azure)
        }

        var components = URLComponents(
            string: "https://api.cognitive.microsofttranslator.com/translate"
        )
        components?.queryItems = [
            URLQueryItem(name: "api-version", value: "3.0"),
            URLQueryItem(name: "to", value: target.azureCode)
        ]
        guard let url = components?.url else {
            throw TranslationError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")

        let region = azureRegion.trimmingCharacters(in: .whitespacesAndNewlines)
        if !region.isEmpty {
            request.setValue(region, forHTTPHeaderField: "Ocp-Apim-Subscription-Region")
        }

        request.httpBody = try JSONSerialization.data(
            withJSONObject: [["Text": text]]
        )

        let (data, response) = try await session.data(for: request)
        try validate(response: response, data: data)

        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
              let first = root.first,
              let translations = first["translations"] as? [[String: Any]],
              let translated = translations.first?["text"] as? String else {
            throw TranslationError.invalidResponse
        }

        let detected = first["detectedLanguage"] as? [String: Any]
        return TranslationResult(
            text: translated.decodedHTMLEntities,
            sourceLanguageCode: detected?["language"] as? String
        )
    }

    private func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw TranslationError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            if let message = serverMessage(from: data), !message.isEmpty {
                throw TranslationError.server(message)
            }
            throw TranslationError.server(
                "The translation service returned HTTP \(http.statusCode)."
            )
        }
    }

    private func serverMessage(from data: Data) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if let error = root["error"] as? [String: Any],
           let message = error["message"] as? String {
            return message
        }
        if let error = root["error"] as? String {
            return error
        }
        return nil
    }

    private func cacheKey(skeetID: String, target: TranslationLanguage) -> String {
        "\(skeetID)|\(target.rawValue)"
    }

    private func trimCache() {
        guard entries.count > Self.maximumCacheEntries else { return }
        let newest = entries
            .sorted { $0.value.createdAt > $1.value.createdAt }
            .prefix(Self.maximumCacheEntries)
        entries = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = (try? decoder.decode([String: TranslationEntry].self, from: data)) ?? [:]
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(entries) else { return }

        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: fileURL.path
        )
    }
}

private enum Keychain {
    private static let service = "Sunset"

    static func string(for account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return ""
        }
        return value
    }

    @discardableResult
    static func set(_ value: String, for account: String) -> Bool {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        guard !value.isEmpty else {
            let status = SecItemDelete(base as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }

        let data = Data(value.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        guard updateStatus == errSecItemNotFound else {
            return false
        }

        var item = base
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}

extension String {
    var decodedHTMLEntities: String {
        var value = self
        let replacements: [(String, String)] = [
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&#x27;", "'"),
            ("&apos;", "'"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&#x2F;", "/"),
            ("&#47;", "/"),
            ("&amp;", "&")
        ]
        for (entity, replacement) in replacements {
            value = value.replacingOccurrences(of: entity, with: replacement)
        }
        return value
    }
}
