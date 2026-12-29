import AppKit
import AVFoundation

/// Запис у списку «Останні записи».
struct HistoryEntry: Codable, Identifiable, Equatable {
    enum Status: String, Codable {
        /// Є лише аудіо (автотранскрибацію вимкнено або розшифровку скасовано).
        case audioOnly
        case queued
        case transcribing
        /// Транскрипт готовий, усе розпізнано.
        case ready
        /// Транскрипт є, але частину фрагментів не розпізнано.
        case incomplete
        /// Розшифровка не вдалася цілком.
        case failed
    }

    var id = UUID()
    var audioPath: String
    var transcriptPath: String?
    var date: Date
    /// Тривалість запису, с (0 — ще невідома).
    var duration: Double
    var status: Status
    /// Частка запису, яку не вдалося розпізнати (0…1).
    var unrecognizedFraction: Double = 0
    var unrecognizedCount: Int = 0
    /// `TranscriptModel.shortName`, якою зроблено транскрипт.
    var model: String?
    var words: Int?
    var errorText: String?
    /// Статус до постановки в чергу: до нього повертаємось, якщо розшифровку скасували.
    var statusBeforeQueue: Status?
    /// Паузи запису (стики частин у файлі).
    var pauses: [RecordingPause]?
    /// Секунди реального часу, що не потрапили у файл (> 0 — була втрата).
    var droppedSeconds: Double?
    /// Назва від користувача («Синк продукту»); nil — лише дата.
    var title: String?
    /// Імена спікерів: мітка з розшифровки («Спікер 1») → ім'я («Настя»). Самі імена вже записано в транскрипт;
    /// це — щоб знати початкову мітку (REDESIGN.md §9.4).
    var speakerNames: [String: String]?

    var audioURL: URL { URL(fileURLWithPath: audioPath) }
    var transcriptURL: URL? { transcriptPath.map { URL(fileURLWithPath: $0) } }
    var hasTranscript: Bool { status == .ready || status == .incomplete }
}

/// Історія записів і розшифровок. Зберігає її програма (JSON в Application Support), а не сканування теки:
/// так у список потрапляють і сторонні файли з «Транскрибувати файл…».
@MainActor
final class RecordingHistory: ObservableObject {
    @Published private(set) var entries: [HistoryEntry] = []

    private let fileURL: URL?
    private static let limit = 300

    /// - Parameters:
    ///   - persistent: false — лише в пам'яті (знімки інтерфейсу), файл не читається й не пишеться.
    ///   - storage: інший файл історії (перевірки); за замовчуванням Application Support/MeetingRecorder/history.json.
    init(persistent: Bool = true, storage: URL? = nil) {
        guard persistent else {
            fileURL = nil
            return
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let folder = support.appendingPathComponent("MeetingRecorder", isDirectory: true)
        let url = storage ?? folder.appendingPathComponent("history.json")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        fileURL = url
        if let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([HistoryEntry].self, from: data) {
            // Черга не переживає перезапуску програми: незавершене повертаємо до попереднього стану.
            entries = saved.map { entry in
                var entry = entry
                if entry.status == .queued || entry.status == .transcribing {
                    entry.status = entry.statusBeforeQueue ?? .audioOnly
                    entry.statusBeforeQueue = nil
                }
                return entry
            }
            pruneMissing()
        }
    }

    // MARK: - Показ

    /// «Розшифровується», потім «У черзі», потім решта від новіших.
    var ordered: [HistoryEntry] {
        func rank(_ status: HistoryEntry.Status) -> Int {
            switch status {
            case .transcribing: return 0
            case .queued: return 1
            default: return 2
            }
        }
        return entries.sorted {
            rank($0.status) != rank($1.status) ? rank($0.status) < rank($1.status) : $0.date > $1.date
        }
    }

    /// Прибирає записи, від яких на диску не лишилося ні аудіо, ні транскрипту.
    func pruneMissing() {
        let manager = FileManager.default
        let kept = entries.filter { entry in
            manager.fileExists(atPath: entry.audioPath)
                || (entry.transcriptPath.map { manager.fileExists(atPath: $0) } ?? false)
        }
        if kept.count != entries.count {
            entries = kept
            save()
        }
    }

    func entry(for url: URL) -> HistoryEntry? {
        entries.first { $0.audioPath == url.path }
    }

    // MARK: - Зміни

    /// Новий запис після зупинки.
    func addRecording(url: URL, date: Date, duration: Double, status: HistoryEntry.Status,
                      pauses: [RecordingPause] = [], droppedSeconds: Double = 0) {
        entries.removeAll { $0.audioPath == url.path }
        var entry = HistoryEntry(audioPath: url.path, date: date, duration: duration, status: status)
        entry.pauses = pauses.isEmpty ? nil : pauses
        entry.droppedSeconds = droppedSeconds > 0 ? droppedSeconds : nil
        entries.append(entry)
        trimAndSave()
    }

    /// Гарантує запис для файлу (сторонній файл з «Транскрибувати файл…»).
    func ensureEntry(for url: URL) {
        guard entry(for: url) == nil else { return }
        let values = try? url.resourceValues(forKeys: [.creationDateKey])
        entries.append(HistoryEntry(audioPath: url.path, date: values?.creationDate ?? Date(), duration: 0,
                                    status: .audioOnly))
        trimAndSave()
        fillDuration(for: url)
    }

    func update(_ url: URL, _ change: (inout HistoryEntry) -> Void) {
        guard let index = entries.firstIndex(where: { $0.audioPath == url.path }) else { return }
        var entry = entries[index]
        change(&entry)
        guard entry != entries[index] else { return }
        entries[index] = entry
        save()
    }

    func markQueued(_ url: URL) {
        ensureEntry(for: url)
        update(url) { entry in
            if entry.status != .queued && entry.status != .transcribing {
                entry.statusBeforeQueue = entry.status
            }
            entry.status = .queued
        }
    }

    func markTranscribing(_ url: URL) {
        update(url) { $0.status = .transcribing }
    }

    /// Розшифровку скасовано або файл прибрано з черги — повертаємо попередній стан.
    func markCancelled(_ url: URL) {
        update(url) { entry in
            entry.status = entry.statusBeforeQueue ?? .audioOnly
            entry.statusBeforeQueue = nil
        }
    }

    func markFinished(_ url: URL, outcome: TranscriptionOutcome, model: TranscriptModel) {
        update(url) { entry in
            entry.status = outcome.unrecognized > 0 ? .incomplete : .ready
            entry.transcriptPath = outcome.url.path
            entry.unrecognizedCount = outcome.unrecognized
            entry.unrecognizedFraction = outcome.duration > 0 ? min(1, outcome.unrecognizedSeconds / outcome.duration) : 0
            entry.words = outcome.words
            entry.model = model.shortName
            entry.errorText = nil
            entry.statusBeforeQueue = nil
            if entry.duration <= 0 { entry.duration = outcome.duration }
        }
    }

    func markFailed(_ url: URL, error: String, model: TranscriptModel) {
        update(url) { entry in
            entry.status = .failed
            entry.errorText = error
            entry.model = model.shortName
            entry.statusBeforeQueue = nil
        }
    }

    /// Переносить аудіо і транскрипт у Кошик (зворотно) і прибирає запис зі списку.
    /// Видалений запис, який ще можна повернути з Кошика («Запис видалено · Скасувати»).
    struct Deleted: Identifiable {
        var entry: HistoryEntry
        /// (де було, де лежить у Кошику)
        var items: [(original: URL, trashed: URL)]
        var id: UUID { entry.id }
    }

    /// Переміщує в Кошик власну теку запису (або файли старого запису) і прибирає рядок.
    @discardableResult
    func moveToTrash(_ entry: HistoryEntry) throws -> Deleted {
        let manager = FileManager.default
        var items: [(original: URL, trashed: URL)] = []
        for target in RecordingFiles.trashTargets(audio: entry.audioURL, transcript: entry.transcriptURL) {
            var trashed: NSURL?
            try manager.trashItem(at: target, resultingItemURL: &trashed)
            if let trashed { items.append((target, trashed as URL)) }
        }
        entries.removeAll { $0.id == entry.id }
        save()
        return Deleted(entry: entry, items: items)
    }

    /// Щойно видалені записи: ~8 с на їхньому місці «Запис видалено · Скасувати» — у popover і у вікні.
    @Published private(set) var recentlyDeleted: [Deleted] = []

    /// Видалення без діалогу (REDESIGN.md §3.5): у Кошик + заглушка зі «Скасувати».
    func trashWithUndo(_ entry: HistoryEntry) {
        do {
            let gone = try moveToTrash(entry)
            recentlyDeleted.append(gone)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                self?.recentlyDeleted.removeAll { $0.id == gone.id }
            }
        } catch {
            NSSound.beep()
        }
    }

    func undoDelete(_ gone: Deleted) {
        recentlyDeleted.removeAll { $0.id == gone.id }
        do {
            try restore(gone)
        } catch {
            NSSound.beep()
        }
    }

    /// Popover закрито: скасувати видалення вже не можна (файли лишаються в Кошику).
    func clearRecentlyDeleted() {
        recentlyDeleted = []
    }

    /// Повертає видалений запис із Кошика на місце.
    func restore(_ deleted: Deleted) throws {
        let manager = FileManager.default
        for item in deleted.items where !manager.fileExists(atPath: item.original.path) {
            try manager.moveItem(at: item.trashed, to: item.original)
        }
        entries.removeAll { $0.id == deleted.entry.id }
        entries.append(deleted.entry)
        trimAndSave()
    }

    /// Перейменовує спікера в транскрипті (.md) запису: «Спікер 1» → «Настя» в усіх абзацах. Ім'я, що вже є в
    /// записі, об'єднує двох спікерів в одного (діаризація іноді ділить людину надвоє).
    func renameSpeaker(_ entry: HistoryEntry, from old: String, to name: String) throws {
        let clean = TranscriptText.speakerName(name)
        guard !clean.isEmpty, clean != old, let url = entry.transcriptURL else { return }
        let text = try String(contentsOf: url, encoding: .utf8)
        let renamed = TranscriptText.renamingSpeaker(in: text, from: old, to: clean)
        guard renamed != text else { return }
        try renamed.write(to: url, atomically: true, encoding: .utf8)
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        var names = entries[index].speakerNames ?? [:]
        // Початкова мітка: якщо «old» уже ім'я, беремо мітку, з якої його дали.
        let original = names.first(where: { $0.value == old })?.key ?? old
        names[original] = clean
        entries[index].speakerNames = names
        save()
    }

    /// Перейменовує запис (теку й файли); дата й час лишаються. Порожня назва — лише дата.
    func rename(_ entry: HistoryEntry, title: String) throws {
        let clean = RecordingFiles.sanitize(title)
        let renamed = try RecordingFiles.rename(audio: entry.audioURL, transcript: entry.transcriptURL,
                                                date: entry.date, title: clean)
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].audioPath = renamed.audio.path
        entries[index].transcriptPath = renamed.transcript?.path
        entries[index].title = clean.isEmpty ? nil : clean
        save()
    }

    // MARK: - Перший запуск

    /// Разовий імпорт наявних записів із теки, коли історії ще немає (оновлення з версії без історії).
    func importExistingIfEmpty(folder: URL) {
        guard let fileURL, !FileManager.default.fileExists(atPath: fileURL.path), entries.isEmpty else { return }
        let audioExtensions: Set<String> = ["m4a", "wav", "mp3", "aiff", "caf"]
        let manager = FileManager.default
        let top = (try? manager.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? []
        // Нова розкладка: «<назва>/<назва>.m4a» — заглядаємо в теки записів на один рівень.
        let nested = top.filter { $0.hasDirectoryPath }.flatMap { dir in
            ((try? manager.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.creationDateKey],
                                               options: [.skipsHiddenFiles])) ?? [])
                .filter { RecordingFiles.ownFolder(of: $0) != nil }
        }
        let files = top + nested
        for audio in files where audioExtensions.contains(audio.pathExtension.lowercased()) {
            let base = audio.deletingPathExtension()
            let transcript = ["md", "txt", "srt"].map { base.appendingPathExtension($0) }
                .first { FileManager.default.fileExists(atPath: $0.path) }
            let created = (try? audio.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date()
            var entry = HistoryEntry(audioPath: audio.path, date: created, duration: 0, status: .audioOnly)
            if let transcript {
                let text = (try? String(contentsOf: transcript, encoding: .utf8)) ?? ""
                let missing = text.components(separatedBy: TranscriptionOutcome.placeholder).count - 1
                entry.transcriptPath = transcript.path
                entry.status = missing > 0 ? .incomplete : .ready
                entry.unrecognizedCount = missing
                entry.model = TranscriptText.modelName(in: text)
                entry.words = TranscriptText.plain(text, format: transcript.pathExtension).split(whereSeparator: \.isWhitespace).count
            }
            entries.append(entry)
        }
        trimAndSave()
        for entry in entries { fillDuration(for: entry.audioURL) }
    }

    // MARK: - Службове

    private func fillDuration(for url: URL) {
        Task {
            guard let duration = try? await AVURLAsset(url: url).load(.duration).seconds,
                  duration.isFinite, duration > 0 else { return }
            update(url) { entry in
                if entry.duration <= 0 { entry.duration = duration }
                // для імпортованих неповних транскриптів оцінюємо частку пропусків заново
                if entry.status == .incomplete, entry.unrecognizedFraction == 0,
                   let path = entry.transcriptPath,
                   let text = try? String(contentsOfFile: path, encoding: .utf8) {
                    entry.unrecognizedFraction = TranscriptText.unrecognizedSeconds(in: text) / duration
                }
            }
        }
    }

    private func trimAndSave() {
        if entries.count > Self.limit {
            entries = Array(entries.sorted { $0.date > $1.date }.prefix(Self.limit))
        }
        save()
    }

    private func save() {
        guard let fileURL, let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// Лише для знімків інтерфейсу.
    func applyPreview(_ entries: [HistoryEntry]) {
        self.entries = entries
    }
}

/// Текст транскрипту для копіювання: ролі лишаються, таймкоди й службові рядки — ні.
enum TranscriptText {
    static func plain(_ text: String, format: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        var out: [String] = []
        switch format.lowercased() {
        case "md":
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                // *— пауза 13:00–14:30 (1 год 30 хв) —* → лишаємо як рядок без курсиву
                if trimmed.hasPrefix("*— ") {
                    out.append(trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "*")))
                    continue
                }
                if trimmed.isEmpty || trimmed.hasPrefix("# ") || (trimmed.hasPrefix("*") && !trimmed.hasPrefix("**"))
                    || trimmed.hasPrefix("_") { continue }
                // **[00:07:25] Співрозмовник:** текст  →  Співрозмовник: текст
                // **[00:07:25]** текст                 →  текст
                var cleaned = trimmed.replacingOccurrences(
                    of: #"^\*\*\[\d{2}:\d{2}:\d{2}\]\s*"#, with: "", options: .regularExpression)
                cleaned = cleaned.replacingOccurrences(of: #"^([^*]*?):\*\*\s*"#, with: "$1: ", options: .regularExpression)
                cleaned = cleaned.replacingOccurrences(of: #"^\*\*\s*"#, with: "", options: .regularExpression)
                out.append(cleaned)
            }
        case "srt":
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty || Int(trimmed) != nil || trimmed.contains("-->") { continue }
                out.append(trimmed)
            }
        default:
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return out.joined(separator: "\n\n")
    }

    /// Ім'я спікера, придатне для рядка «**[час] Ім'я:**»: без «*», «:», переносів, до 40 символів.
    static func speakerName(_ name: String) -> String {
        var text = name.components(separatedBy: .newlines).joined(separator: " ")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: ":", with: " ")
            .trimmingCharacters(in: .whitespaces)
        while text.contains("  ") { text = text.replacingOccurrences(of: "  ", with: " ") }
        return String(text.prefix(40)).trimmingCharacters(in: .whitespaces)
    }

    /// Замінює мітку спікера в рядках «**[гг:хх:сс] Мітка:** …» (і лише там).
    static func renamingSpeaker(in text: String, from old: String, to new: String) -> String {
        let pattern = #"^(\*\*\[\d{2}:\d{2}:\d{2}\] )"# + NSRegularExpression.escapedPattern(for: old) + #"(:\*\*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return text }
        let template = "$1" + NSRegularExpression.escapedTemplate(for: new) + "$2"
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }

    static func plain(contentsOf url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return plain(text, format: url.pathExtension)
    }

    /// Назва моделі з рядка «*Тривалість … · модель X*» у .md.
    static func modelName(in text: String) -> String? {
        guard let range = text.range(of: #"модель ([\w.-]+)"#, options: .regularExpression) else { return nil }
        return String(text[range].dropFirst("модель ".count))
    }

    /// Оцінка нерозпізнаної тривалості з .md: від таймкоду позначки до таймкоду наступного абзацу.
    static func unrecognizedSeconds(in text: String) -> Double {
        let pattern = #"\*\*\[(\d{2}):(\d{2}):(\d{2})\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        let lines = text.components(separatedBy: .newlines).filter { $0.hasPrefix("**[") }
        func seconds(_ line: String) -> Double? {
            let ns = line as NSString
            guard let m = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
            let parts = (1...3).map { Double(ns.substring(with: m.range(at: $0))) ?? 0 }
            return parts[0] * 3600 + parts[1] * 60 + parts[2]
        }
        var total = 0.0
        for (index, line) in lines.enumerated() where line.contains(TranscriptionOutcome.placeholder) {
            guard let start = seconds(line) else { continue }
            let next = index + 1 < lines.count ? seconds(lines[index + 1]) : nil
            total += max(0, min(30, (next ?? start + 30) - start))
        }
        return total
    }
}
