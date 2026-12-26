import Foundation
import Security

/// 凭据类型：会话密码、私钥口令。两者都只存放在钥匙串（或测试用内存存储）中。
public enum CredentialKind: String, CaseIterable, Sendable {
    case password
    case keyPassphrase
}

/// 凭据错误。
public enum CredentialError: Error, LocalizedError, Equatable {
    case keychain(OSStatus)
    case invalidSecret(String)

    public var errorDescription: String? {
        switch self {
        case .keychain(let status):
            return "钥匙串错误（OSStatus \(status)）"
        case .invalidSecret(let message):
            return "凭据无效: \(message)"
        }
    }
}

/// 凭据存储抽象：以会话路径主键关联秘密，不与会话 TSV/INI 混存。
public protocol CredentialStore {
    /// 写入或覆盖凭据。
    func setSecret(_ secret: String, kind: CredentialKind, forSession sessionKey: String) throws
    /// 读取凭据；不存在返回 nil。
    func secret(kind: CredentialKind, forSession sessionKey: String) throws -> String?
    /// 删除单个凭据；不存在时静默成功。
    func removeSecret(kind: CredentialKind, forSession sessionKey: String) throws
    /// 删除该会话的全部凭据。
    func removeAll(forSession sessionKey: String) throws
}

public extension CredentialStore {
    func removeAll(forSession sessionKey: String) throws {
        for kind in CredentialKind.allCases {
            try removeSecret(kind: kind, forSession: sessionKey)
        }
    }
}

/// macOS 钥匙串实现：`kSecClassGenericPassword`，service 固定、account 为 `kind#sessionKey`。
public struct KeychainCredentialStore: CredentialStore {
    public let service: String
    public let accessibility: CFString

    /// 默认 service 与可访问性（解锁后可用）。
    public init(service: String = "com.macxterm.credentials",
                accessibility: CFString = kSecAttrAccessibleAfterFirstUnlock) {
        self.service = service
        self.accessibility = accessibility
    }

    private func account(kind: CredentialKind, sessionKey: String) -> String {
        "\(kind.rawValue)#\(sessionKey)"
    }

    private func baseQuery(kind: CredentialKind, sessionKey: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account(kind: kind, sessionKey: sessionKey)]
    }

    public func setSecret(_ secret: String, kind: CredentialKind, forSession sessionKey: String) throws {
        guard !sessionKey.isEmpty else { throw CredentialError.invalidSecret("会话主键为空") }
        let value = Data(secret.utf8)
        let query = baseQuery(kind: kind, sessionKey: sessionKey)
        var status = SecItemCopyMatching(query as CFDictionary, nil)
        if status == errSecSuccess {
            status = SecItemUpdate(query as CFDictionary,
                                   [kSecValueData as String: value] as CFDictionary)
            if status != errSecSuccess { throw CredentialError.keychain(status) }
            return
        }
        guard status == errSecItemNotFound else { throw CredentialError.keychain(status) }
        var add = query
        add[kSecValueData as String] = value
        add[kSecAttrAccessible as String] = accessibility
        status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
    }

    public func secret(kind: CredentialKind, forSession sessionKey: String) throws -> String? {
        guard !sessionKey.isEmpty else { return nil }
        var query = baseQuery(kind: kind, sessionKey: sessionKey)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CredentialError.keychain(status) }
        guard let data = result as? Data else { throw CredentialError.invalidSecret("钥匙串返回数据无效") }
        guard let text = String(data: data, encoding: .utf8) else {
            throw CredentialError.invalidSecret("钥匙串数据不是 UTF-8 文本")
        }
        return text
    }

    public func removeSecret(kind: CredentialKind, forSession sessionKey: String) throws {
        let status = SecItemDelete(baseQuery(kind: kind, sessionKey: sessionKey) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialError.keychain(status)
        }
    }
}

/// 内存实现：单元测试与临时会话使用；不触碰真实钥匙串。
public final class MemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init() {}

    private func key(_ kind: CredentialKind, _ sessionKey: String) -> String {
        "\(kind.rawValue)#\(sessionKey)"
    }

    public func setSecret(_ secret: String, kind: CredentialKind, forSession sessionKey: String) throws {
        guard !sessionKey.isEmpty else { throw CredentialError.invalidSecret("会话主键为空") }
        lock.lock()
        storage[key(kind, sessionKey)] = secret
        lock.unlock()
    }

    public func secret(kind: CredentialKind, forSession sessionKey: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key(kind, sessionKey)]
    }

    public func removeSecret(kind: CredentialKind, forSession sessionKey: String) throws {
        lock.lock()
        storage.removeValue(forKey: key(kind, sessionKey))
        lock.unlock()
    }

    public func removeAll(forSession sessionKey: String) throws {
        lock.lock()
        for kind in CredentialKind.allCases {
            storage.removeValue(forKey: key(kind, sessionKey))
        }
        lock.unlock()
    }
}
