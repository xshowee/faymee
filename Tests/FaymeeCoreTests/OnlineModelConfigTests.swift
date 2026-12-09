import Foundation
import Testing
@testable import FaymeeCore

@Suite struct CredentialStoreTests {
    @Test func 未写入时返回空字符串_写入可覆盖_写入空字符串会清除() throws {
        let store = InMemoryCredentialStore()

        for slot in CredentialSlot.allCases {
            #expect(store.string(for: slot) == "")
        }

        try store.setString("sk-dash-1", for: .dashScope)
        #expect(store.string(for: .dashScope) == "sk-dash-1")
        #expect(store.string(for: .openAI) == "")

        try store.setString("sk-dash-2", for: .dashScope)
        #expect(store.string(for: .dashScope) == "sk-dash-2")

        try store.setString("", for: .dashScope)
        #expect(store.string(for: .dashScope) == "")
    }
}

@Suite struct OnlineProviderMetadataTests {
    @Test func 转写服务商预设元数据与槽位正确() {
        #expect(OnlineTranscriptionProvider.dashScope.providerID == "dashscope")
        #expect(OnlineTranscriptionProvider.dashScope.defaultModel == "qwen3-asr-flash-filetrans")
        #expect(OnlineTranscriptionProvider.dashScope.suggestedModels == [
            "qwen3-asr-flash-filetrans", "fun-asr", "paraformer-v2",
        ])
        #expect(OnlineTranscriptionProvider.dashScope.credentialSlot == .dashScope)
        #expect(OnlineTranscriptionProvider.dashScope.requiresHTTPS)
        #expect(OnlineTranscriptionProvider.dashScope.requiresAPIKey)

        // 百炼原生接口：没有默认地址（只在兼容网关上实测过），Key 单独存，不和官方百炼互相覆盖
        let native = OnlineTranscriptionProvider.dashScopeNative
        #expect(native.providerID == "dashscope-native")
        #expect(native.defaultBaseURL == "")
        #expect(native.defaultModel == "qwen-audio-3.0-asr-flash")
        #expect(native.credentialSlot == .dashScopeNative)
        #expect(native.credentialSlot != OnlineTranscriptionProvider.dashScope.credentialSlot)
        #expect(!native.requiresHTTPS)
        #expect(native.requiresAPIKey)

        #expect(OnlineTranscriptionProvider.openAI.providerID == "openai")
        #expect(OnlineTranscriptionProvider.openAI.defaultModel == "gpt-transcribe")
        #expect(OnlineTranscriptionProvider.openAI.credentialSlot == .openAI)

        #expect(OnlineTranscriptionProvider.groq.providerID == "groq")
        #expect(OnlineTranscriptionProvider.groq.defaultModel == "whisper-large-v3-turbo")
        #expect(OnlineTranscriptionProvider.groq.credentialSlot == .groq)

        #expect(OnlineTranscriptionProvider.custom.providerID == "openai-compatible")
        #expect(OnlineTranscriptionProvider.custom.defaultBaseURL == "")
        #expect(OnlineTranscriptionProvider.custom.defaultModel == "")
        #expect(OnlineTranscriptionProvider.custom.suggestedModels.isEmpty)
        #expect(OnlineTranscriptionProvider.custom.credentialSlot == .customTranscription)
        #expect(!OnlineTranscriptionProvider.custom.requiresHTTPS)
        #expect(!OnlineTranscriptionProvider.custom.requiresAPIKey)
    }

    @Test func 纪要服务商预设协议与共享槽位正确() {
        #expect(OnlineMinutesProvider.deepSeek.protocolKind == .openAICompatible)
        #expect(OnlineMinutesProvider.dashScope.protocolKind == .openAICompatible)
        #expect(OnlineMinutesProvider.openAI.protocolKind == .openAICompatible)
        #expect(OnlineMinutesProvider.anthropic.protocolKind == .anthropic)
        #expect(OnlineMinutesProvider.gemini.protocolKind == .gemini)
        #expect(OnlineMinutesProvider.custom.protocolKind == .openAICompatible)

        // 阿里云百炼和 OpenAI 在转写和纪要两侧共用同一钥匙串槽位
        #expect(OnlineMinutesProvider.dashScope.credentialSlot == OnlineTranscriptionProvider.dashScope.credentialSlot)
        #expect(OnlineMinutesProvider.openAI.credentialSlot == OnlineTranscriptionProvider.openAI.credentialSlot)
        // 自定义两侧槽位隔离且允许免密与 http
        #expect(OnlineMinutesProvider.custom.credentialSlot != OnlineTranscriptionProvider.custom.credentialSlot)
        #expect(!OnlineMinutesProvider.custom.requiresHTTPS)
        #expect(!OnlineMinutesProvider.custom.requiresAPIKey)
    }
}

@Suite struct OnlineEndpointConfigTests {
    @Test func 内置预设强制HTTPS并校验模型与密钥() {
        let httpConfig = OnlineEndpointConfig(
            baseURL: "http://api.openai.com/v1",
            model: "gpt-transcribe",
            apiKey: "sk-test",
            requiresHTTPS: true,
            requiresAPIKey: true,
            providerID: "openai"
        )
        #expect(httpConfig.urlValidationError != nil)
        #expect(httpConfig.plaintextHTTPWarning == nil)
        #expect(!httpConfig.isReady)
        #expect(throws: OnlineAPIError.invalidConfiguration(httpConfig.urlValidationError!)) {
            try httpConfig.validateReady()
        }

        let missingKey = OnlineEndpointConfig(
            baseURL: "https://api.openai.com/v1",
            model: "gpt-transcribe",
            apiKey: "   ",
            requiresHTTPS: true,
            requiresAPIKey: true,
            providerID: "openai"
        )
        #expect(missingKey.urlValidationError == nil)
        #expect(!missingKey.isReady)

        let missingModel = OnlineEndpointConfig(
            baseURL: "https://api.openai.com/v1",
            model: "",
            apiKey: "sk-test",
            requiresHTTPS: true,
            requiresAPIKey: true,
            providerID: "openai"
        )
        #expect(!missingModel.isReady)

        let ready = OnlineEndpointConfig(
            baseURL: " https://api.openai.com/v1 ",
            model: " gpt-transcribe ",
            apiKey: " sk-test ",
            requiresHTTPS: true,
            requiresAPIKey: true,
            providerID: "openai"
        )
        #expect(ready.urlValidationError == nil)
        #expect(ready.isReady)
        #expect(ready.sourceIdentifier == "openai/gpt-transcribe")
    }

    @Test func sourceIdentifier在模型为空时只返回providerID不带斜杠() {
        let emptyModel = OnlineEndpointConfig(
            baseURL: "https://api.openai.com/v1",
            model: "",
            apiKey: "sk-test",
            requiresHTTPS: true,
            requiresAPIKey: true,
            providerID: "openai"
        )
        #expect(emptyModel.sourceIdentifier == "openai")

        let whitespaceModel = OnlineEndpointConfig(
            baseURL: "http://localhost:8000/v1",
            model: "   ",
            apiKey: "",
            requiresHTTPS: false,
            requiresAPIKey: false,
            providerID: "openai-compatible"
        )
        #expect(whitespaceModel.sourceIdentifier == "openai-compatible")
    }

    @Test func 无效URL被拦截() {
        for bad in ["", "   ", "api.openai.com/v1", "ftp://example.com/v1", "https://", "http:///v1", "https://bad host/v1"] {
            let config = OnlineEndpointConfig(
                baseURL: bad,
                model: "whisper-1",
                apiKey: "",
                requiresHTTPS: false,
                requiresAPIKey: false,
                providerID: "openai-compatible"
            )
            #expect(config.urlValidationError != nil, "expected error for \(bad)")
            #expect(!config.isReady)
        }
    }

    @Test func 自定义允许HTTP且仅对非本机回环返回明文风险提示() {
        for loopback in [
            "http://localhost:8000/v1",
            "http://LOCALHOST:8000/v1",
            "http://127.0.0.1:8000/v1",
            "http://[::1]:8000/v1",
            "https://192.168.1.20:8443/v1",
        ] {
            let config = OnlineEndpointConfig(
                baseURL: loopback,
                model: "whisper-large-v3",
                apiKey: "",
                requiresHTTPS: false,
                requiresAPIKey: false,
                providerID: "openai-compatible"
            )
            #expect(config.urlValidationError == nil, "unexpected error for \(loopback)")
            #expect(config.plaintextHTTPWarning == nil, "unexpected warning for \(loopback)")
            #expect(config.isReady)
        }

        for remotePlaintext in [
            "http://192.168.1.20:8000/v1",
            "http://whisper-node.tailnet.ts.net:8000/v1",
        ] {
            let config = OnlineEndpointConfig(
                baseURL: remotePlaintext,
                model: "whisper-large-v3",
                apiKey: "",
                requiresHTTPS: false,
                requiresAPIKey: false,
                providerID: "openai-compatible"
            )
            #expect(config.urlValidationError == nil)
            #expect(config.plaintextHTTPWarning != nil, "expected plaintext warning for \(remotePlaintext)")
            #expect(config.isReady)
            #expect(config.sourceIdentifier == "openai-compatible/whisper-large-v3")
        }
    }
}

@MainActor
@Suite struct OnlineModelSettingsTests {
    private func withIsolatedDefaults(_ body: (UserDefaults, InMemoryCredentialStore) throws -> Void) rethrows {
        let suiteName = "com.faymee.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let credentials = InMemoryCredentialStore()
        try body(defaults, credentials)
    }

    @Test func 默认保持本机模式_转写与纪要各自独立持久化() {
        withIsolatedDefaults { defaults, credentials in
            let settings = OnlineModelSettings(defaults: defaults, credentials: credentials)
            #expect(settings.transcriptionMode == .local)
            #expect(settings.minutesMode == .local)
            #expect(settings.transcriptionProvider == .dashScope)
            #expect(settings.minutesProvider == .deepSeek)

            settings.transcriptionMode = .online
            settings.transcriptionProvider = .openAI
            #expect(settings.minutesMode == .local)

            let reloaded = OnlineModelSettings(defaults: defaults, credentials: credentials)
            #expect(reloaded.transcriptionMode == .online)
            #expect(reloaded.minutesMode == .local)
            #expect(reloaded.transcriptionProvider == .openAI)
            #expect(reloaded.minutesProvider == .deepSeek)

            reloaded.minutesMode = .online
            reloaded.minutesProvider = .anthropic
            let reloadedAgain = OnlineModelSettings(defaults: defaults, credentials: credentials)
            #expect(reloadedAgain.transcriptionMode == .online)
            #expect(reloadedAgain.minutesMode == .online)
            #expect(reloadedAgain.minutesProvider == .anthropic)
        }
    }

    @Test func 转写与纪要的在线配置各存各的Key_同一服务商也不共用() {
        withIsolatedDefaults { defaults, credentials in
            let settings = OnlineModelSettings(defaults: defaults, credentials: credentials)

            settings.transcriptionProvider = .dashScope
            settings.transcriptionAPIKey = "sk-dash-transcription"
            settings.minutesProvider = .dashScope
            #expect(settings.minutesAPIKey == "")
            #expect(!settings.activeMinutesConfig.isReady)
            settings.minutesAPIKey = "sk-dash-minutes"
            #expect(settings.transcriptionAPIKey == "sk-dash-transcription")

            // 自定义可留空就绪
            settings.minutesProvider = .custom
            settings.minutesBaseURL = "http://localhost:11434/v1"
            settings.minutesModel = "qwen2.5:14b"
            #expect(settings.activeMinutesConfig.isReady)

            let reloaded = OnlineModelSettings(defaults: defaults, credentials: credentials)
            #expect(reloaded.transcriptionAPIKey == "sk-dash-transcription")
            #expect(reloaded.minutesProvider == .custom)
            #expect(reloaded.minutesBaseURL == "http://localhost:11434/v1")
            #expect(reloaded.minutesAPIKey == "")
        }
    }

    @Test func 配置变化时触发onChange回调_未变化时不重复触发() {
        withIsolatedDefaults { defaults, credentials in
            let settings = OnlineModelSettings(defaults: defaults, credentials: credentials)
            var changeCount = 0
            settings.onChange = { changeCount += 1 }

            // 赋相同默认值不触发
            settings.transcriptionMode = .local
            settings.transcriptionBaseURL = OnlineTranscriptionProvider.dashScope.defaultBaseURL
            #expect(changeCount == 0)

            settings.transcriptionMode = .online
            settings.transcriptionProvider = .openAI
            settings.transcriptionBaseURL = "https://custom-openai.example.com/v1"
            settings.transcriptionModel = "whisper-1"
            settings.transcriptionAPIKey = "sk-123"
            settings.minutesMode = .online
            settings.minutesProvider = .anthropic
            settings.minutesBaseURL = "https://custom-anthropic.example.com/v1"
            settings.minutesModel = "claude-haiku-4-5"
            settings.minutesAPIKey = "sk-ant-123"
            #expect(changeCount == 10)

            settings.transcription.add(provider: .groq)
            settings.transcription.select(settings.transcription.profiles[0].id)
            #expect(changeCount == 12)
        }
    }

    @Test func Key在初始化时载入_之后读取不再查钥匙串_相同值不重复写() {
        let suiteName = "com.faymee.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let spy = SpyCredentialStore([CredentialSlot.dashScope.rawValue: "sk-dash-init"])
        let settings = OnlineModelSettings(defaults: defaults, credentials: spy)
        let readsAfterInit = spy.totalReads

        for _ in 0..<5 {
            _ = settings.transcriptionAPIKey
            _ = settings.minutesAPIKey
            _ = settings.activeTranscriptionConfig
            _ = settings.activeMinutesConfig
        }
        #expect(spy.totalReads == readsAfterInit)
        #expect(settings.transcriptionAPIKey == "sk-dash-init")

        let writesBefore = spy.totalWrites
        settings.transcriptionAPIKey = "sk-dash-updated"
        settings.transcriptionAPIKey = "sk-dash-updated"
        #expect(spy.totalWrites == writesBefore + 1)
        #expect(spy.totalReads == readsAfterInit)

        // 重新启动：只读配置自己的账号，不再读旧槽位
        let reloadSpyReads = spy.totalReads
        let reloaded = OnlineModelSettings(defaults: defaults, credentials: spy)
        #expect(reloaded.transcriptionAPIKey == "sk-dash-updated")
        let reads = spy.readAccounts.suffix(spy.totalReads - reloadSpyReads)
        #expect(reads.allSatisfy { $0.hasPrefix("profile-") })
    }

    @Test func 钥匙串写入失败的错误按配置隔离() {
        let suiteName = "com.faymee.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let spy = SpyCredentialStore()
        let settings = OnlineModelSettings(defaults: defaults, credentials: spy)

        spy.failsWrites = true
        settings.transcriptionAPIKey = "sk-bad"
        #expect(settings.transcriptionCredentialError != nil)
        #expect(settings.transcriptionAPIKey == "")
        #expect(settings.minutesCredentialError == nil)

        // 换到另一套配置：只显示那套的错误
        let failed = settings.transcription.activeID
        spy.failsWrites = false
        settings.transcription.add(provider: .openAI)
        #expect(settings.transcriptionCredentialError == nil)
        settings.transcription.select(failed)
        #expect(settings.transcriptionCredentialError != nil)

        settings.transcriptionAPIKey = "sk-recovered"
        #expect(settings.transcriptionCredentialError == nil)
        #expect(settings.transcriptionAPIKey == "sk-recovered")
    }
}

/// 记录读写次数、可让写入失败的凭据存储
final class SpyCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String]
    private var reads: [String] = []
    private var writes: [String] = []
    private var failing = false
    private var failingReads = false

    init(_ initial: [String: String] = [:]) {
        self.storage = initial
    }

    var totalReads: Int { lock.withLock { reads.count } }
    var readAccounts: [String] { lock.withLock { reads } }
    var totalWrites: Int { lock.withLock { writes.count } }
    var failsWrites: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    /// 读钥匙串失败（锁着、拒绝访问）：lookup 报 failed，string 给空
    var failsReads: Bool {
        get { lock.withLock { failingReads } }
        set { lock.withLock { failingReads = newValue } }
    }

    func lookup(account: String) -> CredentialLookup {
        if failsReads {
            lock.withLock { reads.append(account) }
            return .failed("locked")
        }
        let value = string(forAccount: account)
        return value.isEmpty ? .notFound : .found(value)
    }

    func string(forAccount account: String) -> String {
        lock.withLock {
            reads.append(account)
            return failingReads ? "" : storage[account] ?? ""
        }
    }

    func setString(_ value: String, forAccount account: String) throws {
        try lock.withLock {
            writes.append(account)
            if failing { throw CredentialStoreError.keychainStatus(-25299) }
            if value.isEmpty {
                storage.removeValue(forKey: account)
            } else {
                storage[account] = value
            }
        }
    }
}
