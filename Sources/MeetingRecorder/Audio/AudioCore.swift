import Accelerate
import Foundation

enum AudioConst {
    /// Єдина частота дискретизації всього конвеєра.
    static let sampleRate: Double = 48_000
    /// Затримка конвеєра (0.3 с): запас на нерівномірність надходження буферів від джерел.
    static let delayFrames = 14_400
    /// Місткість кільцевого буфера кожного джерела (4 с) — фіксована, RAM не росте.
    static let ringFrames = 48_000 * 4
}

enum ChannelMode: String, CaseIterable, Identifiable {
    case mixStereo
    case mixMono
    case splitStereo

    var id: String { rawValue }
    var outChannels: Int { self == .mixMono ? 1 : 2 }

    var title: String {
        switch self {
        case .mixStereo: return "Об'єднаний стерео мікс"
        case .mixMono: return "Об'єднаний моно мікс"
        case .splitStereo: return "Роздільні канали (L — система, R — мікрофон)"
        }
    }
}

enum FileFormat: String, CaseIterable, Identifiable {
    case m4a
    case wav

    var id: String { rawValue }
    var title: String { self == .m4a ? "M4A / AAC (компактний)" : "WAV (без стиснення)" }
}

/// Потокобезпечний кільцевий буфер фіксованого розміру (interleaved Float32).
/// При переповненні перезаписує найстаріші дані.
final class AudioRing {
    let channels: Int
    private let capacity: Int
    private var storage: [Float]
    private var readIndex = 0
    private var count = 0
    private let lock = NSLock()

    init(channels: Int, capacityFrames: Int = AudioConst.ringFrames) {
        self.channels = channels
        self.capacity = capacityFrames
        self.storage = [Float](repeating: 0, count: capacityFrames * channels)
    }

    var available: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    func write(_ source: UnsafePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        var src = source
        var n = frames
        if n > capacity {
            src += (n - capacity) * channels
            n = capacity
        }
        let overflow = count + n - capacity
        if overflow > 0 {
            readIndex = (readIndex + overflow) % capacity
            count -= overflow
        }
        let writeIndex = (readIndex + count) % capacity
        let first = min(n, capacity - writeIndex)
        let ch = channels
        storage.withUnsafeMutableBufferPointer { buf in
            let base = buf.baseAddress!
            (base + writeIndex * ch).update(from: src, count: first * ch)
            if n > first {
                base.update(from: src + first * ch, count: (n - first) * ch)
            }
        }
        count += n
    }

    /// Читає до `frames` кадрів, повертає фактичну кількість.
    @discardableResult
    func read(into dst: UnsafeMutablePointer<Float>, frames: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        let n = min(frames, count)
        guard n > 0 else { return 0 }
        let first = min(n, capacity - readIndex)
        let ch = channels
        let start = readIndex
        storage.withUnsafeBufferPointer { buf in
            let base = buf.baseAddress!
            dst.update(from: base + start * ch, count: first * ch)
            if n > first {
                (dst + first * ch).update(from: base, count: (n - first) * ch)
            }
        }
        readIndex = (readIndex + n) % capacity
        count -= n
        return n
    }

    /// Залишає лише останні `frames` кадрів.
    func trim(toLatest frames: Int) {
        lock.lock(); defer { lock.unlock() }
        let drop = count - max(0, frames)
        guard drop > 0 else { return }
        readIndex = (readIndex + drop) % capacity
        count -= drop
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        readIndex = 0
        count = 0
    }
}

/// Накопичувач рівнів (peak / RMS) між опитуваннями з UI.
final class LevelTap {
    private let lock = NSLock()
    private var peak: Float = 0
    private var sumSquares: Float = 0
    private var samples = 0
    private var lastPush: UInt64 = DispatchTime.now().uptimeNanoseconds

    func push(_ data: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        var p: Float = 0
        var s: Float = 0
        vDSP_maxmgv(data, 1, &p, vDSP_Length(count))
        vDSP_svesq(data, 1, &s, vDSP_Length(count))
        lock.lock()
        if p > peak { peak = p }
        sumSquares += s
        samples += count
        lastPush = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
    }

    /// Повертає та скидає накопичені рівні.
    func take() -> (peak: Float, rms: Float) {
        lock.lock(); defer { lock.unlock() }
        let result = (peak, samples > 0 ? (sumSquares / Float(samples)).squareRoot() : 0)
        peak = 0
        sumSquares = 0
        samples = 0
        return result
    }

    /// Позначає «щойно були дані» (щоб watchdog не спрацьовував одразу після старту).
    func touch() {
        lock.lock()
        lastPush = DispatchTime.now().uptimeNanoseconds
        lock.unlock()
    }

    var secondsSinceLastPush: Double {
        lock.lock(); defer { lock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        return now > lastPush ? Double(now - lastPush) / 1e9 : 0
    }
}

/// Простий пік-лімітер: миттєва атака, плавне відновлення. Гарантує відсутність кліпінгу.
struct Limiter {
    private var gain: Float = 1
    private let threshold: Float = 0.89 // ≈ -1 dBFS
    private let release: Float = 1 - exp(-1 / (0.25 * Float(AudioConst.sampleRate)))

    mutating func next(peak: Float) -> Float {
        let target: Float = peak > threshold ? threshold / peak : 1
        if target < gain {
            gain = target
        } else {
            gain += (target - gain) * release
        }
        return gain
    }
}

/// Мікшує системний звук (стерео) та мікрофон (моно) у вихідний формат.
struct MixProcessor {
    var mode: ChannelMode = .mixStereo
    var systemGain: Float = 1
    var micGain: Float = 1
    private var limiterA = Limiter()
    private var limiterB = Limiter()

    /// - Parameters:
    ///   - system: interleaved стерео, `frames` кадрів
    ///   - mic: моно, `frames` кадрів
    ///   - out: interleaved, `mode.outChannels` каналів
    mutating func process(system: UnsafePointer<Float>, mic: UnsafePointer<Float>,
                          frames: Int, out: UnsafeMutablePointer<Float>) {
        let gs = systemGain
        let gm = micGain
        switch mode {
        case .mixStereo:
            for i in 0..<frames {
                let m = mic[i] * gm
                let l = system[2 * i] * gs + m
                let r = system[2 * i + 1] * gs + m
                let g = limiterA.next(peak: max(abs(l), abs(r)))
                out[2 * i] = l * g
                out[2 * i + 1] = r * g
            }
        case .mixMono:
            for i in 0..<frames {
                let v = (system[2 * i] + system[2 * i + 1]) * 0.5 * gs + mic[i] * gm
                out[i] = v * limiterA.next(peak: abs(v))
            }
        case .splitStereo:
            for i in 0..<frames {
                let l = (system[2 * i] + system[2 * i + 1]) * 0.5 * gs
                let r = mic[i] * gm
                out[2 * i] = l * limiterA.next(peak: abs(l))
                out[2 * i + 1] = r * limiterB.next(peak: abs(r))
            }
        }
    }
}
