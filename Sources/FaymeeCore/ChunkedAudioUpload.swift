import AVFoundation
import Foundation

/// 只收几分钟音频的在线识别接口共用的「切段上传」流程（`ChatAudioTranscriber`、`DashScopeMultimodalTranscriber`）：
///
/// 1. 整场录音解码成 16 kHz 单声道，按静音切成 ≤ 240 秒的段
///    （qwen3-asr-flash、qwen-audio-3.0-asr-flash 实测单次都要 < 300 秒，网关还可能限请求体 8 MiB）
/// 2. 近乎无声的段跳过（模型会编出「You.」，或直接报「没有识别到字」）
/// 3. 其余每段写成 16 kHz 单声道 32 kbps AAC（m4a，240 秒约 1 MB），交给 `recognize` 识别
/// 4. 每段识别出的句子时间相对段开头，平移到整场后按段的先后拼起来
enum ChunkedAudioUpload {
    /// 每段最长 240 秒：离 300 秒的上限留足余量
    static let maxChunkSeconds: TimeInterval = 240
    /// 切点在一段开头之后 180–240 秒之间找最安静处
    static let searchFromSeconds: TimeInterval = 180
    /// 尾巴短于 5 秒就并进上一段（并完 ≤ 245 秒，仍在上限内）
    static let minTailSeconds: TimeInterval = 5
    /// 整段峰值低于它当作无声（约 -60 dBFS）
    static let silencePeak: Float = 0.001
    /// 解码、编码各占总进度的份额
    private static let decodeShare = 0.05
    private static let encodeShare = 0.05

    /// 一段待识别的音频
    struct Chunk: Sendable {
        /// 段内序号（从 0 起，跳过的无声段也占号）
        var index: Int
        /// 段开头在整场录音里的秒数
        var offset: TimeInterval
        /// AAC（m4a）文件
        var url: URL
    }

    /// 切段、编码，再以至多 `concurrency` 段同时调用 `recognize`；返回整场的句子（时间单调不减）
    static func transcribe(
        audio: URL,
        concurrency: Int,
        progress: @escaping (Double) -> Void,
        recognize: @escaping @Sendable (Chunk) async throws -> [TranscribedSentence]
    ) async throws -> [TranscribedSentence] {
        try Task.checkCancellation()
        progress(0)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("faymee-chunks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let chunks = try await encodeChunks(of: audio, into: tempDir, progress: progress)
        let base = decodeShare + encodeShare
        progress(base)
        guard !chunks.isEmpty else {
            progress(1)
            return []
        }

        var results = [[TranscribedSentence]?](repeating: nil, count: chunks.count)
        var finished = 0
        try await withThrowingTaskGroup(of: (Int, [TranscribedSentence]).self) { group in
            var next = 0
            func launch() {
                guard next < chunks.count else { return }
                let position = next
                let chunk = chunks[position]
                group.addTask { (position, try await recognize(chunk)) }
                next += 1
            }
            for _ in 0..<max(1, concurrency) { launch() }
            while let (position, sentences) = try await group.next() {
                results[position] = sentences
                finished += 1
                progress(base + (1 - base) * Double(finished) / Double(chunks.count))
                launch()
            }
        }

        var combined: [TranscribedSentence] = []
        var cursor: TimeInterval = 0
        for (chunk, sentences) in zip(chunks, results) {
            for s in sentences ?? [] {
                let start = max(cursor, s.start + chunk.offset)
                let end = max(start, s.end + chunk.offset)
                combined.append(TranscribedSentence(start: start, end: end, text: s.text))
                cursor = end
            }
        }
        return combined
    }

    /// 解码整场录音、切段、跳过无声段，其余写成 AAC。写完即释放解码出的样本
    private static func encodeChunks(of audio: URL, into dir: URL,
                                     progress: @escaping (Double) -> Void) async throws -> [Chunk] {
        let flag = CancelFlag()
        return try await withTaskCancellationHandler {
            let samples = try SherpaOnnxDiarizer.decode(audio, flag: flag) { progress($0 * decodeShare) }
            let pieces = chunks(sampleCount: samples.count, samples: samples)
            let rate = Double(SpeechSegmentation.sampleRate)
            var result: [Chunk] = []
            for (index, piece) in pieces.enumerated() {
                try flag.check()
                guard peak(samples[piece]) >= silencePeak else { continue }
                let url = dir.appendingPathComponent(String(format: "chunk-%03d.m4a", index))
                try writeAAC(samples[piece], to: url)
                result.append(Chunk(index: index, offset: Double(piece.lowerBound) / rate, url: url))
                progress(decodeShare + encodeShare * Double(index + 1) / Double(pieces.count))
            }
            return result
        } onCancel: {
            flag.cancel()
        }
    }

    /// 整场录音切成送进接口的段（16 kHz 样本下标）。切点挑窗口内能量最低的 0.1 秒中点，避免切在字中间
    static func chunks(sampleCount: Int, samples: [Float]) -> [Range<Int>] {
        guard sampleCount > 0 else { return [] }
        let rate = Double(SpeechSegmentation.sampleRate)
        let maxLength = Int(maxChunkSeconds * rate)
        let searchFrom = Int(searchFromSeconds * rate)
        var pieces: [Range<Int>] = []
        var start = 0
        while sampleCount - start > maxLength {
            let cut = SpeechSegmentation.quietestPoint(
                in: (start + searchFrom)..<(start + maxLength), samples: samples
            )
            pieces.append(start..<cut)
            start = cut
        }
        if let last = pieces.last, Double(sampleCount - start) < minTailSeconds * rate {
            pieces[pieces.count - 1] = last.lowerBound..<sampleCount
        } else {
            pieces.append(start..<sampleCount)
        }
        return pieces
    }

    private static func peak(_ samples: ArraySlice<Float>) -> Float {
        samples.reduce(0) { max($0, abs($1)) }
    }

    /// 写成 16 kHz 单声道 32 kbps AAC（m4a）
    private static func writeAAC(_ samples: ArraySlice<Float>, to url: URL) throws {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: Double(SpeechSegmentation.sampleRate),
                                         channels: 1, interleaved: false)
        else { throw OnlineAPIError.invalidConfiguration("无法初始化音频切段编码器") }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: SpeechSegmentation.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        defer { file.close() }
        let blockSize = 1 << 15
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(blockSize))
        else { throw OnlineAPIError.invalidConfiguration("无法初始化音频切段编码器") }
        var index = samples.startIndex
        while index < samples.endIndex {
            let count = min(blockSize, samples.endIndex - index)
            let channel = buffer.floatChannelData![0]
            for i in 0..<count { channel[i] = samples[index + i] }
            buffer.frameLength = AVAudioFrameCount(count)
            try file.write(from: buffer)
            index += count
        }
    }
}
