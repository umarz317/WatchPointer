import Foundation
import Security

/// Where pairing records live. The apps use the Keychain; tests use memory.
public protocol SecretStore: AnyObject {
    func load(_ account: String) -> Data?
    func save(_ data: Data, _ account: String) throws
    func delete(_ account: String)
}

public extension SecretStore {
    func loadRecord<T: Decodable>(_ type: T.Type, _ account: String) -> T? {
        load(account).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    func saveRecord<T: Encodable>(_ value: T, _ account: String) throws {
        try save(JSONEncoder().encode(value), account)
    }
}

public final class MemoryStore: SecretStore {
    private var items: [String: Data] = [:]
    public init() {}
    public func load(_ account: String) -> Data? { items[account] }
    public func save(_ data: Data, _ account: String) throws { items[account] = data }
    public func delete(_ account: String) { items[account] = nil }
}

public struct KeychainError: Error, CustomStringConvertible {
    public let status: OSStatus
    public var description: String { "Keychain error \(status)" }
}

/// Generic-password items, readable only on this device after first unlock and never synced or backed up.
/// On the Mac this is the login keychain: the data-protection keychain needs entitlements this app isn't signed with,
/// and trying it first made a relaunched app miss its own saved pairing (it answered "not found", not "no entitlement").
public final class KeychainStore: SecretStore {
    private let service: String

    public init(service: String) {
        self.service = service
    }

    private func base(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func load(_ account: String) -> Data? {
        var result: AnyObject?
        var q = base(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        return status == errSecSuccess ? result as? Data : nil
    }

    public func save(_ data: Data, _ account: String) throws {
        delete(account)
        var q = base(account)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func delete(_ account: String) {
        SecItemDelete(base(account) as CFDictionary)
    }
}
