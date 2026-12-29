import AVFoundation
import os

/// Журнал подій запису (Console.app, subsystem com.local.MeetingRecorder).
let recorderLog = Logger(subsystem: "com.local.MeetingRecorder", category: "recorder")

/// Ядро запису: захоплення → кільцеві буфери → мікшер → потоковий запис на диск.
///
/// Годинник запису — монотонний системний час. Кожні 50 мс окремий високопріоритетний потік
/// забирає з буферів рівно стільки кадрів, скільки минуло часу, мікшує та одразу пише на диск.
/// Якщо джерело тимчасово мовчить (перемикання пристрою) — підставляється тиша,
/// тож запис ніколи не зупиняється і доріжки не роз'їжджаються.
final class RecorderEngine {
    struct Config {
        var url: URL
        var format: FileFormat
        var bitrate: Int
        var mode: ChannelMode
        var micEnabled: Bool
        var systemEnabled: Bool
        var micUID: String?
    }

    private enum Phase { case idle, recording, paused }

    let mic = MicCapture()
    let system = SystemAudioCapture()
    /// Викликається на головному потоці при фатальній помилці запису (диск тощо).
    var onFailure: ((Error) -> Void)?

    private let queue = DispatchQueue(label: "recorder.mix", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var writer: RecordingWriter?
    private var url: URL?
    private var format: FileFormat = .m4a
    private var phase: Phase = .idle
    private var mixer = MixProcessor()
    private var written: Int64 = 0
    private var clockBase: UInt64 = 0
    private var lastSystemKick: UInt64 = 0
    private var systemKickInterval: Double = 10

    private let chunk = 4_800
    private let systemBuffer: UnsafeMutablePointer<Float>
    private let micBuffer: UnsafeMutablePointer<Float>
    private let outBuffer: UnsafeMutablePointer<Float>

    // Стан, спільний з UI-потоком
    private let lock = NSLock()
    private var _frames: Int64 = 0
    private var _bytes: Int64 = 0
    private var _micGain: Float = 1
    private var _systemGain: Float = 1
    private var _micEnabled = false
    private var _systemEnabled = false
    /// Паузи поточного (або щойно зупиненого) запису.
    private var _pauses: [RecordingPause] = []
    /// Скільки секунд реального часу не потрапило у файл (потік мікшування не отримував час).
    private var _droppedSeconds: Double = 0
    /// Початок поточної паузи (лише в потоці `queue`).
    private var pauseStart: (date: Date, position: Double)?

    init() {
        systemBuffer = .allocate(capacity: chunk * 2)
        micBuffer = .allocate(capacity: chunk)
        outBuffer = .allocate(capacity: chunk * 2)
    }

    deinit {
        systemBuffer.deallocate()
        micBuffer.deallocate()
        outBuffer.deallocate()
    }

    // MARK: - Керування (викликається з головного потоку)

    func start(_ config: Config) throws {
        let channels = config.mode.outChannels
        let newWriter: RecordingWriter
        switch config.format {
        case .m4a: newWriter = try M4AWriter(url: config.url, channels: channels, bitrate: config.bitrate)
        case .wav: newWriter = try WAVWriter(url: config.url, channels: channels)
        }
        lock.lock()
        _frames = 0
        _bytes = 0
        _micEnabled = config.micEnabled
        _systemEnabled = config.systemEnabled
        _pauses = []
        _droppedSeconds = 0
        lock.unlock()
        recorderLog.notice("Старт запису: \(config.url.lastPathComponent, privacy: .public)")

        queue.sync {
            writer = newWriter
            url = config.url
            format = config.format
            mixer = MixProcessor()
            mixer.mode = config.mode
            written = 0
            pauseStart = nil
            mic.ring.clear()
            system.sink.ring.clear()
            clockBase = DispatchTime.now().uptimeNanoseconds
            lastSystemKick = clockBase
            systemKickInterval = 10
            phase = .recording
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(5))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
        if config.micEnabled { mic.start(preferredUID: config.micUID) }
        if config.systemEnabled { Task { await system.start() } }
    }

    func pause() {
        queue.async {
            guard self.phase == .recording else { return }
            self.phase = .paused
            let position = Double(self.written) / AudioConst.sampleRate
            self.pauseStart = (Date(), position)
            recorderLog.notice("Пауза на \(position, format: .fixed(precision: 1)) с")
        }
    }

    func resume() {
        queue.async {
            guard self.phase == .paused else { return }
            let d = AudioConst.delayFrames
            self.mic.ring.trim(toLatest: d)
            self.system.sink.ring.trim(toLatest: d)
            self.rebaseClock()
            self.phase = .recording
            if let start = self.pauseStart {
                let pause = RecordingPause(position: start.position, start: start.date, end: Date())
                self.lock.lock()
                self._pauses.append(pause)
                self.lock.unlock()
                recorderLog.notice("Відновлено після паузи \(pause.duration, format: .fixed(precision: 0)) с")
            }
            self.pauseStart = nil
        }
    }

    /// Зупиняє запис і фіналізує файл. `completion` — на головному потоці, одразу після фіналізації.
    /// Якщо `optimize`, M4A потім у фоні перепаковується у стандартний (нефрагментований) контейнер.
    func stop(optimize: Bool, completion: @escaping (URL?, Error?) -> Void) {
        queue.async {
            guard self.phase != .idle, let writer = self.writer else {
                DispatchQueue.main.async { completion(nil, nil) }
                return
            }
            var failure: Error?
            do {
                if self.phase == .recording {
                    // дописуємо «хвіст», що лежить у буферах затримки
                    let tail = min(max(self.mic.ring.available, self.system.sink.ring.available),
                                   AudioConst.delayFrames * 2)
                    try self.render(tail)
                }
                try writer.finish()
            } catch {
                failure = error
                try? writer.finish()
            }
            let finalURL = self.url
            self.pauseStart = nil
            recorderLog.notice("Стоп: записано \(Double(self.written) / AudioConst.sampleRate, format: .fixed(precision: 1)) с\(failure == nil ? "" : " (з помилкою)", privacy: .public)")
            let fmt = self.format
            self.shutdown()
            self.publishProgress(bytes: writer.bytesWritten)
            DispatchQueue.main.async { completion(finalURL, failure) }
            if optimize, failure == nil, fmt == .m4a, let finalURL {
                Task.detached(priority: .utility) { _ = await M4AOptimizer.defragment(url: finalURL) }
            }
        }
    }

    func setMicEnabled(_ enabled: Bool, uid: String?) {
        lock.lock()
        let changed = _micEnabled != enabled
        _micEnabled = enabled
        lock.unlock()
        guard changed else { return }
        if enabled { mic.start(preferredUID: uid) } else { mic.stop() }
    }

    func setSystemEnabled(_ enabled: Bool) {
        lock.lock()
        let changed = _systemEnabled != enabled
        _systemEnabled = enabled
        lock.unlock()
        guard changed else { return }
        Task { if enabled { await system.start() } else { await system.stop() } }
    }

    func setGains(mic: Float, system: Float) {
        lock.lock()
        _micGain = mic
        _systemGain = system
        lock.unlock()
    }

    /// Змінився пристрій виводу — перезапускаємо потік системного звуку.
    func outputDeviceChanged() {
        Task { await system.restart() }
    }

    /// Паузи й пропущений час поточного (або щойно зупиненого) запису.
    func timeline() -> (pauses: [RecordingPause], droppedSeconds: Double) {
        lock.lock(); defer { lock.unlock() }
        return (_pauses, _droppedSeconds)
    }

    func progress() -> (frames: Int64, bytes: Int64) {
        lock.lock(); defer { lock.unlock() }
        return (_frames, _bytes)
    }

    // MARK: - Потік мікшування

    private func rebaseClock() {
        let now = DispatchTime.now().uptimeNanoseconds
        let offset = UInt64(Double(written + Int64(AudioConst.delayFrames)) / AudioConst.sampleRate * 1e9)
        clockBase = now > offset ? now - offset : 0
    }

    private func tick() {
        let now = DispatchTime.now().uptimeNanoseconds
        watchdog(now)
        guard phase == .recording, let writer else {
            if phase == .paused {
                mic.ring.trim(toLatest: AudioConst.delayFrames)
                system.sink.ring.trim(toLatest: AudioConst.delayFrames)
            }
            return
        }
        let elapsed = Double(now &- clockBase) / 1e9
        let target = Int64(elapsed * AudioConst.sampleRate) - Int64(AudioConst.delayFrames)
        let todo = target - written
        guard todo > 0 else { return }
        if todo > Int64(AudioConst.sampleRate * 5) {
            // Потік довго не отримував час (напр. примусовий сон) — не дописуємо хвилини тиші.
            // Цей час у файл не потрапляє: фіксуємо, щоб втрату було видно.
            let dropped = Double(todo) / AudioConst.sampleRate
            lock.lock()
            _droppedSeconds += dropped
            lock.unlock()
            recorderLog.error("Пропуск часу: \(dropped, format: .fixed(precision: 1)) с не записано (позиція \(Double(self.written) / AudioConst.sampleRate, format: .fixed(precision: 1)) с)")
            rebaseClock()
            return
        }
        do {
            try render(Int(todo))
        } catch {
            fail(error)
            return
        }
        // Компенсація дрейфу годинників пристроїв: не даємо буферам накопичувати зайву затримку.
        let highWater = Int(AudioConst.sampleRate)
        if mic.ring.available > highWater { mic.ring.trim(toLatest: AudioConst.delayFrames) }
        if system.sink.ring.available > highWater { system.sink.ring.trim(toLatest: AudioConst.delayFrames) }
        publishProgress(bytes: writer.bytesWritten)
    }

    private func render(_ frames: Int) throws {
        guard let writer, frames > 0 else { return }
        lock.lock()
        mixer.micGain = _micGain
        mixer.systemGain = _systemGain
        lock.unlock()
        var remaining = frames
        while remaining > 0 {
            let n = min(remaining, chunk)
            let gotSystem = system.sink.ring.read(into: systemBuffer, frames: n)
            if gotSystem < n {
                (systemBuffer + gotSystem * 2).update(repeating: 0, count: (n - gotSystem) * 2)
            }
            let gotMic = mic.ring.read(into: micBuffer, frames: n)
            if gotMic < n {
                (micBuffer + gotMic).update(repeating: 0, count: n - gotMic)
            }
            mixer.process(system: systemBuffer, mic: micBuffer, frames: n, out: outBuffer)
            try writer.write(outBuffer, frames: n)
            written += Int64(n)
            remaining -= n
        }
    }

    private func publishProgress(bytes: Int64) {
        lock.lock()
        _frames = written
        _bytes = bytes
        lock.unlock()
    }

    /// Якщо джерело увімкнене, але семпли не надходять — перезапускаємо його.
    private func watchdog(_ now: UInt64) {
        lock.lock()
        let micOn = _micEnabled
        let systemOn = _systemEnabled
        lock.unlock()
        if micOn, mic.level.secondsSinceLastPush > 3 {
            mic.kick()
        }
        if systemOn {
            if system.sink.level.secondsSinceLastPush > systemKickInterval {
                if Double(now &- lastSystemKick) / 1e9 > systemKickInterval {
                    lastSystemKick = now
                    systemKickInterval = min(systemKickInterval * 2, 60)
                    Task { await system.restart() }
                }
            } else {
                systemKickInterval = 10
            }
        }
    }

    private func shutdown() {
        timer?.cancel()
        timer = nil
        writer = nil
        phase = .idle
        lock.lock()
        _micEnabled = false
        _systemEnabled = false
        lock.unlock()
        mic.stop()
        Task { await system.stop() }
    }

    private func fail(_ error: Error) {
        try? writer?.finish()
        shutdown()
        DispatchQueue.main.async { self.onFailure?(error) }
    }
}
