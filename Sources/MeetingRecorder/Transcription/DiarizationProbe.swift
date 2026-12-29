import Foundation
import SpeakerKit

/// Крок 0 діаризації (DOCUMENTATION.md §14): перевірка точності SpeakerKit на реальному записі з командного рядка.
///
///     MeetingRecorder --diarize <аудіо> [--minutes 20] [--srt <субтитри>] [--out <транскрипт.md>] [--speakers N]
///
/// Без `--srt` друкує сегменти «хто коли говорив». З `--srt` (транскрипт того самого аудіо у форматі SRT)
/// приписує кожному сегменту спікера за найбільшим перекриттям і пише .md з мітками «Спікер N».
/// Нічого не змінює у файлах користувача; моделі — в Application Support/MeetingRecorder/Models.
enum DiarizationProbe {
    struct Cue {
        var start: Double
        var end: Double
        var text: String
    }

    static func run(arguments args: [String]) async -> Int32 {
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        }
        guard let index = args.firstIndex(of: "--diarize"), index + 1 < args.count else {
            print("Вкажіть файл: --diarize <аудіо>")
            return 2
        }
        let input = URL(fileURLWithPath: args[index + 1])
        let minutes = value("--minutes").flatMap(Double.init)
        let speakers = value("--speakers").flatMap(Int.init)
        do {
            // 1. Аудіо: 16 kHz моно (як для розпізнавання), за потреби лише перші N хвилин.
            let reader = try AudioStreamReader(url: input, splitChannels: false)
            let limit = Int((minutes.map { $0 * 60 } ?? reader.duration) * AudioStreamReader.sampleRate)
            var audio: [Float] = []
            while audio.count < limit, let chunk = try reader.nextChunk() {
                audio += chunk.streams[0]
            }
            if audio.count > limit { audio.removeLast(audio.count - limit) }
            let seconds = Double(audio.count) / AudioStreamReader.sampleRate
            FileHandle.standardError.write(Data(String(format: "Аудіо: %.1f хв\n", seconds / 60).utf8))

            // 2. Діаризація.
            let started = Date()
            let kit = try await Diarization.makeKit()
            let loaded = Date()
            let options = PyannoteDiarizationOptions(numberOfSpeakers: speakers)
            let result = try await kit.diarize(audioArray: audio, options: options)
            await kit.unloadModels()
            let elapsed = Date().timeIntervalSince(loaded)
            let segments = result.segments.compactMap { segment -> (Double, Double, Int)? in
                guard let id = segment.speaker.speakerId else { return nil }
                return (Double(segment.startTime), Double(segment.endTime), id)
            }.sorted { $0.0 < $1.0 }

            var totals: [Int: Double] = [:]
            for (start, end, id) in segments { totals[id, default: 0] += end - start }
            print(String(format: "Спікерів: %d · моделі %.1f с · діаризація %.1f с (×%.0f швидше за реальний час)",
                         result.speakerCount, loaded.timeIntervalSince(started), elapsed, seconds / max(elapsed, 0.01)))
            for (id, total) in totals.sorted(by: { $0.value > $1.value }) {
                print(String(format: "  Спікер %d: %5.1f хв (%2.0f %%)", id + 1, total / 60, total / seconds * 100))
            }

            // 3. Без субтитрів — лише сегменти.
            guard let srtPath = value("--srt") else {
                for (start, end, id) in segments {
                    print("[\(TranscriptFormatter.timecode(start))–\(TranscriptFormatter.timecode(end))] Спікер \(id + 1)")
                }
                return 0
            }

            // 4. Субтитри + спікери → транскрипт із мітками.
            let cues = parseSRT(try String(contentsOfFile: srtPath, encoding: .utf8))
            var out = "# Діаризація (перевірка): \(input.deletingPathExtension().lastPathComponent)\n\n"
            out += String(format: "*%.0f хв · спікерів: %d · SpeakerKit (pyannote)*\n\n", seconds / 60, result.speakerCount)
            var current: (speaker: Int?, start: Double, text: [String])?
            func flush() {
                guard let block = current, !block.text.isEmpty else { return }
                let label = block.speaker.map { "Спікер \($0 + 1)" } ?? "?"
                out += "**[\(TranscriptFormatter.timecode(block.start))] \(label):** \(block.text.joined(separator: " "))\n\n"
            }
            for cue in cues where cue.start < seconds {
                let speaker = dominantSpeaker(cue, segments: segments)
                if let block = current, block.speaker == speaker, cue.start - block.start < 120 {
                    current?.text.append(cue.text)
                } else {
                    flush()
                    current = (speaker, cue.start, [cue.text])
                }
            }
            flush()
            let destination = value("--out").map { URL(fileURLWithPath: $0) }
                ?? input.deletingPathExtension().appendingPathExtension("speakers.md")
            try out.write(to: destination, atomically: true, encoding: .utf8)
            print(destination.path)
            return 0
        } catch {
            print("Помилка: \(error.localizedDescription)")
            return 1
        }
    }

    /// Спікер, який найдовше говорить у межах репліки; nil — ніхто.
    static func dominantSpeaker(_ cue: Cue, segments: [(Double, Double, Int)]) -> Int? {
        var overlap: [Int: Double] = [:]
        for (start, end, id) in segments where end > cue.start && start < cue.end {
            overlap[id, default: 0] += min(end, cue.end) - max(start, cue.start)
        }
        return overlap.max { $0.value < $1.value }?.key
    }

    static func parseSRT(_ text: String) -> [Cue] {
        func seconds(_ stamp: String) -> Double {
            let parts = stamp.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
                .split(separator: ":").compactMap { Double($0) }
            guard parts.count == 3 else { return 0 }
            return parts[0] * 3600 + parts[1] * 60 + parts[2]
        }
        var cues: [Cue] = []
        for block in text.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let ends = lines[timing].components(separatedBy: "-->")
            guard ends.count == 2 else { continue }
            let body = lines[(timing + 1)...].joined(separator: " ").trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty else { continue }
            cues.append(Cue(start: seconds(ends[0]), end: seconds(ends[1]), text: body))
        }
        return cues
    }
}
