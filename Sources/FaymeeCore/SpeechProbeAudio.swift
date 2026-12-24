import AVFoundation
import Foundation

/// 连接测试用的一小段人声：运行时用系统自带的中文语音合成，不播放，也不随 App 分发音频。
/// 有的网关把「没识别到字」和「参数错误」都回成 HTTP 400 `{}`，用没有人声的提示音分不出接口通不通
enum SpeechProbeAudio {
    static let text = "今天下午三点开会"
    private static let timeout: TimeInterval = 5

    /// 合成好的 WAV；系统没有中文语音、合成失败或超时时为 nil
    static func wavData() async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                guard let voice = AVSpeechSynthesisVoice(language: "zh-CN") else {
                    continuation.resume(returning: nil)
                    return
                }
                let session = Session(continuation)
                let utterance = AVSpeechUtterance(string: text)
                utterance.voice = voice
                // 回调持有 session（连同合成器），直到合成结束或超时
                session.synthesizer.write(utterance) { buffer in
                    guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                    session.receive(pcm)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { session.finish(nil) }
            }
        }
    }

    private final class Session: @unchecked Sendable {
        let synthesizer = AVSpeechSynthesizer()
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Data?, Never>?
        private var samples: [Int16] = []
        private var sampleRate = 0

        init(_ continuation: CheckedContinuation<Data?, Never>) {
            self.continuation = continuation
        }

        /// 收一块合成出的音频；长度为 0 的块表示合成结束
        func receive(_ buffer: AVAudioPCMBuffer) {
            let count = Int(buffer.frameLength)
            guard count > 0 else {
                let (samples, rate) = lock.withLock { (self.samples, sampleRate) }
                finish(samples.isEmpty ? nil : SpeechProbeAudio.wav(samples: samples, sampleRate: rate))
                return
            }
            let stride = buffer.stride
            let block: [Int16]
            if let data = buffer.floatChannelData {
                block = (0..<count).map { Int16(max(-1, min(1, data[0][$0 * stride])) * Float(Int16.max)) }
            } else if let data = buffer.int16ChannelData {
                block = (0..<count).map { data[0][$0 * stride] }
            } else {
                finish(nil)
                return
            }
            lock.withLock {
                samples += block
                sampleRate = Int(buffer.format.sampleRate)
            }
        }

        func finish(_ data: Data?) {
            let pending = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(returning: data)
        }
    }

    /// 16 位单声道 PCM WAV
    static func wav(samples: [Int16], sampleRate: Int) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        let byteCount = samples.count * 2
        data.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + byteCount))
        data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: "data".utf8)
        append(UInt32(byteCount))
        samples.forEach { append($0) }
        return data
    }
}
