import CryptoKit
import Foundation
import Security

enum AlertPreviewKey {
    static func registeredKey(for sessionToken: String) throws -> String? {
        guard let query else { return nil }
        let owner = Data(SHA256.hash(data: Data(sessionToken.utf8)))
        if let saved = try read(query), saved.count == 64, saved.prefix(32) == owner {
            return saved.suffix(32).base64EncodedString()
        }

        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try clear()
        var item = query
        item[kSecValueData as String] = owner + key
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        try check(SecItemAdd(item as CFDictionary, nil))
        return key.base64EncodedString()
    }

    static func read() throws -> SymmetricKey? {
        guard let query, let saved = try read(query), saved.count == 64 else { return nil }
        return SymmetricKey(data: saved.suffix(32))
    }

    static func clear() throws {
        guard let query else { return }
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecItemNotFound && status != errSecMissingEntitlement { try check(status) }
    }

    private static var query: [String: Any]? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "SpendieAlertKeychainGroup") as? String,
              !group.isEmpty else { return nil }
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrAccessGroup as String: group,
                kSecAttrService as String: "Spendie.AlertPreview", kSecAttrAccount as String: "current"]
    }

    private static func read(_ query: [String: Any]) throws -> Data? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        try check(status)
        return item as? Data
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
