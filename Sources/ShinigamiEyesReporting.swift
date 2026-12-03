import Foundation
import Security
#if canImport(CommonCrypto)
import CommonCrypto
#endif

// Parts of this integration are adapted from Shinigami Eyes.
// Its MIT license is bundled at Resources/Licenses/ShinigamiEyes-MIT.txt.

struct ShinigamiEyesSubmissionEntry: Codable {
    var mark: String?
    var url: String?
    var identifier: String?
    var secondaryIdentifier: String?
    var version: Int?
    var submissionId: String?
    var snippet: String?
    var trimmed: Bool?
    var bloomVersion: Int?
    var contextPage: String?

    enum CodingKeys: String, CodingKey {
        case mark, url, identifier, secondaryIdentifier, version, submissionId, snippet, trimmed, bloomVersion, contextPage
    }
}

private struct ShinigamiEyesEncryptedSubmission: Codable {
    let _comment: String
    let asymmetricallyEncryptedSymmetricKey: String
    let symmetricInitializationVector: String
    let symmetricallyEncryptedData: String
    let version: Int

    enum CodingKeys: String, CodingKey {
        case _comment = "_comment"
        case asymmetricallyEncryptedSymmetricKey
        case symmetricInitializationVector
        case symmetricallyEncryptedData
        case version
    }
}

@MainActor
final class ShinigamiEyesReporter: ObservableObject {
    static let shared = ShinigamiEyesReporter()

    private struct State: Codable {
        var installationId: String
        var overrides: [String: String] // identifier -> label kind ("t-friendly"/"transphobic") or "" for cleared
        var pending: [ShinigamiEyesSubmissionEntry]
        var lastSubmissionError: String?

        static func fresh() -> State {
            State(installationId: UUID().uuidString.lowercased(), overrides: [:], pending: [], lastSubmissionError: nil)
        }
    }

    @Published private(set) var overridesVersion: Int = 0

    private var state: State
    private var isSubmitting = false
    private let submitURL = URL(string: "https://shini-api.xyz/submit-vote")!
    private let currentVersion = 100037

    // Public RSA key used by the extension (RSA-OAEP-256, JWK n/e).
    private static let rsaModulusB64URL: String = "sJ8r8D_Ae_y4db_sSZvLIqTCjAdyDEIMXHcCNM_sOO_t2RmcUETecKyDdNVtaY9Ve0OM1cyHz-YEYXMpNQx_NcXd6KDdGxZ1MUTlja5tUIDMNw-N0hzZbmvk-4MymMpN25lwdvCGo3Ri6EJ7XRMZbtmwTfQoZR5olfGi_Y0SbTw0RJ-U9Wf2CqlQ7w8x-M77cPaANKav_yOitwlJjhkZTo6ssvdnsc20OIP46XSYRwyzlMAlx7wQ2Dw7aX4bkPMbgs2L13uAFPCvQOBnE4esD2MyICKiIe0j-wgVK4qh0gmh513HNYewsgsoiMJlzz5v2epFwh25icIEHfYRcKteryEuzKUZ7g-FqdLb6sI_hrnvvu6D8MIDH1Baq179lpyFjJ4_famcuRuHsRPSwyQSX8v8DL23lARX8U9ZhcH0f3bBepuzEHXutnqxGxnErnxZGGr64saIBgGdtuOYbYuFqzMjCUvlFyCVh8DItRsJOdzj6xAxafnU5yvSJqcgAX0PQclbwIyg6wtxVa1et6Q7QiM16s5RyW2KHxp27PaBAuVlgVBG8S4DguJK3Y9E2vkgDTpFoSS-J80tZhZhPZ4PZL4ouvYrNnR3JgveuLYZsmYdpjtShkO_6erSanM0ZRb0E00TUYRykkviDtBLDP1aYNXv4_5jhAlLc_tOmWK_RLc"

    private static let asymmetricComment = "Submission data is asymmetrically encrypted (in addition to HTTPS), so that not even the cloud provider can access it (since it doesn't have the corresponding private key). Actual processing and decryption is done off-cloud in a second phase."

    private init() {
        if let data = try? Data(contentsOf: Self.stateURL()),
           let decoded = try? JSONDecoder().decode(State.self, from: data) {
            self.state = decoded
        } else {
            self.state = .fresh()
            persist()
        }
    }

    func overrideLabel(for identifier: String) -> ShinigamiEyesLabel?? {
        guard let raw = state.overrides[identifier] else { return nil }
        if raw.isEmpty || raw == "none" { return .some(nil) } // explicitly cleared
        if raw == "t-friendly" { return .some(.tfriendly) }
        if raw == "transphobic" { return .some(.transphobic) }
        return nil
    }

    func mark(handle: String, label: ShinigamiEyesLabel?, bloomVersion: Int) {
        let identifier = ShinigamiEyesStore.identifier(forHandle: handle)
        guard !identifier.isEmpty else { return }

        let markValue: String
        if let label {
            markValue = label == .tfriendly ? "t-friendly" : "transphobic"
            state.overrides[identifier] = markValue
        } else {
            markValue = "" // clear
            state.overrides[identifier] = ""
        }

        let url = ShinigamiEyesStore.blueskyProfileURLString(forHandle: handle)
        var entry = ShinigamiEyesSubmissionEntry(
            mark: markValue.isEmpty ? "none" : markValue,
            url: url,
            identifier: identifier,
            secondaryIdentifier: nil,
            version: currentVersion,
            submissionId: UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased() + String(Int.random(in: 1000...9999)),
            snippet: nil,
            trimmed: nil,
            bloomVersion: bloomVersion,
            contextPage: nil
        )
        // Keep submissionId as string
        entry.submissionId = String((entry.submissionId ?? UUID().uuidString).prefix(24))

        state.pending.append(entry)
        trimPendingIfNeeded()
        overridesVersion &+= 1
        persist()
        Task { await submitPendingIfNeeded() }
    }

    func submitPendingIfNeeded() async {
        guard !isSubmitting else { return }
        guard !state.pending.isEmpty else { return }
        isSubmitting = true
        defer { isSubmitting = false }

        let entries = state.pending
        let payload: [String: Any] = [
            "installationId": state.installationId,
            "lastError": state.lastSubmissionError as Any? ?? NSNull(),
            "entries": entries.map { Self.entryDictionary($0) }
        ]

        let bodyData: Data
        if let encrypted = Self.encryptPayload(payload) {
            bodyData = (try? JSONEncoder().encode(encrypted)) ?? Data()
        } else {
            var plain = payload
            plain["encryptionError"] = "native-encryption-unavailable"
            bodyData = (try? JSONSerialization.data(withJSONObject: plain, options: [])) ?? Data()
        }
        guard !bodyData.isEmpty else { return }

        var request = URLRequest(url: submitURL)
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 90

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let text = String(data: data, encoding: .utf8) ?? ""
            if status == 200 && text == "SUCCESS" {
                // Drop submitted entries by taking the first N matches off the queue.
                if state.pending.count >= entries.count {
                    state.pending.removeFirst(min(entries.count, state.pending.count))
                } else {
                    state.pending.removeAll()
                }
                state.lastSubmissionError = nil
            } else {
                state.lastSubmissionError = "HTTP \(status): \(text.prefix(80))"
            }
        } catch {
            state.lastSubmissionError = error.localizedDescription
        }
        persist()
    }

    private func trimPendingIfNeeded() {
        // Keep queue bounded
        if state.pending.count > 200 {
            state.pending.removeFirst(state.pending.count - 200)
        }
    }

    private func persist() {
        let directory = Self.stateDirectory()
        let file = Self.stateURL()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try JSONEncoder().encode(state)
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: file.path
            )
        } catch {
            NSLog("Shinigami Eyes: couldn’t persist reporting state: %@", error.localizedDescription)
        }
        NotificationCenter.default.post(name: .shinigamiEyesOverridesDidChange, object: nil)
    }

    private static func stateDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return support.appendingPathComponent("Sunset", isDirectory: true)
            .appendingPathComponent("ShinigamiEyes", isDirectory: true)
    }

    private static func stateURL() -> URL {
        stateDirectory().appendingPathComponent("reporting-state.json")
    }

    private static func entryDictionary(_ entry: ShinigamiEyesSubmissionEntry) -> [String: Any] {
        var dict: [String: Any] = [:]
        if let mark = entry.mark { dict["mark"] = mark }
        if let url = entry.url { dict["url"] = url }
        if let identifier = entry.identifier { dict["identifier"] = identifier }
        if let secondaryIdentifier = entry.secondaryIdentifier { dict["secondaryIdentifier"] = secondaryIdentifier }
        if let version = entry.version { dict["version"] = version }
        if let submissionId = entry.submissionId { dict["submissionId"] = submissionId }
        if let snippet = entry.snippet { dict["snippet"] = snippet }
        if let trimmed = entry.trimmed { dict["trimmed"] = trimmed }
        if let bloomVersion = entry.bloomVersion { dict["bloomVersion"] = bloomVersion }
        if let contextPage = entry.contextPage { dict["contextPage"] = contextPage }
        return dict
    }

    private static func encryptPayload(_ payload: [String: Any]) -> ShinigamiEyesEncryptedSubmission? {
        guard let plainData = try? JSONSerialization.data(withJSONObject: payload, options: []) else { return nil }
        guard let publicKey = loadRSAPublicKey() else { return nil }
        guard let symmetricKey = randomBytes(count: 32), let iv = randomBytes(count: 16) else { return nil }
        guard let cipherData = aesCBCEncrypt(plain: plainData, key: symmetricKey, iv: iv) else { return nil }

        let plainHash = sha256(plainData)
        let jwk: [String: Any] = [
            "kty": "oct",
            "k": base64URLEncode(symmetricKey),
            "alg": "A256CBC",
            "ext": true,
            "key_ops": ["encrypt", "decrypt"]
        ]
        let keyPackage: [String: Any] = [
            "symmetricKey": jwk,
            "sha256": plainHash.base64EncodedString()
        ]
        guard let keyPackageData = try? JSONSerialization.data(withJSONObject: keyPackage, options: []) else { return nil }
        guard let encryptedKey = rsaOAEPEncrypt(data: keyPackageData, publicKey: publicKey) else { return nil }

        return ShinigamiEyesEncryptedSubmission(
            _comment: asymmetricComment,
            asymmetricallyEncryptedSymmetricKey: encryptedKey.base64EncodedString(),
            symmetricInitializationVector: iv.base64EncodedString(),
            symmetricallyEncryptedData: cipherData.base64EncodedString(),
            version: 100037
        )
    }

    private static func loadRSAPublicKey() -> SecKey? {
        guard let modulus = base64URLDecode(rsaModulusB64URL),
              let exponent = base64URLDecode("AQAB") else { return nil }

        // Build ASN.1 DER RSAPublicKey and import
        let modData = unsignedIntegerDER(modulus)
        let expData = unsignedIntegerDER(exponent)
        let sequence = derSequence([modData, expData])
        let bitString = derBitString(sequence)
        let algorithm = derSequence([
            derObjectIdentifier([1, 2, 840, 113549, 1, 1, 1]), // rsaEncryption
            derNull()
        ])
        let spki = derSequence([algorithm, bitString])

        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic
        ]
        return SecKeyCreateWithData(spki as CFData, attrs as CFDictionary, nil)
    }

    private static func rsaOAEPEncrypt(data: Data, publicKey: SecKey) -> Data? {
        var error: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(publicKey, .rsaEncryptionOAEPSHA256, data as CFData, &error) else {
            return nil
        }
        return encrypted as Data
    }

    #if canImport(CommonCrypto)
    private static func aesCBCEncrypt(plain: Data, key: Data, iv: Data) -> Data? {
        let outLength = plain.count + kCCBlockSizeAES128
        var outData = Data(count: outLength)
        var numBytesEncrypted: size_t = 0
        let status = outData.withUnsafeMutableBytes { outBytes in
            plain.withUnsafeBytes { inBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count,
                            ivBytes.baseAddress,
                            inBytes.baseAddress, plain.count,
                            outBytes.baseAddress, outLength,
                            &numBytesEncrypted
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        outData.removeSubrange(numBytesEncrypted..<outData.count)
        return outData
    }

    private static func sha256(_ data: Data) -> Data {
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { buffer in
            _ = CC_SHA256(buffer.baseAddress, CC_LONG(data.count), &hash)
        }
        return Data(hash)
    }
    #else
    private static func aesCBCEncrypt(plain: Data, key: Data, iv: Data) -> Data? { nil }
    private static func sha256(_ data: Data) -> Data { Data() }
    #endif

    private static func randomBytes(count: Int) -> Data? {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else { return nil }
        return Data(bytes)
    }

    private static func base64URLDecode(_ string: String) -> Data? {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = s.count % 4
        if rem == 2 { s += "==" }
        else if rem == 3 { s += "=" }
        else if rem == 1 { return nil }
        return Data(base64Encoded: s)
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // Minimal ASN.1 DER helpers for SPKI encoding
    private static func derLength(_ length: Int) -> Data {
        if length < 128 { return Data([UInt8(length)]) }
        var bytes: [UInt8] = []
        var len = length
        while len > 0 {
            bytes.insert(UInt8(len & 0xff), at: 0)
            len >>= 8
        }
        var out = Data([0x80 | UInt8(bytes.count)])
        out.append(contentsOf: bytes)
        return out
    }
    private static func derTag(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        out.append(derLength(content.count))
        out.append(content)
        return out
    }
    private static func derSequence(_ elements: [Data]) -> Data {
        derTag(0x30, elements.reduce(Data(), +))
    }
    private static func derBitString(_ content: Data) -> Data {
        var c = Data([0x00])
        c.append(content)
        return derTag(0x03, c)
    }
    private static func derNull() -> Data { Data([0x05, 0x00]) }
    private static func derObjectIdentifier(_ oid: [UInt]) -> Data {
        guard oid.count >= 2 else { return Data() }
        var bytes: [UInt8] = [UInt8(oid[0] * 40 + oid[1])]
        for value in oid.dropFirst(2) {
            var v = value
            var encoded: [UInt8] = [UInt8(v & 0x7f)]
            v >>= 7
            while v > 0 {
                encoded.insert(UInt8((v & 0x7f) | 0x80), at: 0)
                v >>= 7
            }
            bytes.append(contentsOf: encoded)
        }
        return derTag(0x06, Data(bytes))
    }
    private static func unsignedIntegerDER(_ data: Data) -> Data {
        var bytes = data
        // Strip leading zeros but keep one.
        while bytes.count > 1 && bytes.first == 0 { bytes.removeFirst() }
        if let first = bytes.first, first & 0x80 != 0 {
            bytes.insert(0x00, at: 0)
        }
        return derTag(0x02, bytes)
    }
}

extension Notification.Name {
    static let shinigamiEyesOverridesDidChange = Notification.Name("ShinigamiEyesOverridesDidChange")
}
