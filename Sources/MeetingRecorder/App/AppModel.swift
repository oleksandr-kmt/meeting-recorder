import AppKit
import AVFoundation
import Combine
import IOKit.pwr_mgt
import ServiceManagement

/// Згладжені рівні для VU-метрів (оновлюються ~30 разів/с, поки відкрите меню).
@MainActor
final class LevelModel: ObservableObject {
    @Published var mic: Float = 0
    @Published var system: Float = 0
    @Published var micPeak: Float = 0
    @Published var systemPeak: Float = 0
    /// Стрічка гучності для картки керування: останні 36 значень (≈3,6 с при 10 оновленнях/с).
    @Published private(set) var history: [Float] = Array(repeating: 0, count: 36)
    private var micHoldAge = 0
    private var systemHoldAge = 0

    /// Лінійна амплітуда → позиція 0…1 на шкалі -60…0 dBFS.
    private static func scale(_ amplitude: Float) -> Float {
        let db = 20 * log10(max(amplitude, 1e-6))
        return max(0, min(1, (db + 60) / 60))
    }

    func update(mic m: (peak: Float, rms: Float), system s: (peak: Float, rms: Float)) {
        func smooth(_ current: Float, _ target: Float) -> Float {
            target > current ? target : max(target, current - 0.035)
        }
        func hold(_ peak: inout Float, _ age: inout Int, _ value: Float) {
            if value >= peak {
                peak = value
                age = 0
            } else {
                age += 1
                if age > 30 { peak = max(value, peak - 0.02) }
            }
        }
        mic = smooth(mic, Self.scale(m.rms))
        system = smooth(system, Self.scale(s.rms))
        var mp = micPeak, sp = systemPeak
        hold(&mp, &micHoldAge, Self.scale(m.peak))
        hold(&sp, &systemHoldAge, Self.scale(s.peak))
        micPeak = mp
        systemPeak = sp
    }

    func pushHistory() {
        var next = history
        next.removeFirst()
        next.append(max(mic, system))
        history = next
    }

    func reset() {
        mic = 0; system = 0; micPeak = 0; systemPeak = 0
        history = Array(repeating: 0, count: history.count)
    }

    /// Лише для знімків інтерфейсу (`--render-popover`): фіксовані рівні замість живого звуку.
    func applyPreview(mic: Float, system: Float, history: [Float]) {
        self.mic = mic
        self.system = system
        micPeak = mic
        systemPeak = system
        self.history = history.count == self.history.count ? history : self.history
    }
}

/// Таймер, розмір файлу та фаза блимання індикатора.
@MainActor
final class TickerModel: ObservableObject {
    @Published var elapsedSeconds = 0
    @Published var fileSize: Int64 = 0
    @Published var blink = false
}

/// Вкладки вікна налаштувань (щоб відкривати потрібну з popover).
enum SettingsTab: String {
    case files, audio, transcription, system
}

/// Проблема джерела з урахуванням тривалості.
enum SourceIssue: Equatable {
    case none
    /// ⚠ у рядку джерела (збій триває > 5 с).
    case warning
    /// Збій триває > 30 с — замість перемикача кнопка «Повторити» (лише системний звук).
    case stalled

    /// Пороги з REDESIGN.md §4: коротші за 5 с збої не показуємо; після 30 с — ручний перезапуск.
    static let warningAfter: TimeInterval = 5
    static let alertAfter: TimeInterval = 15
    static let stalledAfter: TimeInterval = 30

    static func system(age: TimeInterval) -> SourceIssue {
        age >= stalledAfter ? .stalled : age >= warningAfter ? .warning : .none
    }

    /// Для мікрофона «Повторити» немає: допоможе лише підключити пристрій.
    static func mic(age: TimeInterval) -> SourceIssue {
        age >= warningAfter ? .warning : .none
    }
}

@MainActor
final class AppModel: ObservableObject {
    enum State { case idle, recording, paused }

    @Published private(set) var state: State = .idle
    /// Значення, що змінюються щосекунди, винесені в окремий об'єкт (`ticker`),
    /// щоб їх оновлення не перемальовувало весь popover і вікно налаштувань.
    let ticker = TickerModel()
    private(set) var elapsedSeconds: Int {
        get { ticker.elapsedSeconds }
        set { if ticker.elapsedSeconds != newValue { ticker.elapsedSeconds = newValue } }
    }
    private(set) var fileSize: Int64 {
        get { ticker.fileSize }
        set { if ticker.fileSize != newValue { ticker.fileSize = newValue } }
    }
    private(set) var blink: Bool {
        get { ticker.blink }
        set { if ticker.blink != newValue { ticker.blink = newValue } }
    }
    @Published private(set) var micDevices: [MicDevice] = []
    @Published private(set) var defaultMicName = ""
    @Published private(set) var activeMicName: String?
    @Published private(set) var systemProblem: String?
    /// Проблема джерела під час запису з урахуванням тривалості (REDESIGN.md §4): коротші збої не показуємо.
    @Published private(set) var micIssue: SourceIssue = .none
    @Published private(set) var systemIssue: SourceIssue = .none
    /// Будь-яке ⚠ джерела триває > 15 с під час запису → помаранчева крапка в Menu Bar.
    @Published private(set) var sourceAlert = false
    /// У цьому сеансі натиснули «Дозволити» запис екрана, а дозвіл ще не діє — macOS застосує його після перезапуску.
    @Published private(set) var screenRestartNeeded = false
    /// Вкладка, на якій відкривається вікно налаштувань.
    @Published var settingsTab: SettingsTab = .files
    /// Відкриває вікно налаштувань (задає AppDelegate).
    var openSettingsHandler: ((SettingsTab?) -> Void)?
    @Published var errorMessage: String?
    @Published private(set) var lastSavedURL: URL?
    @Published private(set) var micPermission: AVAuthorizationStatus = .notDetermined
    @Published private(set) var screenPermission = false
    @Published private(set) var launchAtLogin = false
    @Published private(set) var hotKeyProblem: String?

    let settings = AppSettings.shared
    let levels = LevelModel()
    /// Знімки інтерфейсу (`--render-popover`): історія лише в пам'яті, без сповіщень. Ставити до створення AppModel.
    static var previewMode = false
    let transcription = TranscriptionModel(preview: AppModel.previewMode)
    private var recordingStartedAt = Date()
    private var recordingMode: ChannelMode = .mixStereo
    private var recordingFormat: FileFormat = .m4a
    private let engine = RecorderEngine()
    private var hardwareObserver: AudioHardwareObserver?
    private var timer: Timer?
    private var popoverVisible = false
    private var cancellables: Set<AnyCancellable> = []
    private var sleepAssertion: IOPMAssertionID = 0
    private var activity: NSObjectProtocol?
    private var starting = false
    private var appliedHotKeys: [HotKey?]?
    private var historyTick = 0
    private var systemProblemSince: Date?
    private var micMissingSince: Date?
    /// Джерела, про які вже надіслано сповіщення в цьому записі.
    private var notifiedSources: Set<String> = []
    private var screenRequestedThisSession = false
    /// Шкали до запису: захоплення працює лише поки відкритий popover (індикатори приватності macOS).
    private var monitoringMic = false
    private var monitoringSystem = false
    private var monitoredMicUID: String?

    var isActive: Bool { state != .idle }

    /// Лише для знімків інтерфейсу (`--render-popover`): виставляє стан без реального запису.
    /// Налаштувань (UserDefaults) не змінює.
    func applyPreview(state: State, elapsed: Int, fileSize: Int64, blink: Bool, micGranted: Bool,
                      screenGranted: Bool, activeMic: String?, systemProblem: String?) {
        self.state = state
        elapsedSeconds = elapsed
        self.fileSize = fileSize
        self.blink = blink
        micPermission = micGranted ? .authorized : .notDetermined
        screenPermission = screenGranted
        activeMicName = activeMic
        self.systemProblem = systemProblem
        errorMessage = nil
        micIssue = .none
        systemIssue = .none
        sourceAlert = false
        screenRestartNeeded = false
    }

    /// Лише для знімків інтерфейсу: стани проблем джерел без очікування порогів.
    func applyPreviewIssues(mic: SourceIssue = .none, system: SourceIssue = .none, alert: Bool = false,
                            restartNeeded: Bool = false) {
        micIssue = mic
        systemIssue = system
        sourceAlert = alert
        screenRestartNeeded = restartNeeded
    }

    init() {
        engine.onFailure = { [weak self] error in
            MainActor.assumeIsolated { self?.handleFailure(error) }
        }
        engine.mic.onDeviceChange = { [weak self] name in
            Task { @MainActor in self?.activeMicName = name }
        }
        engine.system.sink.onStatus = { [weak self] problem in
            Task { @MainActor in self?.setSystemProblem(problem) }
        }
        hardwareObserver = AudioHardwareObserver { [weak self] event in
            Task { @MainActor in self?.hardwareChanged(event) }
        }
        settings.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.applySettings() } }
            .store(in: &cancellables)
        if !AppModel.previewMode {
            transcription.history.importExistingIfEmpty(folder: settings.outputFolderURL)
        }
        transcription.onNeedsModel = { [weak self] in self?.openSettings(.transcription) }
        refreshDevices()
        refreshPermissions()
        applySettings()
    }

    // MARK: - Запис

    func toggleRecording() {
        if isActive { stop() } else { start() }
    }

    func togglePause() {
        switch state {
        case .recording:
            engine.pause()
            state = .paused
        case .paused:
            engine.resume()
            state = .recording
        case .idle:
            break
        }
    }

    func start() {
        guard state == .idle, !starting else { return }
        errorMessage = nil
        guard settings.micEnabled || settings.systemEnabled else {
            errorMessage = "Увімкніть хоча б одне джерело: мікрофон або системний звук."
            return
        }
        if settings.micEnabled, AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            starting = true
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor in
                    self?.starting = false
                    self?.refreshPermissions()
                    self?.beginRecording()
                }
            }
            return
        }
        beginRecording()
    }

    private func beginRecording() {
        guard state == .idle else { return }
        refreshPermissions()
        var warnings: [String] = []
        if settings.micEnabled, micPermission != .authorized {
            warnings.append("Немає доступу до мікрофона — він не записується.")
        }
        if settings.systemEnabled, !CGPreflightScreenCaptureAccess() {
            CGRequestScreenCaptureAccess()
            warnings.append("Надайте дозвіл «Запис екрана та системного звуку» і перезапустіть програму.")
        }
        var created: URL?
        do {
            let now = Date()
            // Кожен запис — у власній теці, створеній на старті (REDESIGN.md §3.5).
            let url = try RecordingFiles.newRecording(in: settings.outputFolderURL, date: now,
                                                      fileExtension: settings.format.rawValue)
            created = url.deletingLastPathComponent()
            engine.setGains(mic: settings.micGain, system: settings.systemGain)
            recordingMode = settings.channelMode
            recordingFormat = settings.format
            recordingStartedAt = now
            try engine.start(.init(
                url: url, format: settings.format, bitrate: settings.bitrate, mode: settings.channelMode,
                micEnabled: settings.micEnabled, systemEnabled: settings.systemEnabled,
                micUID: settings.micUID.isEmpty ? nil : settings.micUID))
        } catch {
            // Порожня тека від невдалого старту не потрібна.
            if let created, (try? FileManager.default.contentsOfDirectory(atPath: created.path))?.isEmpty ?? false {
                try? FileManager.default.removeItem(at: created)
            }
            errorMessage = "Не вдалося почати запис: \(error.localizedDescription)"
            return
        }
        errorMessage = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
        setSystemProblem(nil)
        micMissingSince = nil
        notifiedSources = []
        updateIssues()
        // Запис бере джерела на себе: моніторинг до запису більше не потрібен.
        monitoringMic = false
        monitoringSystem = false
        lastSavedURL = nil
        elapsedSeconds = 0
        fileSize = 0
        state = .recording
        holdSystemAwake(true)
        rescheduleTimer()
    }

    /// - Parameter postProcess: перепакування M4A та автоматична транскрибація після зупинки
    ///   (вимикається при закритті програми: процес зараз завершиться).
    func stop(postProcess: Bool = true, completion: (() -> Void)? = nil) {
        guard isActive else {
            completion?()
            return
        }
        state = .idle
        holdSystemAwake(false)
        rescheduleTimer()
        levels.reset()
        activeMicName = nil
        setSystemProblem(nil)
        micMissingSince = nil
        updateIssues()
        let mode = recordingMode
        let format = recordingFormat
        engine.stop(optimize: false) { [weak self] url, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                let snapshot = self.engine.progress()
                self.fileSize = snapshot.bytes
                self.elapsedSeconds = Int(Double(snapshot.frames) / AudioConst.sampleRate)
                self.lastSavedURL = url
                if let error {
                    self.errorMessage = "Помилка під час збереження: \(error.localizedDescription)"
                }
                if let url {
                    let timeline = self.engine.timeline()
                    ChannelTag.write(mode, to: url)
                    PauseTag.write(timeline.pauses, to: url)
                    if timeline.droppedSeconds > 0 {
                        self.errorMessage = "Під час запису не записано \(Int(timeline.droppedSeconds.rounded())) с: "
                            + "програма не отримувала процесорного часу."
                    }
                    // Новий рядок зверху «Останніх записів»: «У черзі» до старту розшифровки або «Лише аудіо».
                    // Без активної моделі автотранскрибація не запускається — запис лишається «Лише аудіо».
                    let willTranscribe = postProcess && error == nil && self.settings.autoTranscribe
                        && self.transcription.activeModel != nil
                    self.transcription.history.addRecording(
                        url: url, date: self.recordingStartedAt,
                        duration: Double(snapshot.frames) / AudioConst.sampleRate,
                        status: willTranscribe ? .queued : .audioOnly,
                        pauses: timeline.pauses, droppedSeconds: timeline.droppedSeconds)
                    if postProcess, error == nil {
                        self.finishInBackground(url, mode: mode, format: format, pauses: timeline.pauses)
                    }
                }
                // Двигун щойно зупинив джерела; якщо popover відкритий — повертаємо шкали.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.updateMonitoring() }
                completion?()
            }
        }
    }

    /// Після зупинки: перепакувати M4A у стандартний контейнер, потім (за налаштуванням) розшифрувати.
    private func finishInBackground(_ url: URL, mode: ChannelMode, format: FileFormat, pauses: [RecordingPause]) {
        let optimize = settings.optimizeM4A && format == .m4a
        let transcribe = settings.autoTranscribe && transcription.activeModel != nil
        Task { [weak self] in
            if optimize {
                _ = await Task.detached(priority: .utility) { await M4AOptimizer.defragment(url: url) }.value
                ChannelTag.write(mode, to: url) // перепакований файл — новий, позначки ставимо знову
                PauseTag.write(pauses, to: url)
            }
            if transcribe { self?.transcription.enqueue(url) }
        }
    }

    private func handleFailure(_ error: Error) {
        state = .idle
        holdSystemAwake(false)
        rescheduleTimer()
        levels.reset()
        errorMessage = "Запис зупинено через помилку: \(error.localizedDescription). Записане до цього моменту збережено."
        NSSound.beep()
    }

    // MARK: - Таймер UI

    func setPopoverVisible(_ visible: Bool) {
        popoverVisible = visible
        if visible {
            transcription.history.pruneMissing()
            refreshDevices()
            refreshPermissions()
        }
        updateMonitoring()
        rescheduleTimer()
    }

    /// Відкриває вікно записів на записі `audio` (nil — на вже обраному або найновішому). REDESIGN.md §9.
    var openRecordsHandler: ((URL?) -> Void)?

    func openRecords(_ audio: URL?) {
        openRecordsHandler?(audio)
    }

    /// Відкриває налаштування на потрібній вкладці (nil — на останній відкритій).
    func openSettings(_ tab: SettingsTab? = nil) {
        if let tab { settingsTab = tab }
        openSettingsHandler?(tab)
    }

    // MARK: - Шкали до запису

    /// Вмикає захоплення для шкал, поки popover відкритий і запису немає; інакше вимикає.
    func updateMonitoring() {
        guard !AppModel.previewMode else { return }
        let idleVisible = popoverVisible && state == .idle
        let wantMic = idleVisible && settings.micEnabled && micPermission == .authorized
        let wantSystem = idleVisible && settings.systemEnabled && screenPermission
        let micUID = settings.micUID.isEmpty ? nil : settings.micUID
        if wantMic != monitoringMic {
            monitoringMic = wantMic
            monitoredMicUID = micUID
            if wantMic {
                engine.mic.start(preferredUID: micUID)
            } else {
                engine.mic.stop()
                // Захоплення зупинено: підпис знову показує обраний пристрій, а не останній фактичний.
                if state == .idle { activeMicName = nil }
            }
        } else if wantMic, micUID != monitoredMicUID {
            // Обрали інший мікрофон у меню, поки popover відкритий: перемикаємо захоплення для шкали.
            monitoredMicUID = micUID
            engine.mic.setPreferred(uid: micUID)
        }
        if wantSystem != monitoringSystem {
            monitoringSystem = wantSystem
            let system = engine.system
            Task { if wantSystem { await system.start() } else { await system.stop() } }
        }
        if !wantMic && !wantSystem && state == .idle { levels.reset() }
    }

    // MARK: - Проблеми джерел (REDESIGN.md §4)

    private func setSystemProblem(_ problem: String?) {
        systemProblem = problem
        if problem == nil {
            systemProblemSince = nil
        } else if systemProblemSince == nil {
            systemProblemSince = Date()
        }
        updateIssues()
    }

    /// Перераховує стани проблем з урахуванням тривалості: ⚠ після 5 с, «Повторити» після 30 с,
    /// крапка в Menu Bar і сповіщення після 15 с.
    private func updateIssues(now: Date = Date()) {
        let recording = isActive
        // Мікрофон: увімкнений, доступ є, а пристрою немає.
        let micMissing = recording && settings.micEnabled && micPermission == .authorized && activeMicName == nil
        if micMissing { micMissingSince = micMissingSince ?? now } else { micMissingSince = nil }
        let micAge = micMissingSince.map { now.timeIntervalSince($0) } ?? 0
        let systemAge = recording && settings.systemEnabled ? (systemProblemSince.map { now.timeIntervalSince($0) } ?? 0) : 0

        let newMic = SourceIssue.mic(age: micAge)
        let newSystem = SourceIssue.system(age: systemAge)
        if newMic != micIssue { micIssue = newMic }
        if newSystem != systemIssue { systemIssue = newSystem }

        let alertAfter = SourceIssue.alertAfter
        let alert = recording && (micAge >= alertAfter || systemAge >= alertAfter)
        if alert != sourceAlert { sourceAlert = alert }
        if recording, settings.notifySourceProblem {
            if micAge >= alertAfter { notifySource("mic", title: "Мікрофон не записується") }
            if systemAge >= alertAfter { notifySource("system", title: "Системний звук не записується") }
        }
    }

    /// Одне сповіщення на джерело за запис.
    private func notifySource(_ key: String, title: String) {
        guard !notifiedSources.contains(key) else { return }
        notifiedSources.insert(key)
        let sound = settings.notifySound
        Task {
            await Notifier.shared.requestIfNeeded()
            Notifier.shared.post(title: title, body: "Запис триває, але у файл іде тиша. Відкрийте MeetingRecorder, щоб перевірити.",
                                 category: .source, sound: sound)
        }
    }

    /// «Повторити» для системного звуку: ручний перезапуск потоку.
    func retrySystemAudio() {
        engine.outputDeviceChanged()
    }

    private func rescheduleTimer() {
        timer?.invalidate()
        timer = nil
        guard isActive || popoverVisible else { return }
        let interval = popoverVisible ? 1.0 / 30 : 0.5
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.uiTick() }
        }
        t.tolerance = interval / 5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func uiTick() {
        let snapshot = engine.progress()
        let seconds = Int(Double(snapshot.frames) / AudioConst.sampleRate)
        if seconds != elapsedSeconds { elapsedSeconds = seconds }
        if snapshot.bytes != fileSize { fileSize = snapshot.bytes }
        let phase = Int(Date.timeIntervalSinceReferenceDate * 1.6) % 2 == 0
        if phase != blink { blink = phase }
        if isActive { updateIssues() }
        if popoverVisible {
            var mic = engine.mic.level.take()
            var system = engine.system.sink.level.take()
            let mg = settings.micEnabled ? settings.micGain : 0
            let sg = settings.systemEnabled ? settings.systemGain : 0
            mic = (mic.peak * mg, mic.rms * mg)
            system = (system.peak * sg, system.rms * sg)
            levels.update(mic: mic, system: system)
            // Стрічка гучності — 10 разів/с; на паузі застигає.
            historyTick += 1
            if state == .recording, historyTick % 3 == 0 { levels.pushHistory() }
        }
    }

    // MARK: - Налаштування, пристрої, дозволи

    private func applySettings() {
        engine.setGains(mic: settings.micGain, system: settings.systemGain)
        if isActive {
            let uid = settings.micUID.isEmpty ? nil : settings.micUID
            engine.setMicEnabled(settings.micEnabled, uid: uid)
            engine.setSystemEnabled(settings.systemEnabled)
            engine.mic.setPreferred(uid: uid)
            if !settings.systemEnabled { setSystemProblem(nil) }
        }
        updateMonitoring()
        let keys = [settings.toggleHotKey, settings.pauseHotKey, settings.recordsHotKey]
        guard keys != appliedHotKeys else { return }
        appliedHotKeys = keys
        var problems: [String] = []
        if !HotKeyCenter.shared.set(id: 1, hotKey: settings.toggleHotKey, handler: { [weak self] in self?.toggleRecording() }) {
            problems.append("Start/Stop")
        }
        if !HotKeyCenter.shared.set(id: 2, hotKey: settings.pauseHotKey, handler: { [weak self] in self?.togglePause() }) {
            problems.append("Pause/Resume")
        }
        if !HotKeyCenter.shared.set(id: 3, hotKey: settings.recordsHotKey, handler: { [weak self] in self?.openRecords(nil) }) {
            problems.append("Вікно записів")
        }
        hotKeyProblem = problems.isEmpty ? nil : "Комбінація зайнята іншою програмою: \(problems.joined(separator: ", "))"
    }

    private func hardwareChanged(_ event: AudioHardwareObserver.Event) {
        refreshDevices()
        switch event {
        case .defaultInput, .deviceList:
            engine.mic.environmentChanged()
        case .defaultOutput:
            if isActive, settings.systemEnabled { engine.outputDeviceChanged() }
        }
    }

    func refreshDevices() {
        let devices = AudioDevices.inputDevices()
        if devices != micDevices { micDevices = devices }
        let name = AudioDevices.defaultInputDevice()?.localizedName ?? ""
        if name != defaultMicName { defaultMicName = name }
    }

    func refreshPermissions() {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio)
        if mic != micPermission { micPermission = mic }
        let screen = CGPreflightScreenCaptureAccess()
        if screen != screenPermission { screenPermission = screen }
        let restart = screenRequestedThisSession && !screen
        if restart != screenRestartNeeded { screenRestartNeeded = restart }
        updateMonitoring()
        let login = SMAppService.mainApp.status == .enabled
        if login != launchAtLogin { launchAtLogin = login }
    }

    func requestMicPermission() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor in self?.refreshPermissions() }
            }
        } else {
            openPrivacySettings("Privacy_Microphone")
        }
    }

    /// macOS не розрізняє «ще не питали» і «заборонено» для запису екрана, тож пам'ятаємо, що запит уже показували:
    /// перший раз — системний запит, далі — одразу Параметри › Запис екрана.
    func requestScreenPermission() {
        let key = "screenAccessRequested"
        if UserDefaults.standard.bool(forKey: key) {
            openPrivacySettings("Privacy_ScreenCapture")
        } else {
            UserDefaults.standard.set(true, forKey: key)
            if !CGRequestScreenCaptureAccess() { openPrivacySettings("Privacy_ScreenCapture") }
        }
        screenRequestedThisSession = true
        refreshPermissions()
    }

    func openPrivacySettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorMessage = "Автозапуск: \(error.localizedDescription)"
        }
        refreshPermissions()
    }

    func openRecordingsFolder() {
        let url = settings.outputFolderURL
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    func revealLastRecording() {
        if let lastSavedURL { NSWorkspace.shared.activateFileViewerSelecting([lastSavedURL]) }
    }

    // MARK: - Блокування сну

    private func holdSystemAwake(_ hold: Bool) {
        if hold {
            if sleepAssertion == 0 {
                var id: IOPMAssertionID = 0
                let result = IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "MeetingRecorder: триває запис" as CFString, &id)
                if result == kIOReturnSuccess { sleepAssertion = id }
            }
            if activity == nil {
                // також вимикає App Nap, щоб таймери запису не пригальмовувались у фоні
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled], reason: "Запис аудіо")
            }
        } else {
            if sleepAssertion != 0 {
                IOPMAssertionRelease(sleepAssertion)
                sleepAssertion = 0
            }
            if let activity {
                ProcessInfo.processInfo.endActivity(activity)
                self.activity = nil
            }
        }
    }

    // MARK: - Форматування

    static func timeString(_ seconds: Int) -> String {
        String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    static func sizeString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
