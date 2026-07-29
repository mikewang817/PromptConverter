import Foundation
import Security

enum CredentialsStore {
    private static let service = "local.promptconverter.app"
    private static let account = "openai-compatible-api-key"

    static var apiKey: String {
        get {
            var query = baseQuery
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne

            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let data = result as? Data,
                  let value = String(data: data, encoding: .utf8) else { return "" }
            return value
        }
        set {
            let value = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            SecItemDelete(baseQuery as CFDictionary)
            guard !value.isEmpty, let data = value.data(using: .utf8) else { return }

            var query = baseQuery
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let status = SecItemAdd(query as CFDictionary, nil)
            if status != errSecSuccess {
                DiagnosticLog.write("Unable to save API key in Keychain (status=\(status))")
            }
        }
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
