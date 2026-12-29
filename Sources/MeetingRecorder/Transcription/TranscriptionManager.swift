import Accelerate
import Foundation
import WhisperKit

/// Локальна офлайн-транскрибація через WhisperKit (CoreML / Neural Engine).
///
/// Модель завантажується в пам'ять лише на час однієї транскрибації і одразу після неї
/// вивантажується, тому під час запису додаток лишається на базовому споживанні RAM.
actor TranscriptionManager {
    /// Фаза, частка 0…1 (nil — невідомо) і додаткова деталь (наприклад, «350 з 626 МБ»).
    typealias ProgressHandler = @Sendable (TranscriptionPhase, Double?, String?) -> Void

    static let shared = TranscriptionManager()

    /// ~/Library/Application Support/MeetingRecorder/Models
    static var modelsBase: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("MeetingRecorder/Models", isDirectory: true)
    }

    private static let repo = "argmaxinc/whisperkit-coreml"

    static func modelFolder(_ model: TranscriptModel) -> URL {
        modelsBase.appendingPathComponent("models/\(repo)/\(model.variant)", isDirectory: true)
    }

    private static func readyMarker(_ model: TranscriptModel) -> URL {
        modelFolder(model).appendingPathComponent(".ready")
    }

    /// Модель повністю завантажена й уже успішно запускалась.
    nonisolated static func isModelReady(_ model: TranscriptModel) -> Bool {
        FileManager.default.fileExists(atPath: readyMarker(model).path)
    }

    static func deleteModel(_ model: TranscriptModel) {
        try? FileManager.default.removeItem(at: modelFolder(model))
    }

    // MARK: - Модель

    /// Завантажує модель (якщо її ще немає) і повертає готовий до роботи WhisperKit.
    private func loadKit(_ model: TranscriptModel, allowDownload: Bool = true,
                         progress: @escaping ProgressHandler) async throws -> WhisperKit {
        try FileManager.default.createDirectory(at: Self.modelsBase, withIntermediateDirectories: true)
        var folder = Self.modelFolder(model)
        if !Self.isModelReady(model) {
            guard allowDownload else {
                throw RecorderError("Модель \(model.shortName) не завантажена. Завантажте її в налаштуваннях.")
            }
            progress(.downloading, 0, nil)
            // Вбудований прогрес WhisperKit рахує файли, а не байти: модель — це кілька дрібних
            // файлів і один-два величезних, тож він довго стоїть на місці. Тому рахуємо самі:
            // скільки байтів уже на диску відносно повного розміру моделі з Hugging Face.
            let expected = await Self.expectedSize(model)
            let poller: Task<Void, Never>? = expected.map { total in
                Task.detached(priority: .utility) {
                    while !Task.isCancelled {
                        let have = Self.downloadedBytes(model)
                        progress(.downloading, min(0.99, Double(have) / Double(total)),
                                 "\(Self.sizeText(have, of: total))")
                        try? await Task.sleep(nanoseconds: 1_000_000_000)
                    }
                }
            }
            defer { poller?.cancel() }
            folder = try await WhisperKit.download(
                variant: model.variant, downloadBase: Self.modelsBase, from: Self.repo
            ) { p in
                if expected == nil { progress(.downloading, p.fractionCompleted, nil) }
            }
            poller?.cancel()
        }
        try Task.checkCancellation()
        // Перше завантаження великої моделі включає компіляцію під Neural Engine і може тривати хвилини.
        progress(.loading, nil, nil)
        let config = WhisperKitConfig(
            model: model.variant,
            downloadBase: Self.modelsBase,
            modelFolder: folder.path,
            tokenizerFolder: Self.modelsBase,
            verbose: false,
            logLevel: .none,
            prewarm: false,
            load: true,
            download: false)
        let kit = try await WhisperKit(config)
        FileManager.default.createFile(atPath: Self.readyMarker(model).path, contents: nil)
        return kit
    }

    /// Повний розмір моделі за даними Hugging Face (nil — немає мережі або відповідь незрозуміла).
    private static func expectedSize(_ model: TranscriptModel) async -> Int64? {
        guard let url = URL(string: "https://huggingface.co/api/models/\(repo)/tree/main/\(model.variant)?recursive=true")
        else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("MeetingRecorder", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        let total = items.reduce(Int64(0)) { sum, item in
            guard item["type"] as? String == "file" else { return sum }
            return sum + ((item["size"] as? NSNumber)?.int64Value ?? 0)
        }
        return total > 0 ? total : nil
    }

    /// Скільки байтів моделі вже на диску: готові файли в теці моделі плюс недокачані в кеші.
    private static func downloadedBytes(_ model: TranscriptModel) -> Int64 {
        let cache = modelsBase.appendingPathComponent(
            "models/\(repo)/.cache/huggingface/download/\(model.variant)", isDirectory: true)
        return [modelFolder(model), cache].reduce(Int64(0)) { sum, folder in
            guard let walker = FileManager.default.enumerator(
                at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return sum }
            var bytes: Int64 = 0
            for case let file as URL in walker {
                let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                if values?.isRegularFile == true { bytes += Int64(values?.fileSize ?? 0) }
            }
            return sum + bytes
        }
    }

    /// «350 з 626 МБ» або «1,2 з 3,1 ГБ».
    static func sizeText(_ have: Int64, of total: Int64) -> String {
        let mb = 1_000_000.0
        if Double(total) >= 1000 * mb {
            func gb(_ v: Int64) -> String {
                String(format: "%.1f", Double(v) / (1000 * mb)).replacingOccurrences(of: ".", with: ",")
            }
            return "\(gb(have)) з \(gb(total)) ГБ"
        }
        return "\(Int(Double(have) / mb)) з \(Int(Double(total) / mb)) МБ"
    }

    /// Завантажує модель на диск і один раз «прогріває» її, після чого вивантажує з пам'яті.
    func prepare(_ model: TranscriptModel, progress: @escaping ProgressHandler) async throws {
        let kit = try await loadKit(model, progress: progress)
        await kit.unloadModels()
    }

    // MARK: - Транскрибація

    /// Вікно, яке не вдалося розпізнати з першого проходу; повторюється наприкінці файлу.
    private struct PendingWindow {
        let start: Double
        let audio: [Float]
        let speaker: Speaker?
    }

    /// Розшифровує файл і зберігає транскрипт поруч із ним.
    func transcribe(url: URL, options: TranscriptionOptions, output: URL? = nil,
                    progress: @escaping ProgressHandler) async throws -> TranscriptionOutcome {
        // Режим каналів: позначка від MeetingRecorder або евристика для сторонніх файлів.
        let tag = ChannelTag.read(from: url)
        let tagged = tag == .splitStereo
        let split = tagged || (tag == nil && AudioStreamReader.channelsLookIndependent(url: url))
        let reader = try AudioStreamReader(url: url, splitChannels: split)
        guard reader.duration > 0.2 else { throw RecorderError("Файл порожній або надто короткий") }

        let kit = try await loadKit(options.model, allowDownload: options.allowDownload, progress: progress)
        let debug = ProcessInfo.processInfo.environment["MR_DEBUG"] != nil
        let rate = AudioStreamReader.sampleRate
        var segments: [TranscriptSegment] = []
        var pending: [PendingWindow] = []
        var unrecognized = 0
        var unrecognizedSeconds = 0.0

        var decode = DecodingOptions()
        decode.task = .transcribe
        decode.language = options.language.code
        decode.detectLanguage = options.language.code == nil
        decode.usePrefillPrompt = true
        decode.skipSpecialTokens = true
        decode.withoutTimestamps = false
        // Час кожного слова: діаризація розрізає сегмент там, де змінюється голос (без пауз між репліками
        // Whisper часто зливає двох людей в один сегмент).
        decode.wordTimestamps = options.diarize
        decode.chunkingStrategy = .vad
        var windowOptions = decode
        windowOptions.chunkingStrategy = ChunkingStrategy.none
        windowOptions.clipTimestamps = []

        /// Додає сегменти результату до транскрипту. `base` — абсолютний час початку `audio` у файлі.
        /// Повертає проміжки (відносно `audio`), які покрили прийняті сегменти.
        func collect(_ results: [TranscriptionResult], base: Double, audio: [Float], speaker: Speaker?,
                     tag: String, only: ClosedRange<Double>? = nil) -> [(Double, Double)] {
            var covered: [(Double, Double)] = []
            for segment in results.flatMap(\.segments) {
                if let only {
                    // беремо лише сегменти, середина яких лежить у потрібному проміжку
                    guard only.contains(base + Double(segment.start + segment.end) / 2) else { continue }
                }
                let text = Self.clean(segment.text)
                let keep = !text.isEmpty && Self.isPlausible(text: text, segment: segment, samples: audio)
                if debug {
                    FileHandle.standardError.write(Data(String(
                        format: "%@%@ %7.1f-%7.1f nsp=%.2f lp=%.2f | %@\n", keep ? "KEEP" : "DROP", tag,
                        base + Double(segment.start), base + Double(segment.end),
                        segment.noSpeechProb, segment.avgLogprob, String(text.prefix(40))).utf8))
                }
                guard keep else { continue }
                // порожній або відкинутий сегмент покриттям не вважаємо
                covered.append((Double(segment.start), Double(segment.end)))
                let bounds = Self.speechBounds(start: Double(segment.start), end: Double(segment.end), samples: audio)
                let words = (segment.words ?? []).map {
                    TranscriptWord(start: base + Double($0.start), end: base + Double($0.end), text: $0.word)
                }
                segments.append(TranscriptSegment(
                    start: base + bounds.start, end: base + bounds.end, text: text, speaker: speaker, words: words))
            }
            return covered
        }

        do {
            progress(.transcribing, 0, nil)
            while let chunk = try reader.nextChunk() {
                try Task.checkCancellation()
                let chunkEndFraction = reader.readFraction
                let chunkStartFraction = min(chunkEndFraction, chunk.offset / reader.duration)
                for (index, samples) in chunk.streams.enumerated() {
                    let speaker: Speaker? = reader.streamCount == 2
                        ? (tagged ? (index == 0 ? .other : .me) : .channel(index))
                        : nil
                    let streamBase = chunkStartFraction + (chunkEndFraction - chunkStartFraction)
                        * Double(index) / Double(chunk.streams.count)
                    let streamSpan = (chunkEndFraction - chunkStartFraction) / Double(chunk.streams.count)
                    progress(.transcribing, streamBase, nil)
                    guard Self.hasSignal(samples) else { continue } // тихий канал: не годуємо Whisper тишею

                    // Ділимо на вікна ≤ 30 с по паузах і розпізнаємо їх самі, а не через вбудований
                    // пакетний режим WhisperKit: той мовчки відкидає вікна, що завершилися помилкою.
                    let windowLength = kit.featureExtractor.windowSamples ?? 480_000
                    let windows = try await VADAudioChunker().chunkAll(
                        audioArray: samples, maxChunkLength: windowLength, decodeOptions: decode)
                    let batchSize = 4
                    var position = 0
                    while position < windows.count {
                        try Task.checkCancellation()
                        let batch = Array(windows[position..<min(position + batchSize, windows.count)])
                        let outcomes = await kit.transcribeWithOptions(
                            audioArrays: batch.map(\.audioSamples),
                            decodeOptionsArray: Array(repeating: windowOptions, count: batch.count))
                        for (offset, window) in batch.enumerated() {
                            let windowStart = chunk.offset + Double(window.seekOffsetIndex) / rate
                            var outcome: Result<[TranscriptionResult], Swift.Error> = offset < outcomes.count
                                ? outcomes[offset]
                                : .failure(RecorderError("WhisperKit не повернув результат для вікна"))
                            // Перевірка другого проходу: MR_FAIL_FIRST=1 імітує збій усіх вікон
                            // першого проходу, MR_FAIL_ALWAYS=1 — збій, що не минає.
                            let environment = ProcessInfo.processInfo.environment
                            if debug, environment["MR_FAIL_FIRST"] != nil || environment["MR_FAIL_ALWAYS"] != nil {
                                outcome = .failure(RecorderError("імітований збій"))
                            } else if case .failure = outcome {
                                // одна швидка повторна спроба; решту відкладаємо на другий прохід
                                outcome = await Self.attempt(kit, window.audioSamples, windowOptions,
                                                             pauses: [0.3], label: "window \(position + offset)")
                            }
                            guard case .success(let results) = outcome else {
                                try Task.checkCancellation()
                                pending.append(PendingWindow(start: windowStart, audio: window.audioSamples,
                                                             speaker: speaker))
                                continue
                            }
                            let covered = collect(results, base: windowStart, audio: window.audioSamples,
                                                  speaker: speaker, tag: "")

                            // Whisper інколи повертає вікно з «діркою» або зовсім порожнім, хоча там
                            // чітке мовлення. Такий проміжок розпізнаємо ще раз разом із кількома
                            // секундами попереднього звуку: з контекстом модель його не пропускає.
                            let windowDuration = Double(window.audioSamples.count) / rate
                            for gap in Self.uncovered(covered, duration: windowDuration, minimum: 5)
                            where Self.looksLikeSpeech(window.audioSamples, from: gap.0, to: gap.1) {
                                let gapStart = windowStart + gap.0
                                let gapEnd = windowStart + gap.1
                                for context in [8.0, 3.0, 14.0] {
                                    try Task.checkCancellation()
                                    let from = max(0, Int((gapStart - chunk.offset - context) * rate))
                                    let to = min(samples.count,
                                                 min(Int((gapEnd - chunk.offset + 2) * rate), from + windowLength))
                                    guard to - from > Int(rate) else { break }
                                    let piece = Array(samples[from..<to])
                                    guard let recovered: [TranscriptionResult] = try? await kit.transcribe(
                                        audioArray: piece, decodeOptions: windowOptions) else { continue }
                                    let found = collect(recovered, base: chunk.offset + Double(from) / rate,
                                                        audio: piece, speaker: speaker, tag: "+",
                                                        only: (gapStart - 0.5)...(gapEnd + 0.5))
                                    if !found.isEmpty { break }
                                }
                            }
                        }
                        position += batch.count
                        progress(.transcribing, streamBase + streamSpan * Double(position) / Double(windows.count), nil)
                    }
                }
            }

            // Другий прохід. Збої, що траплялися, тривали хвилинами поспіль і минали самі,
            // тож повторюємо пропущені вікна наприкінці: із паузами і перезавантаженою моделлю.
            if !pending.isEmpty {
                progress(.retrying, 0, nil)
                try await Task.sleep(nanoseconds: 3_000_000_000)
                await kit.unloadModels()
                try? await kit.loadModels()
                for (number, window) in pending.enumerated() {
                    try Task.checkCancellation()
                    let outcome: Result<[TranscriptionResult], Swift.Error> =
                        debug && ProcessInfo.processInfo.environment["MR_FAIL_ALWAYS"] != nil
                        ? .failure(RecorderError("імітований збій"))
                        : await Self.attempt(kit, window.audio, windowOptions, pauses: [0, 2, 5, 10],
                                             label: "retry \(number)")
                    if case .success(let results) = outcome {
                        _ = collect(results, base: window.start, audio: window.audio, speaker: window.speaker,
                                    tag: "R")
                    } else {
                        try Task.checkCancellation()
                        // Втрату не приховуємо: позначаємо місце в транскрипті.
                        unrecognized += 1
                        unrecognizedSeconds += Double(window.audio.count) / rate
                        segments.append(TranscriptSegment(
                            start: window.start, end: window.start + Double(window.audio.count) / rate,
                            text: TranscriptionOutcome.placeholder, speaker: window.speaker))
                    }
                    progress(.retrying, Double(number + 1) / Double(pending.count), nil)
                }
            }
        } catch {
            await kit.unloadModels()
            throw error
        }
        // Вивантажуємо модель із пам'яті одразу після роботи.
        await kit.unloadModels()

        segments.sort { $0.start < $1.start }
        // Хто говорить: моно-мікс → «Спікер N», лівий канал Split Stereo → «Співрозмовник N».
        // Сторонній стереофайл із незалежними каналами лишається з мітками каналів.
        if options.diarize, reader.streamCount == 1 || tagged, !segments.isEmpty {
            progress(.diarizing, nil, nil)
            do {
                let turns = try await Diarization.turns(url: url, channel: tagged ? 0 : nil)
                if tagged {
                    Diarization.label(&segments, turns: turns, eligible: { $0 == .other }, make: { .otherNumbered($0) })
                } else {
                    Diarization.label(&segments, turns: turns, eligible: { $0 == nil }, make: { .numbered($0) })
                }
                if debug {
                    FileHandle.standardError.write(Data("Діаризація: \(Set(turns.map(\.id)).count) спікерів\n".utf8))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Без міток краще, ніж без транскрипту.
                FileHandle.standardError.write(Data("Діаризація не вдалася: \(error.localizedDescription)\n".utf8))
            }
        }
        let destination = output ?? url.deletingPathExtension().appendingPathExtension(options.format.rawValue)
        let text = TranscriptFormatter.render(
            segments, format: options.format, title: url.deletingPathExtension().lastPathComponent,
            duration: reader.duration, model: options.model, pauses: PauseTag.read(from: url))
        try text.write(to: destination, atomically: true, encoding: .utf8)
        progress(.transcribing, 1, nil)
        if debug {
            FileHandle.standardError.write(Data(
                "\nДругий прохід: \(pending.count) вікон, не розпізнано: \(unrecognized)\n".utf8))
        }
        let words = segments.filter { $0.text != TranscriptionOutcome.placeholder }
            .reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        return TranscriptionOutcome(url: destination, unrecognized: unrecognized,
                                    unrecognizedSeconds: unrecognizedSeconds, duration: reader.duration, words: words)
    }

    /// Розпізнає вікно, повторюючи спробу після кожної паузи зі списку (у секундах).
    private static func attempt(_ kit: WhisperKit, _ audio: [Float], _ options: DecodingOptions,
                                pauses: [Double], label: String) async -> Result<[TranscriptionResult], Swift.Error> {
        var last: Swift.Error = RecorderError("Вікно не розпізнано")
        for (index, pause) in pauses.enumerated() {
            if Task.isCancelled { return .failure(CancellationError()) }
            if pause > 0 { try? await Task.sleep(nanoseconds: UInt64(pause * 1e9)) }
            do {
                let results: [TranscriptionResult] = try await kit.transcribe(audioArray: audio, decodeOptions: options)
                return .success(results)
            } catch {
                last = error
                if ProcessInfo.processInfo.environment["MR_DEBUG"] != nil {
                    FileHandle.standardError.write(Data("\nFAIL \(label) attempt \(index): \(error)\n".utf8))
                }
            }
        }
        return .failure(last)
    }

    // MARK: - Фільтри

    private static func hasSignal(_ samples: [Float]) -> Bool {
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
        return peak > 0.004 // ≈ -48 dBFS
    }

    private static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "<\\|[^|]*\\|>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Уточнює межі сегмента за енергією сигналу. Whisper часто ставить початок сегмента
    /// на початок вікна, хоча мовлення починається після довгої тиші, — а порядок реплік
    /// двох каналів залежить саме від часу початку.
    private static func speechBounds(start: Double, end: Double, samples: [Float]) -> (start: Double, end: Double) {
        let rate = AudioStreamReader.sampleRate
        let frame = 320 // 20 мс
        let from = max(0, min(samples.count, Int(start * rate)))
        let to = max(from, min(samples.count, Int(end * rate)))
        let count = (to - from) / frame
        guard count >= 3 else { return (start, end) }
        var levels = [Float](repeating: 0, count: count)
        samples.withUnsafeBufferPointer { buffer in
            for i in 0..<count {
                vDSP_rmsqv(buffer.baseAddress! + from + i * frame, 1, &levels[i], vDSP_Length(frame))
            }
        }
        let threshold = max(0.004, (levels.max() ?? 0) * 0.15)
        guard let first = levels.firstIndex(where: { $0 >= threshold }),
              let last = levels.lastIndex(where: { $0 >= threshold }) else { return (start, end) }
        let refinedStart = max(start, Double(from + first * frame) / rate - 0.1)
        let refinedEnd = min(end, Double(from + (last + 1) * frame) / rate + 0.1)
        return refinedEnd > refinedStart ? (refinedStart, refinedEnd) : (start, end)
    }

    /// Проміжки вікна, не покриті жодним сегментом (довші за `minimum` секунд).
    private static func uncovered(_ covered: [(Double, Double)], duration: Double,
                                  minimum: Double) -> [(Double, Double)] {
        var gaps: [(Double, Double)] = []
        var cursor = 0.0
        for span in covered.sorted(by: { $0.0 < $1.0 }) {
            if span.0 - cursor >= minimum { gaps.append((cursor, span.0)) }
            cursor = max(cursor, span.1)
        }
        if duration - cursor >= minimum { gaps.append((cursor, duration)) }
        return gaps
    }

    /// Чи є в проміжку мовлення: щонайменше чверть 20-мс кадрів помітно гучніша за фон.
    private static func looksLikeSpeech(_ samples: [Float], from: Double, to: Double) -> Bool {
        let rate = AudioStreamReader.sampleRate
        let frame = 320
        let start = max(0, min(samples.count, Int(from * rate)))
        let end = max(start, min(samples.count, Int(to * rate)))
        let count = (end - start) / frame
        guard count >= 10 else { return false }
        var loud = 0
        samples.withUnsafeBufferPointer { buffer in
            for i in 0..<count {
                var level: Float = 0
                vDSP_rmsqv(buffer.baseAddress! + start + i * frame, 1, &level, vDSP_Length(frame))
                if level > 0.01 { loud += 1 }
            }
        }
        return Double(loud) / Double(count) > 0.25
    }

    /// Типові «галюцинації» Whisper на тиші та фоновому шумі.
    private static let phantomPhrases: [String] = [
        "дякую за перегляд", "дякую за увагу", "субтитри", "підписуйтесь на канал", "до зустрічі",
        "thanks for watching", "thank you for watching", "subtitles by", "продолжение следует",
        "спасибо за просмотр", "редактор субтитров",
    ]

    /// Відсіює сегменти, «розпізнані» на тиші (типова проблема Whisper на тихому каналі).
    private static func isPlausible(text: String, segment: TranscriptionSegment, samples: [Float]) -> Bool {
        let rate = AudioStreamReader.sampleRate
        let from = max(0, min(samples.count, Int(Double(segment.start) * rate)))
        let to = max(from, min(samples.count, Int(Double(segment.end) * rate)))
        var rms: Float = 0
        if to > from {
            samples.withUnsafeBufferPointer {
                vDSP_rmsqv($0.baseAddress! + from, 1, &rms, vDSP_Length(to - from))
            }
        }
        if rms < 0.0015 { return false } // ≈ -56 dBFS: у цьому проміжку практично тиша
        if segment.noSpeechProb > 0.8, segment.avgLogprob < -1 { return false }
        let lowered = text.lowercased()
        if rms < 0.01 || segment.noSpeechProb > 0.4,
           phantomPhrases.contains(where: { lowered.contains($0) }), text.count < 60 {
            return false
        }
        // Окреме «Дякую.» на тихому фоні — найчастіша галюцинація; справжня репліка звучить гучніше.
        let bare = lowered.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        if phantomWords.contains(bare), rms < 0.02 || segment.noSpeechProb > 0.3 {
            return false
        }
        return true
    }

    /// Окремі короткі слова, які Whisper «чує» на тиші. Відсіюються лише як цілий сегмент.
    private static let phantomWords: Set<String> = [
        "дякую", "дякую вам", "спасибо", "thank you", "thanks",
    ]
}
