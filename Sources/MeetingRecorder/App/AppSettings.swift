import AppKit
import Carbon.HIToolbox

struct HotKey: Codable, Equatable {
    var keyCode: UInt32
    /// NSEvent.ModifierFlags.rawValue (лише cmd/opt/ctrl/shift)
    var modifiers: UInt
    var label: String

    var carbonModifiers: UInt32 {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        var result: UInt32 = 0
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.control) { result |= UInt32(controlKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        return result
    }

    var display: String {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        var s = ""
        if flags.contains(.control) { s += "⌃" }
        if flags.contains(.option) { s += "⌥" }
        if flags.contains(.shift) { s += "⇧" }
        if flags.contains(.command) { s += "⌘" }
        return s + label
    }

    static let defaultModifiers = NSEvent.ModifierFlags([.control, .option, .command]).rawValue
    static let defaultToggle = HotKey(keyCode: UInt32(kVK_ANSI_R), modifiers: defaultModifiers, label: "R")
    static let defaultPause = HotKey(keyCode: UInt32(kVK_ANSI_P), modifiers: defaultModifiers, label: "P")
    static let defaultRecords = HotKey(keyCode: UInt32(kVK_ANSI_L), modifiers: defaultModifiers, label: "L")
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let store = UserDefaults.standard

    @Published var outputFolder: String { didSet { store.set(outputFolder, forKey: "outputFolder") } }
    @Published var format: FileFormat { didSet { store.set(format.rawValue, forKey: "format") } }
    @Published var bitrate: Int { didSet { store.set(bitrate, forKey: "bitrate") } }
    @Published var channelMode: ChannelMode { didSet { store.set(channelMode.rawValue, forKey: "channelMode") } }
    /// Порожній рядок — системний пристрій за замовчуванням.
    @Published var micUID: String { didSet { store.set(micUID, forKey: "micUID") } }
    @Published var micEnabled: Bool { didSet { store.set(micEnabled, forKey: "micEnabled") } }
    @Published var systemEnabled: Bool { didSet { store.set(systemEnabled, forKey: "systemEnabled") } }
    @Published var micGainDB: Double { didSet { store.set(micGainDB, forKey: "micGainDB") } }
    @Published var systemGainDB: Double { didSet { store.set(systemGainDB, forKey: "systemGainDB") } }
    @Published var showTimerInMenuBar: Bool { didSet { store.set(showTimerInMenuBar, forKey: "showTimerInMenuBar") } }
    @Published var optimizeM4A: Bool { didSet { store.set(optimizeM4A, forKey: "optimizeM4A") } }
    @Published var autoTranscribe: Bool { didSet { store.set(autoTranscribe, forKey: "autoTranscribe") } }
    /// Діаризація після розпізнавання: «Спікер N» / «Співрозмовник N».
    @Published var identifySpeakers: Bool { didSet { store.set(identifySpeakers, forKey: "identifySpeakers") } }
    @Published var notifyTranscript: Bool { didSet { store.set(notifyTranscript, forKey: "notifyTranscript") } }
    @Published var notifySound: Bool { didSet { store.set(notifySound, forKey: "notifySound") } }
    /// Сповіщення «Джерело не записується» (джерело мовчить > 15 с під час запису).
    @Published var notifySourceProblem: Bool {
        didSet { store.set(notifySourceProblem, forKey: "notifySourceProblem") }
    }
    @Published var showTranscriptPercent: Bool {
        didSet { store.set(showTranscriptPercent, forKey: "showTranscriptPercent") }
    }
    /// Активна модель розшифровки. nil — моделі не обрано (REDESIGN.md §5): автотранскрибація не запускається,
    /// записи лишаються «Лише аудіо». Активною може бути лише модель, що є на диску.
    @Published var transcriptModel: TranscriptModel? {
        didSet {
            if let transcriptModel {
                store.set(transcriptModel.rawValue, forKey: "transcriptModel")
            } else {
                store.removeObject(forKey: "transcriptModel")
            }
        }
    }
    @Published var transcriptLanguage: TranscriptLanguage { didSet { store.set(transcriptLanguage.rawValue, forKey: "transcriptLanguage") } }
    @Published var transcriptFormat: TranscriptFormat { didSet { store.set(transcriptFormat.rawValue, forKey: "transcriptFormat") } }
    @Published var toggleHotKey: HotKey? { didSet { save(toggleHotKey, "toggleHotKey") } }
    @Published var pauseHotKey: HotKey? { didSet { save(pauseHotKey, "pauseHotKey") } }
    /// Відкрити вікно записів (REDESIGN.md §9.2).
    @Published var recordsHotKey: HotKey? { didSet { save(recordsHotKey, "recordsHotKey") } }

    static var defaultFolder: String {
        (FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents"))
            .appendingPathComponent("Recordings").path
    }

    private init() {
        store.register(defaults: [
            "micEnabled": true, "systemEnabled": true, "bitrate": 160_000,
            "showTimerInMenuBar": true, "optimizeM4A": true, "autoTranscribe": true, "identifySpeakers": true,
            "notifyTranscript": true, "notifySound": true, "notifySourceProblem": true, "showTranscriptPercent": false,
        ])
        outputFolder = store.string(forKey: "outputFolder") ?? Self.defaultFolder
        format = FileFormat(rawValue: store.string(forKey: "format") ?? "") ?? .m4a
        bitrate = store.integer(forKey: "bitrate")
        channelMode = ChannelMode(rawValue: store.string(forKey: "channelMode") ?? "") ?? .mixStereo
        micUID = store.string(forKey: "micUID") ?? ""
        micEnabled = store.bool(forKey: "micEnabled")
        systemEnabled = store.bool(forKey: "systemEnabled")
        micGainDB = store.double(forKey: "micGainDB")
        systemGainDB = store.double(forKey: "systemGainDB")
        showTimerInMenuBar = store.bool(forKey: "showTimerInMenuBar")
        // Перепакування M4A після зупинки — завжди (перемикач прибрано, REDESIGN.md §7).
        optimizeM4A = true
        autoTranscribe = store.bool(forKey: "autoTranscribe")
        identifySpeakers = store.bool(forKey: "identifySpeakers")
        notifyTranscript = store.bool(forKey: "notifyTranscript")
        notifySound = store.bool(forKey: "notifySound")
        notifySourceProblem = store.bool(forKey: "notifySourceProblem")
        showTranscriptPercent = store.bool(forKey: "showTranscriptPercent")
        let storedModel = TranscriptModel(rawValue: store.string(forKey: "transcriptModel") ?? "")
        // Збережена модель лишається активною, лише якщо вона є на диску; за замовчуванням — жодної.
        transcriptModel = storedModel.flatMap {
            TranscriptModel.selectable.contains($0) && TranscriptionManager.isModelReady($0) ? $0 : nil
        }
        transcriptLanguage = TranscriptLanguage(rawValue: store.string(forKey: "transcriptLanguage") ?? "") ?? .uk
        transcriptFormat = TranscriptFormat(rawValue: store.string(forKey: "transcriptFormat") ?? "") ?? .md
        toggleHotKey = Self.load(store, "toggleHotKey", fallback: .defaultToggle)
        pauseHotKey = Self.load(store, "pauseHotKey", fallback: .defaultPause)
        recordsHotKey = Self.load(store, "recordsHotKey", fallback: .defaultRecords)
    }

    private func save(_ key: HotKey?, _ name: String) {
        // порожні дані = «гарячу клавішу вимкнено»
        store.set(key.flatMap { try? JSONEncoder().encode($0) } ?? Data(), forKey: name)
    }

    private static func load(_ store: UserDefaults, _ name: String, fallback: HotKey) -> HotKey? {
        guard let data = store.data(forKey: name) else { return fallback }
        return try? JSONDecoder().decode(HotKey.self, from: data)
    }

    var micGain: Float { Float(pow(10, micGainDB / 20)) }
    var systemGain: Float { Float(pow(10, systemGainDB / 20)) }

    var outputFolderURL: URL {
        URL(fileURLWithPath: (outputFolder as NSString).expandingTildeInPath, isDirectory: true)
    }

}
