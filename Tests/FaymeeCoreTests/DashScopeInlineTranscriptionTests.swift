import AVFoundation
import Foundation
import Testing
@testable import FaymeeCore

/// 写一段 16 kHz 单声道 WAV（220 Hz 正弦）
private func makeWAV(seconds: Double) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("faymee-inline-test-\(UUID().uuidString).wav")
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    let file = try AVAudioFile(forWriting: url, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
    ], commonFormat: .pcmFormatFloat32, interleaved: false)
    defer { file.close() }
    let count = Int(seconds * 16_000)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
    buffer.frameLength = AVAudioFrameCount(count)
    for i in 0..<count {
        buffer.floatChannelData![0][i] = 0.3 * Float(sin(2 * Double.pi * 220 * Double(i) / 16_000))
    }
    try file.write(from: buffer)
    return url
}

private func makeConfig(model: String = "fun-asr") -> OnlineEndpointConfig {
    let provider = OnlineTranscriptionProvider.dashScopeNative
    return OnlineEndpointConfig(baseURL: "https://gateway.example.com/v1", model: model, apiKey: "sk-test",
                                requiresHTTPS: provider.requiresHTTPS, requiresAPIKey: provider.requiresAPIKey,
                                providerID: provider.providerID)
}

private let resultURL = "https://result.example.com/t1.json"

/// 网关的任务查询响应：results[0] 外面多包了一层 output，顶层也带 transcription_url
private func taskSucceeded() -> [String: Any] {
    let sub: [String: Any] = ["file_url": "http://oss.example.com/data-uri/x", "transcription_url": resultURL,
                              "subtask_status": "SUCCEEDED"]
    return ["output": ["task_id": "t1", "task_status": "SUCCEEDED",
                       "results": [sub.merging(["output": sub.merging(["results": [sub]]) { $1 }]) { $1 }]]]
}

private func taskNoWords() -> [String: Any] {
    ["output": ["task_id": "t1", "task_status": "FAILED",
                "results": [["code": "ASR_RESPONSE_HAVE_NO_WORDS", "message": "ASR_RESPONSE_HAVE_NO_WORDS",
                             "subtask_status": "FAILED"]]]]
}

/// fun-asr 结果文件：一句 6 秒、句中隔了 1.2 秒静音且没有标点
private func transcriptFile() -> [String: Any] {
    ["transcripts": [["channel_id": 0, "sentences": [[
        "begin_time": 500, "end_time": 6500, "text": "大家好我们开始吧",
        "words": [
            ["begin_time": 500, "end_time": 800, "text": "大家", "punctuation": ""],
            ["begin_time": 800, "end_time": 1100, "text": "好", "punctuation": ""],
            ["begin_time": 2300, "end_time": 2700, "text": "我们", "punctuation": ""],
            ["begin_time": 2700, "end_time": 3200, "text": "开始吧", "punctuation": "。"],
        ],
    ]]]]]
}

/// 按请求路径应答：提交 → 任务号，查询 → `task`，取结果 → 结果文件
private func gateway(task: [String: Any]) -> FakeHTTPTransport {
    FakeHTTPTransport { request in
        let path = request.url.path
        if path.hasSuffix("/services/audio/asr/transcription") {
            return try .json(["output": ["task_id": "t1", "task_status": "PENDING"]])
        }
        if path.hasSuffix("/tasks/t1") { return try .json(task) }
        if request.url.absoluteString == resultURL { return try .json(transcriptFile()) }
        return .text("404 page not found", status: 404)
    }
}

@Suite struct DashScopeInlineTranscriptionTests {
    @Test func 百炼原生接口按模型分流_fun_asr走文件转写() {
        #expect(OnlineTranscriptionEngine.nativeAPI(for: makeConfig()) == .fileTranscription)
        #expect(OnlineTranscriptionEngine.nativeAPI(for: makeConfig(model: "fun-asr-2025-11-07")) == .fileTranscription)
        #expect(OnlineTranscriptionEngine.nativeAPI(for: makeConfig(model: "qwen-audio-3.0-asr-flash")) == .shortAudio)
        #expect(OnlineTranscriptionEngine.makeTranscriber(
            provider: .dashScopeNative, config: makeConfig(), transport: FakeHTTPTransport()) is DashScopeTranscriber)
        #expect(OnlineTranscriptionEngine.makeTranscriber(
            provider: .dashScopeNative, config: makeConfig(model: "qwen-audio-3.0-asr-flash"),
            transport: FakeHTTPTransport()) is DashScopeMultimodalTranscriber)
    }

    @Test func 内联上传_data_URI进file_urls_不走OSS和热词表_按词时间重新断句() async throws {
        let transport = gateway(task: taskSucceeded())
        let audio = try makeWAV(seconds: 7)
        defer { try? FileManager.default.removeItem(at: audio) }

        var progresses: [Double] = []
        let sentences = try await DashScopeTranscriber(
            config: makeConfig(), transport: transport, pollInterval: .zero, delivery: .inlineChunks
        ).transcribe(audio: audio, hotwords: ["张三"]) { progresses.append($0) }

        #expect(sentences == [
            TranscribedSentence(start: 0.5, end: 1.1, text: "大家好"),
            TranscribedSentence(start: 2.3, end: 3.2, text: "我们开始吧。"),
        ])
        #expect(progresses.last == 1)

        let paths = transport.requests.map(\.url.path)
        #expect(!paths.contains { $0.contains("uploads") || $0.contains("customization") })
        let submit = try #require(transport.recordedRequests.first {
            $0.request.url.path.hasSuffix("/v1/services/audio/asr/transcription")
        })
        #expect(submit.header("X-DashScope-Async") == "enable")
        #expect(submit.header("X-DashScope-OssResourceResolve") == nil)
        #expect(submit.header("Authorization") == "Bearer sk-test")
        let body = try #require(submit.bodyJSONObject())
        #expect(body["model"] as? String == "fun-asr")
        #expect(body["parameters"] == nil)
        let fileURLs = try #require((body["input"] as? [String: Any])?["file_urls"] as? [String])
        #expect(fileURLs.count == 1 && fileURLs[0].hasPrefix("data:audio/mp4;base64,"))
    }

    @Test func 某段没识别到字当作空_连接测试也算通() async throws {
        let audio = try makeWAV(seconds: 2)
        defer { try? FileManager.default.removeItem(at: audio) }
        let sentences = try await DashScopeTranscriber(
            config: makeConfig(), transport: gateway(task: taskNoWords()), pollInterval: .zero, delivery: .inlineChunks
        ).transcribe(audio: audio, hotwords: []) { _ in }
        #expect(sentences.isEmpty)

        try await OnlineTranscriptionEngine.testConnection(
            provider: .dashScopeNative, config: makeConfig(), transport: gateway(task: taskNoWords()),
            dashScopePollInterval: .zero
        )
    }

    @Test func 其他失败照常报错() async throws {
        let failed: [String: Any] = ["output": ["task_id": "t1", "task_status": "FAILED",
                                                "code": "InvalidFile", "message": "文件格式不支持"]]
        let audio = try makeWAV(seconds: 2)
        defer { try? FileManager.default.removeItem(at: audio) }
        await #expect(throws: OnlineAPIError.self) {
            _ = try await DashScopeTranscriber(
                config: makeConfig(), transport: gateway(task: failed), pollInterval: .zero, delivery: .inlineChunks
            ).transcribe(audio: audio, hotwords: []) { _ in }
        }
    }

    @Test func 官方百炼的OSS上传仍带资源解析头() async throws {
        // 只看提交请求：策略和上传都给假的成功，提交后让查询报错结束
        let transport = FakeHTTPTransport { request in
            let path = request.url.path
            if path.hasSuffix("/uploads") {
                return try .json(["data": ["upload_host": "https://oss.example.com", "upload_dir": "d",
                                           "policy": "p", "signature": "s", "oss_access_key_id": "k"]])
            }
            if request.url.host == "oss.example.com" { return .text("", status: 204) }
            if path.hasSuffix("/services/audio/asr/transcription") {
                return try .json(["output": ["task_id": "t1", "task_status": "PENDING"]])
            }
            return try .json(["output": ["task_id": "t1", "task_status": "CANCELED"]])
        }
        let audio = try makeWAV(seconds: 1)
        defer { try? FileManager.default.removeItem(at: audio) }
        _ = try? await DashScopeTranscriber(config: makeConfig(), transport: transport, pollInterval: .zero)
            .transcribe(audio: audio, hotwords: []) { _ in }
        let submit = try #require(transport.recordedRequests.first {
            $0.request.url.path.hasSuffix("/services/audio/asr/transcription")
        })
        #expect(submit.header("X-DashScope-OssResourceResolve") == "enable")
        let fileURLs = (submit.bodyJSONObject()?["input"] as? [String: Any])?["file_urls"] as? [String]
        #expect(fileURLs?.first?.hasPrefix("oss://") == true)
    }
}
