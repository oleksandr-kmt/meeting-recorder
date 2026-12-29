import Foundation

enum TranscriptModel: String, CaseIterable, Identifiable {
    case largeV3Turbo
    /// Повна (нестиснена) large-v3 — найточніша.
    case largeV3Full
    /// Стиснена large-v3.
    case largeV3
    case medium
    case small
    /// Найменша модель: лише для самоперевірки з командного рядка, у налаштуваннях не показується.
    case tiny

    var id: String { rawValue }
    static var selectable: [TranscriptModel] { [.largeV3Turbo, .largeV3Full, .largeV3, .medium, .small] }

    /// Назва теки моделі у репозиторії argmaxinc/whisperkit-coreml.
    var variant: String {
        switch self {
        case .largeV3Turbo: return "openai_whisper-large-v3-v20240930_626MB"
        case .largeV3Full: return "openai_whisper-large-v3"
        case .largeV3: return "openai_whisper-large-v3_947MB"
        case .medium: return "openai_whisper-medium"
        case .small: return "openai_whisper-small"
        case .tiny: return "openai_whisper-tiny"
        }
    }

    var title: String {
        switch self {
        case .largeV3Turbo: return "large-v3-turbo — 630 МБ, швидка (рекомендовано)"
        case .largeV3Full: return "large-v3 — 3,1 ГБ, найточніша, повільна"
        case .largeV3: return "large-v3 стиснена — 950 МБ"
        case .medium: return "medium — 1,5 ГБ"
        case .small: return "small — 490 МБ, найшвидша"
        case .tiny: return "tiny (тестова)"
        }
    }

    /// Розмір для налаштувань: «0,63 ГБ».
    var sizeText: String {
        switch self {
        case .largeV3Turbo: return "0,63 ГБ"
        case .largeV3Full: return "3,1 ГБ"
        case .largeV3: return "0,95 ГБ"
        case .medium: return "1,5 ГБ"
        case .small: return "0,49 ГБ"
        case .tiny: return "0,08 ГБ"
        }
    }

    /// Опис у рядку моделі (вкладка «Транскрибація»).
    var summary: String {
        switch self {
        case .largeV3Turbo: return "Швидка: годину запису ≈ 5,5 хв."
        case .largeV3Full: return "Найточніша, удвічі повільніша; до 2,2 ГБ пам'яті."
        case .largeV3: return "Стиснена large-v3."
        case .medium: return "Середня за розміром і швидкістю."
        case .small: return "Найшвидша, найменш точна."
        case .tiny: return "Лише для тестів."
        }
    }

    /// Перевірені для української — видно завжди; решта згорнуті під «Інші моделі».
    var isVerified: Bool { self == .largeV3Turbo || self == .largeV3Full }

    var shortName: String {
        switch self {
        case .largeV3Turbo: return "large-v3-turbo"
        case .largeV3Full: return "large-v3"
        case .largeV3: return "large-v3-compressed"
        case .medium: return "medium"
        case .small: return "small"
        case .tiny: return "tiny"
        }
    }

    init?(shortName: String) {
        guard let match = TranscriptModel.allCases.first(where: { $0.shortName == shortName }) else { return nil }
        self = match
    }
}

enum TranscriptLanguage: String, CaseIterable, Identifiable {
    case uk
    case auto
    case en

    var id: String { rawValue }
    var title: String {
        switch self {
        case .uk: return "Українська"
        case .auto: return "Автовизначення"
        case .en: return "Англійська"
        }
    }

    /// Код мови для Whisper; nil — визначати автоматично.
    var code: String? { self == .auto ? nil : rawValue }
}

enum TranscriptFormat: String, CaseIterable, Identifiable {
    case md
    case txt
    case srt

    var id: String { rawValue }
    var title: String {
        switch self {
        case .md: return "Markdown (.md) з таймкодами та ролями"
        case .txt: return "Чистий текст (.txt)"
        case .srt: return "Субтитри (.srt)"
        }
    }
}

enum Speaker: Equatable {
    /// Лівий канал запису MeetingRecorder — системний звук.
    case other
    /// Правий канал запису MeetingRecorder — мікрофон.
    case me
    /// Канал стороннього стереофайлу, де ролі невідомі.
    case channel(Int)
    /// Діаризація моно-міксу: «Спікер N» (1…N за порядком появи).
    case numbered(Int)
    /// Діаризація лівого каналу Split Stereo: «Співрозмовник N».
    case otherNumbered(Int)

    var label: String {
        switch self {
        case .other: return "Співрозмовник"
        case .me: return "Я"
        case .channel(let index): return "Спікер \(index + 1)"
        case .numbered(let number): return "Спікер \(number)"
        case .otherNumbered(let number): return "Співрозмовник \(number)"
        }
    }
}

struct TranscriptSegment {
    var start: Double
    var end: Double
    var text: String
    var speaker: Speaker?
    /// Слова з часом (абсолютним у файлі) — щоб розрізати сегмент на межі зміни спікера.
    var words: [TranscriptWord] = []
}

struct TranscriptWord: Equatable {
    var start: Double
    var end: Double
    /// Як дає Whisper: зазвичай із пробілом на початку.
    var text: String
}

struct TranscriptionOptions {
    var model: TranscriptModel = .largeV3Turbo
    var language: TranscriptLanguage = .uk
    var format: TranscriptFormat = .md
    /// Завантажувати модель, якщо її немає на диску. Програма — ні (модель обирається лише з завантажених,
    /// REDESIGN.md §5); командний рядок — так.
    var allowDownload = true
    /// Визначати, хто говорить (діаризація SpeakerKit після розпізнавання).
    var diarize = true
}

/// Результат розшифровки одного файлу.
struct TranscriptionOutcome: Sendable {
    static let placeholder = "[фрагмент не розпізнано]"

    let url: URL
    /// Скільки фрагментів не вдалося розпізнати навіть після другого проходу.
    let unrecognized: Int
    /// Сумарна тривалість нерозпізнаних фрагментів, с.
    let unrecognizedSeconds: Double
    let duration: Double
    /// Кількість слів у транскрипті (без позначок пропусків).
    let words: Int
}

enum TranscriptionPhase: Equatable {
    case downloading
    case loading
    case transcribing
    /// Другий прохід по фрагментах, що не розпізналися з першого разу.
    case retrying
    /// Діаризація: хто говорить.
    case diarizing

    var title: String {
        switch self {
        case .downloading: return "Завантаження моделі"
        case .loading: return "Підготовка моделі"
        case .transcribing: return "Розшифровка аудіо"
        case .retrying: return "Повторна розшифровка пропусків"
        case .diarizing: return "Визначення спікерів"
        }
    }
}

/// Позначка режиму каналів на файлі запису (розширений атрибут), щоб транскрибатор
/// знав, що лівий канал — співрозмовники, а правий — мікрофон.
enum ChannelTag {
    private static let name = "com.local.MeetingRecorder.channelMode"

    static func write(_ mode: ChannelMode, to url: URL) {
        let value = Array(mode.rawValue.utf8)
        _ = url.withUnsafeFileSystemRepresentation { path in
            setxattr(path, name, value, value.count, 0, 0)
        }
    }

    static func read(from url: URL) -> ChannelMode? {
        url.withUnsafeFileSystemRepresentation { path -> ChannelMode? in
            var buffer = [UInt8](repeating: 0, count: 64)
            let length = getxattr(path, name, &buffer, buffer.count, 0, 0)
            guard length > 0 else { return nil }
            return ChannelMode(rawValue: String(decoding: buffer[0..<length], as: UTF8.self))
        }
    }
}

// MARK: - Форматування транскрипту

/// Пауза всередині запису: в аудіо її немає, частини до і після йдуть впритул.
struct RecordingPause: Codable, Equatable {
    /// Позиція у файлі (с), де стикуються частини.
    var position: Double
    var start: Date
    var end: Date

    var duration: Double { end.timeIntervalSince(start) }
}

/// Паузи запису як розширений атрибут файлу (поруч із `ChannelTag`), щоб транскрибатор
/// міг позначити стики частин у тексті.
enum PauseTag {
    private static let name = "com.local.MeetingRecorder.pauses"

    static func write(_ pauses: [RecordingPause], to url: URL) {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return }
            if pauses.isEmpty {
                removexattr(path, name, 0)
                return
            }
            guard let data = try? JSONEncoder().encode(pauses) else { return }
            data.withUnsafeBytes { _ = setxattr(path, name, $0.baseAddress, data.count, 0, 0) }
        }
    }

    static func read(from url: URL) -> [RecordingPause] {
        url.withUnsafeFileSystemRepresentation { path -> [RecordingPause] in
            guard let path else { return [] }
            let length = getxattr(path, name, nil, 0, 0, 0)
            guard length > 0 else { return [] }
            var data = Data(count: length)
            let read = data.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, length, 0, 0) }
            guard read == length else { return [] }
            return (try? JSONDecoder().decode([RecordingPause].self, from: data)) ?? []
        }
    }
}

enum TranscriptFormatter {
    /// «— пауза 13:00–14:30 (1 год 30 хв) —»
    static func pauseLabel(_ pause: RecordingPause) -> String {
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm"
        let minutes = max(1, Int((pause.duration / 60).rounded()))
        let length = minutes >= 60
            ? (minutes % 60 == 0 ? "\(minutes / 60) год" : "\(minutes / 60) год \(minutes % 60) хв")
            : "\(minutes) хв"
        return "— пауза \(clock.string(from: pause.start))–\(clock.string(from: pause.end)) (\(length)) —"
    }

    /// Ділить сегменти на частини між паузами (сегмент — у частині, де він починається).
    static func parts(_ segments: [TranscriptSegment], pauses: [RecordingPause]) -> [[TranscriptSegment]] {
        let cuts = pauses.map(\.position).sorted()
        var result = Array(repeating: [TranscriptSegment](), count: cuts.count + 1)
        for segment in segments {
            let index = cuts.firstIndex { segment.start < $0 } ?? cuts.count
            result[index].append(segment)
        }
        return result
    }

    static func timecode(_ seconds: Double) -> String {
        let s = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }

    private static func srtTime(_ seconds: Double) -> String {
        let ms = Int((seconds * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }

    /// Зливає сусідні сегменти одного спікера в репліки (пауза між ними менша за `maxGap`).
    static func paragraphs(_ segments: [TranscriptSegment], maxGap: Double, maxLength: Double) -> [TranscriptSegment] {
        var result: [TranscriptSegment] = []
        for segment in segments {
            if var last = result.last, last.speaker == segment.speaker,
               segment.start - last.end < maxGap, segment.end - last.start < maxLength {
                last.text += " " + segment.text
                last.end = max(last.end, segment.end)
                result[result.count - 1] = last
            } else {
                result.append(segment)
            }
        }
        return result
    }

    static func render(_ segments: [TranscriptSegment], format: TranscriptFormat, title: String,
                       duration: Double, model: TranscriptModel, pauses: [RecordingPause] = []) -> String {
        let hasSpeakers = segments.contains { $0.speaker != nil }
        // Паузи лише всередині файлу: пауза перед стопом стику не має.
        let pauses = pauses.filter { $0.position > 0.5 && $0.position < duration - 0.5 }
            .sorted { $0.position < $1.position }
        let groups = parts(segments, pauses: pauses)
        switch format {
        case .srt:
            // SRT — лише таймінги субтитрів; позначки пауз туди не пишемо.
            return segments.enumerated().map { index, s in
                let prefix = s.speaker.map { "\($0.label): " } ?? ""
                return "\(index + 1)\n\(srtTime(s.start)) --> \(srtTime(max(s.end, s.start + 0.2)))\n\(prefix)\(s.text)\n"
            }.joined(separator: "\n")
        case .txt:
            var blocks: [String] = []
            for (index, group) in groups.enumerated() {
                if index > 0 { blocks.append(pauseLabel(pauses[index - 1])) }
                if hasSpeakers {
                    blocks += paragraphs(group, maxGap: 2.5, maxLength: 120).map { "\($0.speaker?.label ?? ""): \($0.text)" }
                } else {
                    blocks += paragraphs(group, maxGap: 2.5, maxLength: 90).map(\.text)
                }
            }
            return blocks.joined(separator: "\n\n") + "\n"
        case .md:
            var out = "# Транскрипт: \(title)\n\n"
            out += "*Тривалість \(timecode(duration)) · модель \(model.shortName)"
            if !pauses.isEmpty { out += " · пауз: \(pauses.count)" }
            out += "*\n\n"
            if segments.isEmpty {
                return out + "_Мовлення не розпізнано._\n"
            }
            for (index, group) in groups.enumerated() {
                if index > 0 { out += "*\(pauseLabel(pauses[index - 1]))*\n\n" }
                if hasSpeakers {
                    for p in paragraphs(group, maxGap: 2.5, maxLength: 120) {
                        out += "**[\(timecode(p.start))] \(p.speaker?.label ?? ""):** \(p.text)\n\n"
                    }
                } else {
                    for p in paragraphs(group, maxGap: 2.5, maxLength: 60) {
                        out += "**[\(timecode(p.start))]** \(p.text)\n\n"
                    }
                }
            }
            return out
        }
    }
}
