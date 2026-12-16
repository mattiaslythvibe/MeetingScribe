import Foundation
import Security

/// Stores API keys in the login keychain rather than in UserDefaults, so they
/// never land in a plist in plain text.
enum KeychainStore {

    enum Item: String {
        case elevenLabs = "elevenlabs-api-key"
        /// Amazon Bedrock API key (bearer token) for meeting summaries.
        case bedrock = "bedrock-api-key"
    }

    private static let service = "se.gradientvibe.meetingscribe"

    static func save(_ key: String, for item: Item = .elevenLabs) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue,
        ]
        SecItemDelete(query as CFDictionary)

        guard !key.isEmpty else { return }
        var insert = query
        insert[kSecValueData as String] = Data(key.utf8)
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(insert as CFDictionary, nil)
    }

    static func load(_ item: Item = .elevenLabs) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: item.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let key = String(data: data, encoding: .utf8),
              !key.isEmpty
        else { return nil }
        return key
    }
}
