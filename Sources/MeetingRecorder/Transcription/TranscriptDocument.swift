import Foundation

/// Транскрипт .md, розібраний для вікна записів (REDESIGN.md §9.4: дані беруться з самого .md, без окремого файлу).
///
/// Розуміє рядки, які пише `TranscriptFormatter.render`:
///
///     **[00:00:04] Спікер 1:** текст
///     **[00:00:04]** текст                      (без спікера)
///     *— пауза 13:00–14:30 (1 год 30 хв) —*
///
/// Заголовок «# Транскрипт…», рядок «*Тривалість…*» і «_Мовлення не розпізнано._» пропускаються.
struct TranscriptDocument: Equatable {
    struct Paragraph: Equatable, Identifiable {
        var id: Int
        /// Початок у файлі, с.
        var time: Double
        var speaker: String?
        var text: String
        var isUnrecognized: Bool { text == TranscriptionOutcome.placeholder }
    }

    enum Block: Equatable, Identifiable {
        case paragraph(Paragraph)
        case pause(id: Int, label: String)

        var id: Int {
            switch self {
            case let .paragraph(p): return p.id
            case let .pause(id, _): return id
            }
        }
    }

    struct SpeakerShare: Equatable, Identifiable {
        var name: String
        /// Частка часу розмови, 0…1.
        var share: Double
        /// Порядковий номер появи (для кольору).
        var index: Int
        var id: String { name }
    }

    var blocks: [Block]

    var paragraphs: [Paragraph] {
        blocks.compactMap { if case let .paragraph(p) = $0 { return p } else { return nil } }
    }

    static func parse(_ text: String) -> TranscriptDocument {
        var blocks: [Block] = []
        let timed = try? NSRegularExpression(pattern: #"^\*\*\[(\d{2}):(\d{2}):(\d{2})\]\s*(.*?)\*\*\s?(.*)$"#)
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("*— ") {
                blocks.append(.pause(id: blocks.count, label: line.trimmingCharacters(in: CharacterSet(charactersIn: "*"))))
                continue
            }
            let ns = line as NSString
            guard let regex = timed,
                  let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
            let h = Double(ns.substring(with: match.range(at: 1))) ?? 0
            let m = Double(ns.substring(with: match.range(at: 2))) ?? 0
            let s = Double(ns.substring(with: match.range(at: 3))) ?? 0
            // «Спікер 1:» → «Спікер 1»; порожньо — абзац без спікера.
            var who = ns.substring(with: match.range(at: 4)).trimmingCharacters(in: .whitespaces)
            if who.hasSuffix(":") { who.removeLast() }
            let body = ns.substring(with: match.range(at: 5)).trimmingCharacters(in: .whitespaces)
            blocks.append(.paragraph(Paragraph(id: blocks.count, time: h * 3600 + m * 60 + s,
                                               speaker: who.isEmpty ? nil : who, text: body)))
        }
        return TranscriptDocument(blocks: blocks)
    }

    static func load(_ url: URL) -> TranscriptDocument? {
        guard url.pathExtension.lowercased() == "md",
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return parse(text)
    }

    /// Спікери в порядку появи з часткою розмови: тривалість абзацу — до початку наступного (останнього — до
    /// кінця запису), не довше за 3 хв, щоб тиша наприкінці не роздувала частку.
    func speakers(duration: Double) -> [SpeakerShare] {
        let list = paragraphs
        var order: [String] = []
        var seconds: [String: Double] = [:]
        for (index, p) in list.enumerated() {
            guard let name = p.speaker, !p.isUnrecognized else { continue }
            if seconds[name] == nil { order.append(name) }
            let end = index + 1 < list.count ? list[index + 1].time : max(duration, p.time)
            seconds[name, default: 0] += min(max(0, end - p.time), 180)
        }
        let total = seconds.values.reduce(0, +)
        return order.enumerated().map { index, name in
            SpeakerShare(name: name, share: total > 0 ? (seconds[name] ?? 0) / total : 0, index: index)
        }
    }
}
