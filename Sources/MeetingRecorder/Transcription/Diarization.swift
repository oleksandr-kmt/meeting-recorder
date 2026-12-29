import Foundation
import SpeakerKit

/// Діаризація (хто говорить) після розпізнавання — SpeakerKit (pyannote, моделі CC-BY-4.0).
///
/// - «Стерео-мікс»: діаризується моно-мікс → «Спікер 1…N».
/// - Split Stereo: діаризується лише лівий канал (співрозмовники) → «Я» + «Співрозмовник 1…N».
/// - Сторонній стереофайл із незалежними каналами: мітки каналів лишаються як є.
///
/// Якщо знайдено лише одного спікера — міток не ставимо (як і без діаризації). Будь-яка помилка
/// діаризації не ламає розшифровку: транскрипт лишається без номерів.
enum Diarization {
    typealias Turn = (start: Double, end: Double, id: Int)

    private static let repoPath = "models/argmaxinc/speakerkit-coreml"

    /// Локальна тека моделей, якщо вони вже завантажені.
    static var localModels: URL? {
        let folder = TranscriptionManager.modelsBase.appendingPathComponent(repoPath, isDirectory: true)
        let needed = ["speaker_segmenter", "speaker_embedder", "speaker_clusterer"]
        return needed.allSatisfy({ FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) })
            ? folder : nil
    }

    /// Моделі з диска (без мережі), а якщо їх немає — завантаження ~11 МБ у Application Support.
    static func makeKit() async throws -> SpeakerKit {
        let config: PyannoteConfig
        if let local = localModels {
            config = PyannoteConfig(modelFolder: local.path, download: false, load: true, verbose: false)
        } else {
            config = PyannoteConfig(downloadBase: TranscriptionManager.modelsBase.path,
                                    download: true, load: true, verbose: false)
        }
        return try await SpeakerKit(config)
    }

    /// Хто коли говорив у каналі `channel` (nil — моно-мікс) файлу.
    static func turns(url: URL, channel: Int?, speakers: Int? = nil) async throws -> [Turn] {
        // Увесь канал у пам'яті: 16 kHz Float — ≈ 230 МБ на годину. Це на час діаризації (секунди),
        // моделі Whisper на цей момент уже вивантажено.
        let reader = try AudioStreamReader(url: url, splitChannels: channel != nil)
        var audio: [Float] = []
        audio.reserveCapacity(Int(reader.duration * AudioStreamReader.sampleRate) + 1)
        while let chunk = try reader.nextChunk() {
            try Task.checkCancellation()
            audio += chunk.streams[min(channel ?? 0, chunk.streams.count - 1)]
        }
        let kit = try await makeKit()
        defer { Task { await kit.unloadModels() } }
        let result = try await kit.diarize(audioArray: audio,
                                           options: PyannoteDiarizationOptions(numberOfSpeakers: speakers))
        return result.segments.compactMap { segment -> Turn? in
            guard let id = segment.speaker.speakerId else { return nil }
            return (Double(segment.startTime), Double(segment.endTime), id)
        }.sorted { $0.start < $1.start }
    }

    /// Спікер, який найдовше говорить у межах [start, end]; якщо ніхто — найближчий за часом.
    static func speaker(start: Double, end: Double, turns: [Turn]) -> Int? {
        var overlap: [Int: Double] = [:]
        for turn in turns where turn.end > start && turn.start < end {
            overlap[turn.id, default: 0] += min(turn.end, end) - max(turn.start, start)
        }
        if let best = overlap.max(by: { $0.value < $1.value })?.key { return best }
        let middle = (start + end) / 2
        return turns.min { distance($0, middle) < distance($1, middle) }?.id
    }

    private static func distance(_ turn: Turn, _ time: Double) -> Double {
        time < turn.start ? turn.start - time : (time > turn.end ? time - turn.end : 0)
    }

    /// Розрізає сегменти, у яких за часом слів говорять кілька людей, на частини по одному спікеру.
    /// Без слів (або коли всі слова одного спікера) сегмент лишається як є, з очищеним текстом.
    static func splitAtTurns(_ segments: inout [TranscriptSegment], turns: [Turn], eligible: (Speaker?) -> Bool) {
        guard !turns.isEmpty else { return }
        var result: [TranscriptSegment] = []
        result.reserveCapacity(segments.count)
        for segment in segments {
            guard eligible(segment.speaker), segment.words.count > 1 else {
                result.append(segment)
                continue
            }
            var runs: [(id: Int?, words: [TranscriptWord])] = []
            for word in segment.words {
                let id = speaker(start: word.start, end: max(word.end, word.start + 0.01), turns: turns)
                if let last = runs.last, last.id == id {
                    runs[runs.count - 1].words.append(word)
                } else {
                    runs.append((id, [word]))
                }
            }
            guard runs.count > 1 else {
                result.append(segment)
                continue
            }
            for run in runs {
                let text = run.words.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, let first = run.words.first, let last = run.words.last else { continue }
                result.append(TranscriptSegment(start: first.start, end: max(last.end, first.start),
                                                text: text, speaker: segment.speaker, words: run.words))
            }
        }
        segments = result.sorted { $0.start < $1.start }
    }

    /// Ставить номери спікерів сегментам із мітками `eligible` (решту не чіпає).
    /// Номери — за порядком першої появи в транскрипті. Один спікер — міток не змінюємо.
    static func label(_ segments: inout [TranscriptSegment], turns: [Turn],
                      eligible: (Speaker?) -> Bool, make: (Int) -> Speaker) {
        splitAtTurns(&segments, turns: turns, eligible: eligible)
        let indices = segments.indices.filter { eligible(segments[$0].speaker) }
        var assigned: [Int: Int] = [:]   // індекс сегмента → кластер
        for index in indices {
            if let id = speaker(start: segments[index].start, end: segments[index].end, turns: turns) {
                assigned[index] = id
            }
        }
        var order: [Int: Int] = [:]      // кластер → номер (1…N)
        for index in indices.sorted(by: { segments[$0].start < segments[$1].start }) {
            if let id = assigned[index], order[id] == nil { order[id] = order.count + 1 }
        }
        guard order.count > 1 else { return }
        for (index, id) in assigned {
            if let number = order[id] { segments[index].speaker = make(number) }
        }
    }
}
