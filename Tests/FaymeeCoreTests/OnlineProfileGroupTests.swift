import Foundation
import Testing
@testable import FaymeeCore

@MainActor
@Suite struct OnlineProfileGroupTests {
    private func withDefaults(_ body: (UserDefaults) throws -> Void) rethrows {
        let suiteName = "com.faymee.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try body(defaults)
    }

    private func transcription(_ defaults: UserDefaults, _ credentials: any CredentialStore)
        -> OnlineProfileGroup<OnlineTranscriptionProvider> {
        OnlineProfileGroup(scope: "transcription", defaults: defaults, credentials: credentials,
                           fallbackProvider: .dashScope)
    }

    private func minutes(_ defaults: UserDefaults, _ credentials: any CredentialStore)
        -> OnlineProfileGroup<OnlineMinutesProvider> {
        OnlineProfileGroup(scope: "minutes", defaults: defaults, credentials: credentials, fallbackProvider: .deepSeek)
    }

    // MARK: - 增删选改

    @Test func 新装只有一套默认配置() {
        withDefaults { defaults in
            let group = transcription(defaults, InMemoryCredentialStore())
            #expect(group.profiles.count == 1)
            #expect(group.name == "阿里云百炼")
            #expect(group.provider == .dashScope)
            #expect(group.model == OnlineTranscriptionProvider.dashScope.defaultModel)
            #expect(!group.canDelete)
        }
    }

    @Test func 新建用服务商默认值_重名加序号_并选中() {
        withDefaults { defaults in
            let group = transcription(defaults, InMemoryCredentialStore())
            group.add(provider: .dashScopeNative)
            group.baseURL = "https://gateway.example.com/v1"
            group.add(provider: .dashScopeNative)
            #expect(group.profiles.map(\.name) == ["阿里云百炼", "百炼原生接口（自定义地址）", "百炼原生接口（自定义地址） 2"])
            #expect(group.activeID == group.profiles[2].id)
            #expect(group.baseURL == "")
            #expect(group.model == "qwen-audio-3.0-asr-flash")
            #expect(group.apiKey == "")
        }
    }

    @Test func 复制带上地址模型和Key_紧跟在原配置后面() {
        withDefaults { defaults in
            let store = InMemoryCredentialStore()
            let group = transcription(defaults, store)
            group.add(provider: .dashScopeNative)
            group.name = "网关"
            group.baseURL = "https://gateway.example.com/v1"
            group.apiKey = "sk-gateway"
            let source = group.activeID
            group.select(group.profiles[0].id)
            group.select(source)

            group.duplicateActive()
            group.model = "fun-asr"
            #expect(group.profiles.map(\.name) == ["阿里云百炼", "网关", "网关 副本"])
            #expect(group.baseURL == "https://gateway.example.com/v1")
            #expect(group.apiKey == "sk-gateway")
            #expect(group.config.isReady)
            // 原配置不受影响
            group.select(source)
            #expect(group.model == "qwen-audio-3.0-asr-flash")
        }
    }

    @Test func 改服务商换成新服务商默认值并清空Key_默认名跟着换_自定名不动() {
        withDefaults { defaults in
            let store = InMemoryCredentialStore()
            let group = transcription(defaults, store)
            group.baseURL = "https://dashscope-intl.aliyuncs.com/api/v1"
            group.apiKey = "sk-dash"
            let account = "profile-\(group.activeID.uuidString)"
            #expect(store.accounts.contains(account))

            group.provider = .openAI
            #expect(group.name == "OpenAI")
            #expect(group.baseURL == OnlineTranscriptionProvider.openAI.defaultBaseURL)
            #expect(group.model == OnlineTranscriptionProvider.openAI.defaultModel)
            #expect(group.apiKey == "")
            #expect(!store.accounts.contains(account))

            group.name = "我的 OpenAI"
            group.provider = .groq
            #expect(group.name == "我的 OpenAI")
        }
    }

    @Test func 删除连同Key_改选相邻的一套_只剩一套时不删() {
        withDefaults { defaults in
            let store = InMemoryCredentialStore()
            let group = transcription(defaults, store)
            group.add(provider: .openAI)
            group.apiKey = "sk-openai"
            group.add(provider: .groq)
            let groqID = group.activeID
            group.select(group.profiles[1].id)
            let removed = "profile-\(group.activeID.uuidString)"

            group.deleteActive()
            #expect(group.profiles.map(\.provider) == [.dashScope, .groq])
            #expect(group.activeID == groqID)
            #expect(!store.accounts.contains(removed))

            group.deleteActive()
            group.deleteActive()
            #expect(group.profiles.count == 1)
        }
    }

    @Test func 重新载入后列表顺序内容和选中都保持() {
        withDefaults { defaults in
            let store = InMemoryCredentialStore()
            let group = transcription(defaults, store)
            group.add(provider: .custom)
            group.name = "本地 whisper"
            group.baseURL = "http://192.168.1.10:8000/v1"
            group.model = "large-v3"
            group.apiKey = "local-key"
            group.add(provider: .groq)
            group.select(group.profiles[1].id)

            let reloaded = transcription(defaults, store)
            #expect(reloaded.profiles == group.profiles)
            #expect(reloaded.name == "本地 whisper")
            #expect(reloaded.apiKey == "local-key")
        }
    }

    // MARK: - 迁移

    @Test func 迁移_每个用过的服务商成一套_取存过的值_选中原来的服务商() {
        withDefaults { defaults in
            defaults.set("dashScopeNative", forKey: "online.transcription.provider")
            defaults.set("https://gateway.example.com/v1", forKey: "online.transcription.preset.dashScopeNative.baseURL")
            defaults.set("fun-asr", forKey: "online.transcription.preset.dashScopeNative.model")
            defaults.set("http://localhost:8000/v1/chat/completions", forKey: "online.transcription.preset.custom.baseURL")
            let store = InMemoryCredentialStore([.dashScopeNative: "sk-gateway", .groq: "sk-groq"])

            let group = transcription(defaults, store)
            #expect(group.profiles.map(\.provider) == [.dashScopeNative, .groq, .custom])
            #expect(group.profiles.map(\.name) == ["百炼原生接口（自定义地址）", "Groq", "自定义（OpenAI 兼容）"])
            #expect(group.provider == .dashScopeNative)
            #expect(group.baseURL == "https://gateway.example.com/v1")
            #expect(group.model == "fun-asr")
            #expect(group.apiKey == "sk-gateway")
            #expect(group.profiles[1].model == OnlineTranscriptionProvider.groq.defaultModel)
            #expect(group.profiles[2].model == "")
        }
    }

    @Test func 迁移_转写和纪要共用的百炼Key两边各复制一份() {
        withDefaults { defaults in
            defaults.set("dashScope", forKey: "online.transcription.provider")
            defaults.set("dashScope", forKey: "online.minutes.provider")
            let store = InMemoryCredentialStore([.dashScope: "sk-dash"])
            let t = transcription(defaults, store)
            let m = minutes(defaults, store)
            #expect(t.apiKey == "sk-dash")
            #expect(m.apiKey == "sk-dash")
            #expect(m.profiles.map(\.provider) == [.dashScope])

            // 改一边不影响另一边
            t.apiKey = "sk-dash-new"
            #expect(minutes(defaults, store).apiKey == "sk-dash")
        }
    }

    @Test func 迁移只做一次_之后改旧键不影响() {
        withDefaults { defaults in
            let store = InMemoryCredentialStore()
            let group = transcription(defaults, store)
            let ids = group.profiles.map(\.id)
            defaults.set("fun-asr", forKey: "online.transcription.preset.openAI.model")
            try? store.setString("sk-openai", for: .openAI)
            #expect(transcription(defaults, store).profiles.map(\.id) == ids)
        }
    }

    @Test func 迁移时Key复制失败_仍从旧槽位读_下次启动再试() {
        withDefaults { defaults in
            let spy = SpyCredentialStore([CredentialSlot.openAI.rawValue: "sk-openai"])
            defaults.set("openAI", forKey: "online.transcription.provider")
            spy.failsWrites = true
            let first = transcription(defaults, spy)
            #expect(first.apiKey == "sk-openai")
            #expect(first.config.isReady)

            spy.failsWrites = false
            let second = transcription(defaults, spy)
            #expect(second.apiKey == "sk-openai")
            #expect(spy.string(forAccount: "profile-\(second.activeID.uuidString)") == "sk-openai")
            #expect(second.active.legacySlot == nil)
        }
    }

    @Test func 迁移时读不出旧Key不当作没有_下次启动读得出再复制() throws {
        try withDefaults { defaults in
            let spy = SpyCredentialStore([CredentialSlot.groq.rawValue: "sk-groq"])
            spy.failsReads = true
            let first = transcription(defaults, spy)
            // 读不出来的槽位也各成一套（不能当没有 Key 丢掉），记着旧槽位
            let groq = try #require(first.profiles.first { $0.provider == .groq })
            #expect(groq.legacySlot == .groq)

            spy.failsReads = false
            let second = transcription(defaults, spy)
            let migrated = try #require(second.profiles.first { $0.provider == .groq })
            #expect(migrated.legacySlot == nil)
            #expect(spy.string(forAccount: migrated.credentialAccount) == "sk-groq")
            second.select(migrated.id)
            #expect(second.apiKey == "sk-groq")
        }
    }

    @Test func 自己起的名字不跟着服务商改_默认名加序号的会改() {
        withDefaults { defaults in
            let group = transcription(defaults, InMemoryCredentialStore())
            group.name = "阿里云百炼 国际站"
            group.provider = .openAI
            #expect(group.name == "阿里云百炼 国际站")

            group.add(provider: .groq)
            group.add(provider: .groq)
            #expect(group.name == "Groq 2")
            group.provider = .custom
            #expect(group.name == "自定义（OpenAI 兼容）")
        }
    }

    @Test func 认不出服务商的配置原样留着_不重新迁移() throws {
        try withDefaults { defaults in
            let future = """
            [{"id":"\(UUID().uuidString)","name":"未来的服务商","provider":"someday","baseURL":"","model":"m"}]
            """
            defaults.set(Data(future.utf8), forKey: "online.transcription.profiles")
            defaults.set("fun-asr", forKey: "online.transcription.preset.dashScope.model")

            let group = transcription(defaults, InMemoryCredentialStore())
            // 给一套能用的默认配置，但不从旧键迁移
            #expect(group.profiles.count == 1)
            #expect(group.model == OnlineTranscriptionProvider.dashScope.defaultModel)
            let saved = try #require(defaults.data(forKey: "online.transcription.profiles"))
            #expect(String(decoding: saved, as: UTF8.self).contains("someday"))
        }
    }
}
