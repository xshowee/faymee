import Foundation
import Observation

/// 在线服务商的共性：转写、纪要两组在线配置共用
public protocol OnlineProviderKind: RawRepresentable, CaseIterable, Hashable, Sendable where RawValue == String {
    var displayName: String { get }
    var providerID: String { get }
    var defaultBaseURL: String { get }
    var defaultModel: String { get }
    var suggestedModels: [String] { get }
    var requiresHTTPS: Bool { get }
    var requiresAPIKey: Bool { get }
    /// 改用在线配置之前，这个服务商的 Key 存在哪个钥匙串槽位。只在迁移时读
    var credentialSlot: CredentialSlot { get }
}

extension OnlineTranscriptionProvider: OnlineProviderKind {}
extension OnlineMinutesProvider: OnlineProviderKind {}

/// 一套在线配置（见 GLOSSARY）：名字、服务商、接口地址、模型；Key 在钥匙串里，按 `id` 存
public struct OnlineProfile<Provider: OnlineProviderKind>: Identifiable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var provider: Provider
    public var baseURL: String
    public var model: String
    /// 迁移时 Key 没能复制到这套配置名下：仍从这个旧槽位读，下次启动再试
    var legacySlot: CredentialSlot?

    /// 这套配置的 Key 在钥匙串里的账号
    var credentialAccount: String { "profile-\(id.uuidString)" }
}

/// 一组在线配置（会后转写一组、纪要一组）：有序列表 + 当前选中的一套，持久化在 UserDefaults，Key 在钥匙串。
///
/// - 任何时候至少一套
/// - 第一次用（列表的键不存在）时从旧的「按服务商记忆」设置迁移，见 `migrateLegacy`
/// - 改服务商时接口地址、模型换成新服务商的默认值，Key 清空：不把这家的 Key 发给另一家
@MainActor @Observable
public final class OnlineProfileGroup<Provider: OnlineProviderKind> {
    public private(set) var profiles: [OnlineProfile<Provider>]
    public private(set) var activeID: UUID
    /// 各套配置的 Key（启动时读一次，之后只写）
    private var keys: [UUID: String]
    private var credentialErrors: [UUID: String] = [:]
    /// 认不出服务商的配置（更新的版本存的）：不显示、不用，原样留着，存盘时一起写回
    @ObservationIgnored private var unrecognized: [Stored] = []

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let credentials: any CredentialStore
    @ObservationIgnored private let scope: String

    /// - Parameters:
    ///   - scope: `transcription` 或 `minutes`，决定 UserDefaults 键名（与旧设置的键名一致，迁移要读）
    ///   - fallbackProvider: 新装、旧设置里也没有选过服务商时用的服务商
    init(scope: String, defaults: UserDefaults, credentials: any CredentialStore, fallbackProvider: Provider) {
        self.scope = scope
        self.defaults = defaults
        self.credentials = credentials

        var stored: [OnlineProfile<Provider>]?
        var unrecognized: [Stored] = []
        var keys: [UUID: String] = [:]
        if let data = defaults.data(forKey: Self.profilesKey(scope)) {
            (stored, unrecognized) = Self.decode(data)
        }

        var profiles: [OnlineProfile<Provider>]
        if let stored {
            profiles = stored
            // 上次迁移没复制成的 Key：再试一次，成了（或旧槽位确实没有）就改从配置自己的账号读
            for index in profiles.indices {
                guard let slot = profiles[index].legacySlot else { continue }
                if Self.copyLegacyKey(from: slot, to: profiles[index].credentialAccount, credentials: credentials) {
                    profiles[index].legacySlot = nil
                }
            }
        } else {
            profiles = Self.migrateLegacy(scope: scope, defaults: defaults, credentials: credentials,
                                          fallbackProvider: fallbackProvider)
        }
        if profiles.isEmpty {
            // 存的配置都认不出（更新的版本存的服务商）或存坏了：认不出的原样留着，另给一套能用的
            profiles = [Self.makeProfile(provider: fallbackProvider, name: fallbackProvider.displayName)]
        }
        for profile in profiles {
            keys[profile.id] = profile.legacySlot.map { credentials.string(for: $0) }
                ?? credentials.string(forAccount: profile.credentialAccount)
        }

        let savedActive = defaults.string(forKey: Self.activeKey(scope)).flatMap(UUID.init(uuidString:))
        let legacyProvider = defaults.string(forKey: Self.legacyProviderKey(scope)).flatMap(Provider.init(rawValue:))
        self.activeID = profiles.first { $0.id == savedActive }?.id
            ?? profiles.first { $0.provider == legacyProvider }?.id
            ?? profiles[0].id
        self.profiles = profiles
        self.keys = keys
        self.unrecognized = unrecognized
        save()
    }

    // MARK: - 当前这套

    public var active: OnlineProfile<Provider> {
        profiles.first { $0.id == activeID } ?? profiles[0]
    }

    public var name: String {
        get { active.name }
        set { update { $0.name = newValue } }
    }

    public var baseURL: String {
        get { active.baseURL }
        set { update { $0.baseURL = newValue } }
    }

    public var model: String {
        get { active.model }
        set { update { $0.model = newValue } }
    }

    /// 换服务商：地址、模型换成新服务商的默认值，Key 清空。名字还是旧服务商的默认名时跟着换
    public var provider: Provider {
        get { active.provider }
        set {
            let old = active
            guard newValue != old.provider else { return }
            let renames = Self.isDefaultName(old.name, of: old.provider)
            update {
                $0.provider = newValue
                $0.baseURL = newValue.defaultBaseURL
                $0.model = newValue.defaultModel
                if renames { $0.name = uniqueName(newValue.displayName, excluding: old.id) }
            }
            apiKey = ""
        }
    }

    public var apiKey: String {
        get { keys[activeID] ?? "" }
        set { setKey(newValue, for: active) }
    }

    /// 当前这套的 Key 写钥匙串失败时的说明
    public var credentialError: String? { credentialErrors[activeID] }

    public var config: OnlineEndpointConfig {
        let profile = active
        return OnlineEndpointConfig(
            baseURL: profile.baseURL,
            model: profile.model,
            apiKey: keys[profile.id] ?? "",
            requiresHTTPS: profile.provider.requiresHTTPS,
            requiresAPIKey: profile.provider.requiresAPIKey,
            providerID: profile.provider.providerID
        )
    }

    // MARK: - 增删选

    public func select(_ id: UUID) {
        guard id != activeID, profiles.contains(where: { $0.id == id }) else { return }
        activeID = id
        save()
        onChange?()
    }

    /// 新建一套并选中：用这个服务商的默认地址和模型，Key 空，名字用服务商名（重名加序号）
    public func add(provider: Provider) {
        let profile = Self.makeProfile(provider: provider, name: uniqueName(provider.displayName))
        profiles.append(profile)
        keys[profile.id] = ""
        activeID = profile.id
        save()
        onChange?()
    }

    /// 复制当前这套（含 Key）并选中，名字加「副本」
    public func duplicateActive() {
        let source = active
        let copy = OnlineProfile(id: UUID(), name: uniqueName(source.name + " 副本"), provider: source.provider,
                             baseURL: source.baseURL, model: source.model)
        let index = profiles.firstIndex { $0.id == source.id }.map { $0 + 1 } ?? profiles.endIndex
        profiles.insert(copy, at: index)
        keys[copy.id] = ""
        activeID = copy.id
        setKey(keys[source.id] ?? "", for: copy, notify: false)
        save()
        onChange?()
    }

    public var canDelete: Bool { profiles.count > 1 }

    /// 删掉当前这套（连同它的 Key），改选相邻的一套。只剩一套时不删
    public func deleteActive() {
        guard canDelete, let index = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        let removed = profiles.remove(at: index)
        try? credentials.setString("", forAccount: removed.credentialAccount)
        keys[removed.id] = nil
        credentialErrors[removed.id] = nil
        activeID = profiles[min(index, profiles.count - 1)].id
        save()
        onChange?()
    }

    // MARK: - 内部

    private func update(_ change: (inout OnlineProfile<Provider>) -> Void) {
        guard let index = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        var profile = profiles[index]
        change(&profile)
        guard profile != profiles[index] else { return }
        profiles[index] = profile
        save()
        onChange?()
    }

    private func setKey(_ value: String, for profile: OnlineProfile<Provider>, notify: Bool = true) {
        let isMigrated = profile.legacySlot == nil
        guard (keys[profile.id] ?? "") != value || !isMigrated else { return }
        do {
            try credentials.setString(value, forAccount: profile.credentialAccount)
            keys[profile.id] = value
            credentialErrors[profile.id] = nil
            if let index = profiles.firstIndex(where: { $0.id == profile.id }), !isMigrated {
                profiles[index].legacySlot = nil
                save()
            }
            if notify { onChange?() }
        } catch {
            credentialErrors[profile.id] = error.localizedDescription
        }
    }

    private func uniqueName(_ base: String, excluding: UUID? = nil) -> String {
        let taken = Set(profiles.filter { $0.id != excluding }.map(\.name))
        guard taken.contains(base) else { return base }
        var n = 2
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    private func save() {
        defaults.set(Self.encode(profiles, keeping: unrecognized), forKey: Self.profilesKey(scope))
        defaults.set(activeID.uuidString, forKey: Self.activeKey(scope))
    }

    /// 服务商名，或服务商名加空格加序号（新建时重名自动加的）
    private static func isDefaultName(_ name: String, of provider: Provider) -> Bool {
        let base = provider.displayName
        guard name != base else { return true }
        guard name.hasPrefix(base + " ") else { return false }
        let suffix = name.dropFirst(base.count + 1)
        return !suffix.isEmpty && suffix.allSatisfy(\.isASCII) && suffix.allSatisfy(\.isNumber)
    }

    /// 旧槽位的 Key 复制到配置自己的账号。旧槽位没有 Key 也算完成；读或写失败返回 false（下次再试）
    private static func copyLegacyKey(from slot: CredentialSlot, to account: String,
                                      credentials: any CredentialStore) -> Bool {
        switch credentials.lookup(account: slot.rawValue) {
        case .notFound: true
        case .failed: false
        case let .found(key): (try? credentials.setString(key, forAccount: account)) != nil
        }
    }

    private static func makeProfile(provider: Provider, name: String) -> OnlineProfile<Provider> {
        OnlineProfile(id: UUID(), name: name, provider: provider,
                      baseURL: provider.defaultBaseURL, model: provider.defaultModel)
    }

    // MARK: - 迁移

    /// 旧设置按服务商记忆：每个服务商存过地址或模型、旧槽位里有 Key（或读不出来，不能当没有）、
    /// 或是当时选中的服务商，就成一套配置，名字用服务商名，顺序同服务商列表。
    /// Key 复制到配置自己的账号；读或复制失败的记下旧槽位，仍从那里读、下次启动再试。
    /// 旧的键和槽位都不删（降级还能用）
    static func migrateLegacy(scope: String, defaults: UserDefaults, credentials: any CredentialStore,
                              fallbackProvider: Provider) -> [OnlineProfile<Provider>] {
        let selected = defaults.string(forKey: legacyProviderKey(scope)).flatMap(Provider.init(rawValue:))
            ?? fallbackProvider
        var profiles: [OnlineProfile<Provider>] = []
        for provider in Provider.allCases {
            let baseURL = defaults.string(forKey: legacyPresetKey(scope, provider, "baseURL"))
            let model = defaults.string(forKey: legacyPresetKey(scope, provider, "model"))
            let lookup = credentials.lookup(account: provider.credentialSlot.rawValue)
            guard baseURL != nil || model != nil || lookup != .notFound || provider == selected else { continue }
            var profile = OnlineProfile(id: UUID(), name: provider.displayName, provider: provider,
                                        baseURL: baseURL ?? provider.defaultBaseURL,
                                        model: model ?? provider.defaultModel)
            if !copyLegacyKey(from: provider.credentialSlot, to: profile.credentialAccount, credentials: credentials) {
                profile.legacySlot = provider.credentialSlot
            }
            profiles.append(profile)
        }
        return profiles
    }

    // MARK: - 存储格式

    private struct Stored: Codable {
        var id: UUID
        var name: String
        var provider: String
        var baseURL: String
        var model: String
        var legacySlot: String?
    }

    private static func encode(_ profiles: [OnlineProfile<Provider>], keeping unrecognized: [Stored]) -> Data {
        let stored = profiles.map {
            Stored(id: $0.id, name: $0.name, provider: $0.provider.rawValue, baseURL: $0.baseURL, model: $0.model,
                   legacySlot: $0.legacySlot?.rawValue)
        }
        return (try? JSONEncoder().encode(stored + unrecognized)) ?? Data("[]".utf8)
    }

    /// 认得的配置，和认不出服务商的原始条目。整份解不开时都为空（不会因此重新迁移）
    private static func decode(_ data: Data) -> ([OnlineProfile<Provider>], [Stored]) {
        guard let stored = try? JSONDecoder().decode([Stored].self, from: data) else { return ([], []) }
        var known: [OnlineProfile<Provider>] = []
        var unknown: [Stored] = []
        for item in stored {
            if let provider = Provider(rawValue: item.provider) {
                known.append(OnlineProfile(id: item.id, name: item.name, provider: provider, baseURL: item.baseURL,
                                           model: item.model,
                                           legacySlot: item.legacySlot.flatMap(CredentialSlot.init(rawValue:))))
            } else {
                unknown.append(item)
            }
        }
        return (known, unknown)
    }

    static func profilesKey(_ scope: String) -> String { "online.\(scope).profiles" }
    static func activeKey(_ scope: String) -> String { "online.\(scope).activeProfile" }
    static func legacyProviderKey(_ scope: String) -> String { "online.\(scope).provider" }
    static func legacyPresetKey(_ scope: String, _ provider: Provider, _ field: String) -> String {
        "online.\(scope).preset.\(provider.rawValue).\(field)"
    }
}
