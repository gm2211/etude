import Foundation
import Security

/// Generic-password Keychain items, one per record key (the item's account), under one service.
/// Items are readable after first unlock and never leave this device.
public struct KeychainSecretStore: BYOSSecretStore {
    public let service: String
    public let accessGroup: String?

    public init(service: String = "app.chesslens.etude.byos", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    private func base(_ key: String) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        return q
    }

    private static func failure() -> BYOSError {
        BYOSError(code: "storage-unavailable", message: "Credentials could not be read or saved in the Keychain.")
    }

    public func get(_ key: String) async throws -> String? {
        var q = base(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data, let value = String(data: data, encoding: .utf8) else { throw Self.failure() }
        return value
    }

    public func set(_ key: String, _ value: String) async throws {
        let data = Data(value.utf8)
        let update: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(base(key) as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = base(key)
            add.merge(update) { $1 }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Self.failure() }
    }

    public func delete(_ key: String) async throws {
        let status = SecItemDelete(base(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Self.failure() }
    }
}

/// A process-local store for tests and previews.
public struct InMemorySecretStore: BYOSSecretStore {
    private let box: Locked<[String: String]>

    public init(_ initial: [String: String] = [:]) { box = Locked(initial) }

    public func get(_ key: String) async throws -> String? { box.withLock { $0[key] } }
    public func set(_ key: String, _ value: String) async throws { box.withLock { $0[key] = value } }
    public func delete(_ key: String) async throws { box.withLock { $0[key] = nil } }

    /// Every stored record (tests).
    public var snapshot: [String: String] { box.current }
}
