import Accelerate
import AVFoundation

/// Читає аудіофайл частинами та віддає 16 kHz mono Float32 (формат Whisper).
/// У режимі розділення каналів кожен канал стає окремим потоком (для діаризації Split Stereo).
/// Файл ніколи не завантажується в пам'ять цілком: одна частина — близько 10 хвилин.
final class AudioStreamReader {
    static let sampleRate: Double = 16_000

    let streamCount: Int
    let duration: Double
    private let file: AVAudioFile
    private let split: Bool
    private let sourceChannels: Int
    private let monoFormat: AVAudioFormat
    private let outFormat: AVAudioFormat
    private let converters: [AVAudioConverter]
    private var carry: [[Float]]
    private var reachedEnd = false
    /// Скільки семплів (16 kHz) уже віддано — зсув наступної частини в часі.
    private(set) var emittedSamples = 0

    init(url: URL, splitChannels: Bool) throws {
        file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        sourceChannels = Int(format.channelCount)
        split = splitChannels && sourceChannels >= 2
        streamCount = split ? 2 : 1
        duration = Double(file.length) / format.sampleRate
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                                       channels: 1, interleaved: false),
              let out = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate,
                                      channels: 1, interleaved: false) else {
            throw RecorderError("Непідтримуваний формат аудіо")
        }
        monoFormat = mono
        outFormat = out
        var list: [AVAudioConverter] = []
        for _ in 0..<streamCount {
            guard let converter = AVAudioConverter(from: mono, to: out) else {
                throw RecorderError("Не вдалося створити конвертер аудіо")
            }
            list.append(converter)
        }
        converters = list
        carry = Array(repeating: [], count: streamCount)
    }

    /// Частка файлу, вже прочитана з диска (0…1).
    var readFraction: Double {
        file.length > 0 ? Double(file.framePosition) / Double(file.length) : 1
    }

    /// Чи схожі канали стереофайлу на окремі доріжки (низька кореляція в перші хвилини).
    static func channelsLookIndependent(url: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: url), file.processingFormat.channelCount == 2,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1 << 16) else {
            return false
        }
        var ll: Float = 0, rr: Float = 0, lr: Float = 0
        let limit = AVAudioFramePosition(file.processingFormat.sampleRate * 180)
        while file.framePosition < min(file.length, limit) {
            guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0,
                  let data = buffer.floatChannelData else { break }
            let n = vDSP_Length(buffer.frameLength)
            var a: Float = 0, b: Float = 0, c: Float = 0
            vDSP_svesq(data[0], 1, &a, n)
            vDSP_svesq(data[1], 1, &b, n)
            vDSP_dotpr(data[0], 1, data[1], 1, &c, n)
            ll += a; rr += b; lr += c
        }
        guard ll > 1e-6 || rr > 1e-6 else { return false }
        if ll < 1e-6 || rr < 1e-6 { return true } // один канал мовчить — доріжки явно різні
        return abs(lr) / (ll * rr).squareRoot() < 0.5
    }

    private func fill(untilSamples target: Int) throws {
        let block: AVAudioFrameCount = 1 << 16
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: block),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: block) else {
            throw RecorderError("Не вдалося виділити буфер аудіо")
        }
        let ratio = Self.sampleRate / monoFormat.sampleRate
        while !reachedEnd, (carry.map(\.count).min() ?? 0) < target {
            try Task.checkCancellation()
            if file.framePosition >= file.length {
                reachedEnd = true
                break
            }
            try file.read(into: input, frameCount: block)
            let frames = Int(input.frameLength)
            guard frames > 0, let source = input.floatChannelData, let destination = mono.floatChannelData else {
                reachedEnd = true
                break
            }
            for stream in 0..<streamCount {
                if split {
                    destination[0].update(from: source[stream], count: frames)
                } else if sourceChannels == 1 {
                    destination[0].update(from: source[0], count: frames)
                } else {
                    // мікс усіх каналів у моно
                    vDSP_vclr(destination[0], 1, vDSP_Length(frames))
                    for channel in 0..<sourceChannels {
                        vDSP_vadd(destination[0], 1, source[channel], 1, destination[0], 1, vDSP_Length(frames))
                    }
                    var scale = 1 / Float(sourceChannels)
                    vDSP_vsmul(destination[0], 1, &scale, destination[0], 1, vDSP_Length(frames))
                }
                mono.frameLength = AVAudioFrameCount(frames)
                guard let out = AVAudioPCMBuffer(pcmFormat: outFormat,
                                                 frameCapacity: AVAudioFrameCount(Double(frames) * ratio) + 64) else {
                    throw RecorderError("Не вдалося виділити буфер аудіо")
                }
                var fed = false
                var error: NSError?
                let status = converters[stream].convert(to: out, error: &error) { _, outStatus in
                    if fed {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    fed = true
                    outStatus.pointee = .haveData
                    return mono
                }
                if status == .error {
                    throw error ?? RecorderError("Помилка конвертації аудіо")
                }
                if out.frameLength > 0, let data = out.floatChannelData {
                    carry[stream].append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
                }
            }
        }
    }

    /// Наступна частина (≈ `targetSeconds`) для кожного потоку. Межа частини ставиться
    /// у найтихішому місці останніх `searchSeconds`, щоб не розрізати слово. nil — файл закінчився.
    func nextChunk(targetSeconds: Double = 600, searchSeconds: Double = 20) throws -> (offset: Double, streams: [[Float]])? {
        let target = Int(targetSeconds * Self.sampleRate)
        try fill(untilSamples: target)
        let available = carry.map(\.count).min() ?? 0
        guard available > 0 else { return nil }
        var cut = available
        if !reachedEnd, available >= target {
            let window = Int(0.4 * Self.sampleRate)
            let step = window / 4
            let from = max(0, target - Int(searchSeconds * Self.sampleRate))
            var best = Float.greatestFiniteMagnitude
            cut = target
            var position = from
            while position + window <= target {
                var energy: Float = 0
                for stream in carry {
                    var e: Float = 0
                    stream.withUnsafeBufferPointer {
                        vDSP_svesq($0.baseAddress! + position, 1, &e, vDSP_Length(window))
                    }
                    energy += e
                }
                if energy < best {
                    best = energy
                    cut = position + window / 2
                }
                position += step
            }
        }
        let offset = Double(emittedSamples) / Self.sampleRate
        var streams: [[Float]] = []
        for index in carry.indices {
            streams.append(Array(carry[index][0..<cut]))
            carry[index].removeFirst(cut)
        }
        emittedSamples += cut
        return (offset, streams)
    }
}
