import AVFoundation
import ScreenCaptureKit

/// Приймач буферів SCStream.
final class SystemAudioSink: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let ring = AudioRing(channels: 2)
    let level = LevelTap()
    private let normalizer = SampleNormalizer(outChannels: 2)
    var onStopped: ((SCStream) -> Void)?
    /// nil — усе гаразд, інакше текст проблеми. Викликається з фонового потоку.
    var onStatus: ((String?) -> Void)?

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .audio else { return }
        normalizer.process(sampleBuffer) { data, frames in
            level.push(data, count: frames * 2)
            ring.write(data, frames: frames)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStopped?(stream)
    }
}

/// Захоплення системного звуку через ScreenCaptureKit (без віртуальних драйверів).
/// Якщо потік зупиняється (зміна дисплея/пристрою, помилка) — автоматично перезапускається.
actor SystemAudioCapture {
    nonisolated let sink = SystemAudioSink()
    private let audioQueue = DispatchQueue(label: "system.audio.samples", qos: .userInteractive)
    private let videoQueue = DispatchQueue(label: "system.audio.video", qos: .background)
    private var stream: SCStream?
    private var wanted = false
    private var needsRestart = false
    private var working = false
    private var failures = 0
    private var retryTask: Task<Void, Never>?

    init() {
        sink.onStopped = { [weak self] stopped in
            Task { await self?.streamDied(stopped) }
        }
    }

    func start() async {
        wanted = true
        failures = 0
        sink.level.touch()
        await reconcile()
    }

    func stop() async {
        wanted = false
        retryTask?.cancel()
        retryTask = nil
        await reconcile()
        sink.ring.clear()
    }

    /// Перезапуск потоку (зміна пристрою виводу, watchdog).
    func restart() async {
        guard wanted else { return }
        needsRestart = true
        await reconcile()
    }

    private func streamDied(_ dead: SCStream) async {
        guard let stream, stream === dead else { return }
        self.stream = nil
        scheduleRetry(after: 0.5)
    }

    private func scheduleRetry(after seconds: Double) {
        retryTask?.cancel()
        guard wanted else { return }
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            guard !Task.isCancelled else { return }
            await self?.reconcile()
        }
    }

    private func reconcile() async {
        if working { return } // активний цикл сам побачить нові прапорці
        working = true
        defer { working = false }
        while true {
            if let current = stream, !wanted || needsRestart {
                stream = nil
                needsRestart = false
                try? await current.stopCapture()
                continue
            }
            needsRestart = false
            if wanted, stream == nil {
                do {
                    let created = try await makeStream()
                    stream = created
                    failures = 0
                    sink.level.touch()
                    sink.onStatus?(nil)
                    continue
                } catch {
                    failures += 1
                    sink.onStatus?(Self.describe(error))
                    scheduleRetry(after: min(pow(2, Double(failures)), 15))
                }
            }
            break
        }
    }

    private func makeStream() async throws -> SCStream {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw RecorderError("Не знайдено дисплей для захоплення системного звуку")
        }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = Int(AudioConst.sampleRate)
        config.channelCount = 2
        // Відео не потрібне: мінімальний кадр з мінімальною частотою.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false
        config.queueDepth = 3

        let created = SCStream(filter: filter, configuration: config, delegate: sink)
        try created.addStreamOutput(sink, type: .audio, sampleHandlerQueue: audioQueue)
        try created.addStreamOutput(sink, type: .screen, sampleHandlerQueue: videoQueue)
        try await created.startCapture()
        return created
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == SCStreamErrorDomain, ns.code == SCStreamError.userDeclined.rawValue {
            return "Немає дозволу «Запис екрана та системного звуку»"
        }
        return "Системний звук недоступний: \(error.localizedDescription)"
    }
}
