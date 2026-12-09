import Foundation
import Security

/// 在线服务商的 API Key 存储槽位。同平台跨能力（如阿里云百炼、OpenAI）共用槽位，自定义槽位按能力隔离
public enum CredentialSlot: String, CaseIterable, Hashable, Sendable {
    case dashScope = "dashscope"
    /// 百炼原生接口（自定义地址）多是公司网关，Key 与官方百炼不同，单独存
    case dashScopeNative = "dashscope-native"
    case openAI = "openai"
    case groq = "groq"
    case deepSeek = "deepseek"
    case anthropic = "anthropic"
    case gemini = "gemini"
    case customTranscription = "custom-transcription"
    case customMinutes = "custom-minutes"
}

/// 在线凭据存储抽象，按钥匙串账号读写。正式环境接 macOS Keychain，测试注入内存实现。
/// 在线配置的 Key 存在 `profile-<id>` 账号；`CredentialSlot` 是改用在线配置之前按服务商存的旧账号
public protocol CredentialStore: Sendable {
    func string(forAccount account: String) -> String
    func setString(_ value: String, forAccount account: String) throws
    /// 同 `string(forAccount:)`，但分得清「没有这一项」和「读失败了」（钥匙串锁着、拒绝访问）。
    /// 迁移旧 Key 时用：读失败不能当成没有 Key
    func lookup(account: String) -> CredentialLookup
}

/// 读一项凭据的结果
public enum CredentialLookup: Equatable, Sendable {
    case found(String)
    case notFound
    case failed(String)
}

extension CredentialStore {
    public func lookup(account: String) -> CredentialLookup {
        let value = string(forAccount: account)
        return value.isEmpty ? .notFound : .found(value)
    }

    public func string(for slot: CredentialSlot) -> String {
        string(forAccount: slot.rawValue)
    }

    public func setString(_ value: String, for slot: CredentialSlot) throws {
        try setString(value, forAccount: slot.rawValue)
    }
}

public enum CredentialStoreError: LocalizedError, Equatable, Sendable {
    case keychainStatus(OSStatus)

    public var errorDescription: String? {
        switch self {
        case let .keychainStatus(status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "钥匙串读写失败（\(status)）：\(message)"
            }
            return "钥匙串读写失败（\(status)）"
        }
    }
}

/// 基于 macOS Keychain 的凭据存储，写入空字符串时自动删除对应条目
public final class KeychainCredentialStore: CredentialStore, @unchecked Sendable {
    public let service: String
    private let lock = NSLock()

    public init(service: String = "com.faymee.online-credentials") {
        self.service = service
    }

    public func string(forAccount account: String) -> String {
        if case let .found(value) = lookup(account: account) { return value }
        return ""
    }

    public func lookup(account: String) -> CredentialLookup {
        lock.withLock {
            var query = baseQuery(for: account)
            query[kSecReturnData] = true
            query[kSecMatchLimit] = kSecMatchLimitOne
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            switch status {
            case errSecSuccess:
                guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
                    return .failed("钥匙串里的内容无法读取")
                }
                return value.isEmpty ? .notFound : .found(value)
            case errSecItemNotFound:
                return .notFound
            default:
                return .failed(CredentialStoreError.keychainStatus(status).localizedDescription)
            }
        }
    }

    public func setString(_ value: String, forAccount account: String) throws {
        try lock.withLock {
            let query = baseQuery(for: account)
            if value.isEmpty {
                let status = SecItemDelete(query as CFDictionary)
                if status != errSecSuccess && status != errSecItemNotFound {
                    throw CredentialStoreError.keychainStatus(status)
                }
                return
            }
            let data = Data(value.utf8)
            let updateStatus = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
            if updateStatus == errSecSuccess { return }
            if updateStatus != errSecItemNotFound {
                throw CredentialStoreError.keychainStatus(updateStatus)
            }
            var addQuery = query
            addQuery[kSecValueData] = data
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus != errSecSuccess {
                throw CredentialStoreError.keychainStatus(addStatus)
            }
        }
    }

    private func baseQuery(for account: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
    }
}

/// 内存凭据存储，供单元测试隔离 Keychain
public final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String]

    public init(_ initial: [CredentialSlot: String] = [:]) {
        self.storage = Dictionary(uniqueKeysWithValues: initial.map { ($0.key.rawValue, $0.value) })
    }

    public func string(forAccount account: String) -> String {
        lock.withLock { storage[account] ?? "" }
    }

    public func setString(_ value: String, forAccount account: String) throws {
        lock.withLock {
            if value.isEmpty {
                storage.removeValue(forKey: account)
            } else {
                storage[account] = value
            }
        }
    }

    /// 存着 Key 的账号（测试用）
    public var accounts: Set<String> {
        lock.withLock { Set(storage.keys) }
    }
}
