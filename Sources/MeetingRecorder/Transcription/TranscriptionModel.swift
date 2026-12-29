import AppKit
import UniformTypeIdentifiers

/// Стан транскрибації для UI: черга файлів, прогрес, завантаження моделей.
/// Окремий ObservableObject, щоб часті оновлення прогресу не перемальовували решту інтерфейсу.
@MainActor
final class TranscriptionModel: ObservableObject {
    struct Status: Equatable {
        var fileName: String
        var phase: TranscriptionPhase
        var fraction: Double?
        /// Деталь фази, наприклад «350 з 626 МБ».
        var detail: String?
        /// Оцінка часу до кінця фази, вже текстом («≈ 4 хв»).
        var remaining: String?

        var text: String {
            guard let fraction else { return "\(phase.title)…" }
            return "\(phase.title)… \(Int((fraction * 100).rounded()))%"
        }

        /// Другий рядок: «350 з 626 МБ · лишилося ≈ 4 хв».
        var subtitle: String? {
            let parts = [detail, remaining.map { "лишилося \($0)" }].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
    }

    /// Плавний прогрес між звітами (DOCUMENTATION.md §14). Розшифровка звітує лише після пакета вікон,
    /// тож справжня частка росте сходинками. Між звітами показуємо прогноз: остання справжня частка +
    /// швидкість × час, що минув. Швидкість — з цієї фази, а до перших вимірів — з минулих розшифровок
    /// цією моделлю (секунди обробки на секунду аудіо). Прогноз не доходить до наступної сходинки
    /// (≤ 95 % типового кроку) і ніколи не зменшується.
    struct ProgressSmoother {
        private(set) var phase: TranscriptionPhase?
        private var phaseStart = Date()
        private var startFraction = 0.0
        private var lastReal = 0.0
        private var lastRealAt = Date()
        private var steps: [Double] = []
        private(set) var shown = 0.0
        /// Апріорна швидкість (частка за секунду) з минулих розшифровок; nil — невідома.
        let priorRate: Double?

        init(priorSecondsPerAudioSecond: Double? = nil, audioDuration: Double? = nil) {
            if let ratio = priorSecondsPerAudioSecond, ratio > 0, let duration = audioDuration, duration > 0 {
                priorRate = 1 / (ratio * duration)
            } else {
                priorRate = nil
            }
        }

        /// Фази, де частка росте сходинками і її варто згладжувати.
        static func smooths(_ phase: TranscriptionPhase) -> Bool {
            phase == .transcribing || phase == .retrying
        }

        /// Справжній звіт. Повертає частку для показу.
        @discardableResult
        mutating func real(phase: TranscriptionPhase, fraction: Double, at now: Date) -> Double {
            if phase != self.phase {
                self.phase = phase
                phaseStart = now
                startFraction = fraction
                lastReal = fraction
                lastRealAt = now
                steps = []
                shown = fraction
                return shown
            }
            if fraction > lastReal {
                steps.append(fraction - lastReal)
                if steps.count > 8 { steps.removeFirst() }
                lastReal = fraction
                lastRealAt = now
            }
            shown = max(shown, fraction)
            return shown
        }

        /// Швидкість (частка за секунду): виміряна в цій фазі, інакше апріорна.
        var rate: Double? {
            let elapsed = lastRealAt.timeIntervalSince(phaseStart)
            let done = lastReal - startFraction
            if elapsed >= 3, done > 0.005 { return done / elapsed }
            return phase == .transcribing ? priorRate : nil
        }

        /// Прогноз на момент `now`.
        mutating func predict(at now: Date) -> Double {
            guard phase != nil, let rate else { return shown }
            let step = steps.isEmpty ? 0.05 : steps.reduce(0, +) / Double(steps.count)
            let cap = min(0.99, lastReal + step * 0.95)
            let guess = lastReal + rate * now.timeIntervalSince(lastRealAt)
            shown = max(shown, min(cap, guess))
            return shown
        }

        /// Виміряна швидкість розпізнавання (с обробки на с аудіо) — для наступних розшифровок.
        func secondsPerAudioSecond(audioDuration: Double) -> Double? {
            guard phase == .transcribing, audioDuration > 0 else { return nil }
            let done = lastReal - startFraction
            let elapsed = lastRealAt.timeIntervalSince(phaseStart)
            guard done >= 0.2, elapsed > 0 else { return nil }
            return elapsed / (done * audioDuration)
        }
    }

    /// Оцінює час до кінця фази за швидкістю, з якою росте частка від початку цієї фази.
    struct RemainingEstimator {
        private var phase: TranscriptionPhase?
        private var started = Date()
        private var baseline = 0.0

        mutating func estimate(phase: TranscriptionPhase, fraction: Double?) -> String? {
            guard let fraction else {
                self.phase = nil
                return nil
            }
            let now = Date()
            if phase != self.phase {
                self.phase = phase
                started = now
                baseline = fraction
                return nil
            }
            let done = fraction - baseline
            let elapsed = now.timeIntervalSince(started)
            // перші секунди й перші відсотки дають надто шумну оцінку
            guard done >= 0.02, elapsed >= 5, fraction < 1 else { return nil }
            return Self.format(elapsed / done * (1 - fraction))
        }

        static func format(_ seconds: Double) -> String {
            if seconds < 60 { return "< 1 хв" }
            let minutes = Int((seconds / 60).rounded(.up))
            if minutes < 90 { return "≈ \(minutes) хв" }
            return "≈ \(minutes / 60) год \(minutes % 60) хв"
        }
    }

    @Published private(set) var status: Status?
    /// Файл, який розшифровується зараз (для рядка в «Останніх записах»).
    @Published private(set) var currentURL: URL?
    /// Модель поточної розшифровки.
    @Published private(set) var currentModel: TranscriptModel?
    @Published private(set) var queued = 0
    @Published private(set) var lastTranscript: URL?
    @Published var lastError: String?
    /// Модель, яку зараз завантажують кнопкою з налаштувань.
    @Published private(set) var preparing: TranscriptModel?
    @Published private(set) var prepareStatus: Status?
    @Published private(set) var readyModels: Set<TranscriptModel> = []
    /// nil — дозвіл ще не запитувався.
    @Published private(set) var notificationsAllowed: Bool?

    private let settings = AppSettings.shared
    /// Історія записів — джерело для «Останніх записів» у popover.
    let history: RecordingHistory
    private struct QueueItem {
        let url: URL
        /// nil — модель за замовчуванням із налаштувань.
        let model: TranscriptModel?
    }
    private var queue: [QueueItem] = []
    private var worker: Task<Void, Never>?
    private var current: Task<TranscriptionOutcome, Error>?
    private var prepareTask: Task<Void, Never>?
    private var activity: NSObjectProtocol?
    private var estimator = RemainingEstimator()
    private var smoother = ProgressSmoother()
    private var smoothTimer: Timer?
    /// Тривалість аудіо поточного файлу (для апріорної швидкості).
    private var currentDuration: Double = 0
    private var prepareEstimator = RemainingEstimator()

    var isBusy: Bool { status != nil || preparing != nil }

    /// - Parameter preview: для знімків інтерфейсу — історія лише в пам'яті, без сповіщень.
    private let isPreview: Bool

    init(preview: Bool = false) {
        isPreview = preview
        history = RecordingHistory(persistent: !preview)
        if preview { return }
        if let path = UserDefaults.standard.string(forKey: "lastTranscript"),
           FileManager.default.fileExists(atPath: path) {
            lastTranscript = URL(fileURLWithPath: path)
        }
        refreshModels()
        Notifier.shared.setUp()
        Notifier.shared.onRetry = { [weak self] url in self?.enqueue(url) }
        refreshNotificationStatus()
    }

    func refreshNotificationStatus() {
        Task {
            let status = await Notifier.shared.status()
            let allowed: Bool? = switch status {
            case .notDetermined: nil
            case .denied: false
            default: true
            }
            if allowed != notificationsAllowed { notificationsAllowed = allowed }
        }
    }

    func requestNotifications() {
        Task {
            if await Notifier.shared.status() == .notDetermined {
                await Notifier.shared.requestIfNeeded()
            } else if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
            refreshNotificationStatus()
        }
    }

    /// Лише для знімків інтерфейсу: які моделі «є на диску».
    var previewReadyModels: Set<TranscriptModel>? {
        didSet { if let previewReadyModels { readyModels = previewReadyModels } }
    }

    func refreshModels() {
        if let previewReadyModels {
            readyModels = previewReadyModels
            return
        }
        let ready = Set(TranscriptModel.selectable.filter(TranscriptionManager.isModelReady))
        if ready != readyModels { readyModels = ready }
        // Активну модель прибрали з диска поза програмою → моделі не обрано.
        if !isPreview, preparing == nil, let active = settings.transcriptModel, !ready.contains(active) {
            settings.transcriptModel = nil
        }
    }

    // MARK: - Черга транскрибації

    /// Активна модель (nil — не обрано). У знімках інтерфейсу можна підмінити.
    var activeModel: TranscriptModel? { previewNoModel ? nil : settings.transcriptModel }
    /// Лише для знімків інтерфейсу: показати стан «модель не обрано».
    var previewNoModel = false
    /// Розшифрувати нема чим — програма відкриває налаштування, вкладку «Транскрибація».
    var onNeedsModel: (() -> Void)?

    /// Ставить файл у чергу. `model` — для «Розшифрувати знову ▸ <модель>», інакше активна модель.
    /// Без моделі на диску нічого не ставить і просить обрати модель.
    func enqueue(_ url: URL, model: TranscriptModel? = nil) {
        guard currentURL != url, !queue.contains(where: { $0.url == url }) else { return }
        guard let chosen = model ?? activeModel, TranscriptionManager.isModelReady(chosen) else {
            onNeedsModel?()
            return
        }
        queue.append(QueueItem(url: url, model: model))
        queued = queue.count
        history.markQueued(url)
        lastError = nil
        guard worker == nil else { return }
        worker = Task { [weak self] in
            if AppSettings.shared.notifyTranscript {
                // запит дозволу — при першій розшифровці, а не при старті програми
                await Notifier.shared.requestIfNeeded()
                self?.refreshNotificationStatus()
            }
            await self?.drain()
        }
    }

    private struct Finished {
        let audio: URL
        let outcome: TranscriptionOutcome?
        let error: String?
    }

    private func drain() async {
        holdAwake(true)
        var finished: [Finished] = []
        while !queue.isEmpty {
            let item = queue.removeFirst()
            let url = item.url
            queued = queue.count
            let name = url.lastPathComponent
            guard let model = item.model ?? activeModel else {
                // модель видалили, поки файл чекав у черзі
                history.markCancelled(url)
                continue
            }
            currentURL = url
            currentModel = model
            history.markTranscribing(url)
            status = Status(fileName: name, phase: .loading, fraction: nil)
            let options = TranscriptionOptions(
                model: model, language: settings.transcriptLanguage,
                format: settings.transcriptFormat, allowDownload: false, diarize: settings.identifySpeakers)
            estimator = RemainingEstimator()
            currentDuration = history.entry(for: url)?.duration ?? 0
            smoother = ProgressSmoother(priorSecondsPerAudioSecond: Self.storedSpeed(model),
                                        audioDuration: currentDuration)
            startSmoothing()
            let onProgress: TranscriptionManager.ProgressHandler = { [weak self] phase, fraction, detail in
                Task { @MainActor in self?.report(name, phase, fraction, detail) }
            }
            let job = Task.detached(priority: .utility) {
                try await TranscriptionManager.shared.transcribe(url: url, options: options, progress: onProgress)
            }
            current = job
            do {
                let outcome = try await job.value
                lastTranscript = outcome.url
                UserDefaults.standard.set(outcome.url.path, forKey: "lastTranscript")
                if outcome.unrecognized > 0 {
                    lastError = "У «\(outcome.url.lastPathComponent)» не розпізнано фрагментів: \(outcome.unrecognized). "
                        + "Їх позначено в тексті."
                }
                finished.append(Finished(audio: url, outcome: outcome, error: nil))
                history.markFinished(url, outcome: outcome, model: model)
            } catch is CancellationError {
                history.markCancelled(url)
            } catch {
                let message = error.localizedDescription
                lastError = "Не вдалося розшифрувати «\(name)»: \(message)"
                finished.append(Finished(audio: url, outcome: nil, error: message))
                history.markFailed(url, error: message, model: model)
            }
            if let speed = smoother.secondsPerAudioSecond(audioDuration: currentDuration) {
                UserDefaults.standard.set(speed, forKey: Self.speedKey(model))
            }
            current = nil
            currentURL = nil
            currentModel = nil
            refreshModels()
        }
        smoothTimer?.invalidate()
        smoothTimer = nil
        status = nil
        worker = nil
        holdAwake(false)
        notify(finished)
    }

    /// Одне сповіщення на всю чергу.
    private func notify(_ finished: [Finished]) {
        guard settings.notifyTranscript, !finished.isEmpty else { return }
        let sound = settings.notifySound
        if finished.count == 1, let item = finished.first {
            if let outcome = item.outcome {
                let duration = AppModel.timeString(Int(outcome.duration))
                if outcome.unrecognized == 0 {
                    Notifier.shared.post(
                        title: "Транскрипт готовий", body: "\(outcome.url.lastPathComponent) · \(duration)",
                        category: .done, sound: sound, transcript: outcome.url, audio: item.audio)
                } else {
                    Notifier.shared.post(
                        title: "Транскрипт неповний",
                        body: "\(outcome.url.lastPathComponent): не розпізнано фрагментів — \(outcome.unrecognized). "
                            + "Їх позначено в тексті.",
                        category: .incomplete, sound: sound, transcript: outcome.url, audio: item.audio)
                }
            } else {
                Notifier.shared.post(
                    title: "Не вдалося розшифрувати", body: "\(item.audio.lastPathComponent): \(item.error ?? "")",
                    category: .failed, sound: sound, audio: item.audio)
            }
            return
        }
        let done = finished.filter { $0.outcome != nil }
        let incomplete = done.filter { ($0.outcome?.unrecognized ?? 0) > 0 }.count
        let failed = finished.count - done.count
        var details: [String] = []
        if incomplete > 0 { details.append("неповних: \(incomplete)") }
        if failed > 0 { details.append("з помилкою: \(failed)") }
        Notifier.shared.post(
            title: "Готово транскриптів: \(done.count) з \(finished.count)",
            body: details.isEmpty ? "Усі розшифровано повністю." : details.joined(separator: ", ").capitalizedFirst,
            category: .batch, sound: sound,
            folder: (done.first?.outcome?.url ?? finished[0].audio).deletingLastPathComponent())
    }

    // MARK: Плавний прогрес

    private static func speedKey(_ model: TranscriptModel) -> String { "speed.\(model.rawValue)" }

    private static func storedSpeed(_ model: TranscriptModel) -> Double? {
        let value = UserDefaults.standard.double(forKey: speedKey(model))
        return value > 0 ? value : nil
    }

    /// 4 рази на секунду підтягує показану частку до прогнозу (оновлення — лише коли змінився відсоток).
    private func startSmoothing() {
        smoothTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.smoothTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        smoothTimer = timer
    }

    private func smoothTick() {
        guard var current = status, ProgressSmoother.smooths(current.phase), current.fraction != nil,
              smoother.phase == current.phase else { return }
        let rounded = (smoother.predict(at: Date()) * 100).rounded() / 100
        guard rounded > current.fraction ?? 0 else { return }
        current.fraction = rounded
        status = current
    }

    private func report(_ name: String, _ phase: TranscriptionPhase, _ fraction: Double?, _ detail: String?) {
        guard status?.fileName == name else { return }
        var shown = fraction
        if let fraction, ProgressSmoother.smooths(phase) {
            shown = smoother.real(phase: phase, fraction: fraction, at: Date())
        }
        if let next = Self.nextStatus(current: status, name: name, phase: phase, fraction: shown,
                                      realFraction: fraction, detail: detail, estimator: &estimator) {
            status = next
        }
    }

    /// Новий стан, або nil, якщо для користувача нічого не змінилося.
    /// Оновлення — не частіше ніж раз на відсоток, тож інтерфейс і іконка не перемальовуються даремно.
    private static func nextStatus(current: Status?, name: String, phase: TranscriptionPhase, fraction: Double?,
                                   realFraction: Double?, detail: String?,
                                   estimator: inout RemainingEstimator) -> Status? {
        let rounded = fraction.map { ($0 * 100).rounded() / 100 }
        // Оцінка часу — за справжньою часткою, не за прогнозом.
        let remaining = estimator.estimate(phase: phase, fraction: realFraction)
        if let current, current.phase == phase, current.fraction == rounded, current.detail == detail {
            return nil
        }
        return Status(fileName: name, phase: phase, fraction: rounded, detail: detail, remaining: remaining)
    }

    /// Скасовує розшифровку файлу: поточну — зупиняє, з черги — прибирає. Решта черги продовжується.
    func cancel(_ url: URL) {
        if currentURL == url {
            current?.cancel()
        } else if let index = queue.firstIndex(where: { $0.url == url }) {
            queue.remove(at: index)
            queued = queue.count
            history.markCancelled(url)
        }
    }

    /// Модель, якою буде розшифровано файл із черги (nil — немає в черзі або модель за замовчуванням).
    func queuedModel(for url: URL) -> TranscriptModel? {
        queue.first(where: { $0.url == url })?.model
    }

    /// Лише для знімків інтерфейсу: поточна розшифровка без реальної роботи.
    func applyPreview(url: URL?, model: TranscriptModel?, status: Status?) {
        currentURL = url
        currentModel = model
        self.status = status
    }

    /// Скасовує все: поточну розшифровку і чергу.
    func cancelAll() {
        for item in queue { history.markCancelled(item.url) }
        queue.removeAll()
        queued = 0
        current?.cancel()
    }

    /// - Returns: true, якщо файли обрано й поставлено в чергу.
    @discardableResult
    func chooseFileAndTranscribe() -> Bool {
        let panel = NSOpenPanel()
        panel.title = "Транскрибувати існуючий файл"
        panel.prompt = "Транскрибувати"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.mpeg4Audio, .wav, .mp3, .aiff, .audio, .mpeg4Movie, .quickTimeMovie]
        panel.directoryURL = settings.outputFolderURL
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return false }
        panel.urls.forEach { enqueue($0) }
        // Без моделі enqueue відкриває налаштування — тоді popover поверх них не потрібен.
        return activeModel != nil
    }

    /// Розширення, які можна розшифрувати (як у «Транскрибувати файл…»).
    static let acceptedExtensions: Set<String> = ["m4a", "wav", "mp3", "aiff", "aif", "aifc", "caf", "aac",
                                                  "mp4", "m4v", "mov"]

    static func acceptable(_ urls: [URL]) -> [URL] {
        urls.filter { $0.isFileURL && acceptedExtensions.contains($0.pathExtension.lowercased()) }
    }

    /// Файли, перетягнуті на вікно, іконку в рядку меню чи в Dock (REDESIGN.md §9.3): у чергу.
    /// - Returns: скільки файлів поставлено в чергу (0 — нічого не підходить або немає моделі).
    @discardableResult
    func enqueueDropped(_ urls: [URL]) -> Int {
        let files = Self.acceptable(urls)
        guard !files.isEmpty else {
            NSSound.beep()
            return 0
        }
        files.forEach { enqueue($0) }
        return activeModel == nil ? 0 : files.count
    }

    func openLastTranscript() {
        if let lastTranscript { NSWorkspace.shared.open(lastTranscript) }
    }

    // MARK: - Моделі

    func prepare(_ model: TranscriptModel) {
        guard !isBusy else { return }
        preparing = model
        prepareStatus = Status(fileName: model.shortName, phase: .downloading, fraction: 0)
        prepareEstimator = RemainingEstimator()
        lastError = nil
        holdAwake(true)
        prepareTask = Task { [weak self] in
            do {
                try await Task.detached(priority: .utility) {
                    try await TranscriptionManager.shared.prepare(model) { phase, fraction, detail in
                        Task { @MainActor in
                            guard let self, self.preparing == model else { return }
                            if let next = Self.nextStatus(
                                current: self.prepareStatus, name: model.shortName, phase: phase,
                                fraction: fraction, realFraction: fraction, detail: detail,
                                estimator: &self.prepareEstimator) {
                                self.prepareStatus = next
                            }
                        }
                    }
                }.value
            } catch {
                self?.lastError = "Не вдалося завантажити модель \(model.shortName): \(error.localizedDescription)"
            }
            guard let self else { return }
            self.preparing = nil
            self.prepareStatus = nil
            self.refreshModels()
            // Перша завантажена модель (коли активної немає) стає активною автоматично.
            if self.settings.transcriptModel == nil, TranscriptionManager.isModelReady(model) {
                self.settings.transcriptModel = model
            }
            self.holdAwake(false)
        }
    }

    func delete(_ model: TranscriptModel) {
        guard !isBusy else { return }
        TranscriptionManager.deleteModel(model)
        refreshModels()
        // Активну модель видалили з диска → моделі не обрано (знову сповіщення в popover).
        if settings.transcriptModel == model { settings.transcriptModel = nil }
    }

    private func holdAwake(_ hold: Bool) {
        if hold, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .idleSystemSleepDisabled], reason: "Транскрибація аудіо")
        } else if !hold, let token = activity, status == nil, preparing == nil {
            ProcessInfo.processInfo.endActivity(token)
            activity = nil
        }
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
