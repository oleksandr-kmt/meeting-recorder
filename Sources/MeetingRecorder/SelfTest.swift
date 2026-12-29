import AVFoundation

/// Вбудована самоперевірка аудіоконвеєра без мікрофона та дозволів:
/// `MeetingRecorder --self-test [секунд]`
enum SelfTest {
    private static var failures = 0

    private static func check(_ condition: Bool, _ name: String, _ detail: String = "") {
        if !condition { failures += 1 }
        print("\(condition ? "✅" : "❌") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    }

    private static func duration(_ url: URL) -> Double {
        guard let file = try? AVAudioFile(forReading: url) else { return -1 }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    private static func residentMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : -1
    }

    static func run(engineSeconds: Double) -> Int32 {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mr-selftest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sr = AudioConst.sampleRate

        // 1. Кільцевий буфер
        do {
            let ring = AudioRing(channels: 1, capacityFrames: 8)
            var input: [Float] = (1...12).map(Float.init)
            ring.write(&input, frames: 6)
            var out = [Float](repeating: 0, count: 8)
            _ = ring.read(into: &out, frames: 4)
            input.withUnsafeBufferPointer { ring.write($0.baseAddress! + 6, frames: 6) }
            let n = ring.read(into: &out, frames: 8)
            check(n == 8 && Array(out[0..<8]) == [5, 6, 7, 8, 9, 10, 11, 12], "AudioRing wrap", "\(out)")
            ring.write(&input, frames: 12)
            ring.trim(toLatest: 2)
            let m = ring.read(into: &out, frames: 8)
            check(m == 2 && out[0] == 11 && out[1] == 12, "AudioRing overflow/trim")
        }

        // 2. Нормалізація 44.1 kHz / Int16 / стерео → 48 kHz Float
        do {
            let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 2, interleaved: true)!
            let normalizer = SampleNormalizer(outChannels: 1)
            var total = 0
            var peak: Float = 0
            for block in 0..<50 {
                let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 882)!
                pcm.frameLength = 882
                let p = pcm.int16ChannelData![0]
                for i in 0..<882 {
                    let t = Double(block * 882 + i) / 44_100
                    let v = Int16(sin(2 * .pi * 440 * t) * 16_000)
                    p[2 * i] = v
                    p[2 * i + 1] = v
                }
                normalizer.process(pcm: pcm) { data, frames in
                    total += frames
                    for i in 0..<frames { peak = max(peak, abs(data[i])) }
                }
            }
            check(abs(total - 48_000) < 600, "Ресемплінг 44.1→48 kHz", "\(total) кадрів за 1 с")
            check(peak > 0.4 && peak < 0.6, "Рівень після конвертації", "peak=\(peak)")
        }

        // 3. Лімітер
        do {
            var mixer = MixProcessor()
            mixer.mode = .mixStereo
            mixer.micGain = 4
            mixer.systemGain = 4
            let n = 4_800
            var sys = [Float](repeating: 0, count: n * 2)
            var mic = [Float](repeating: 0, count: n)
            for i in 0..<n {
                let v = Float(sin(2 * .pi * 300 * Double(i) / sr))
                sys[2 * i] = v; sys[2 * i + 1] = v; mic[i] = v
            }
            var out = [Float](repeating: 0, count: n * 2)
            mixer.process(system: &sys, mic: &mic, frames: n, out: &out)
            let peak = out.map(abs).max() ?? 0
            check(peak <= 0.9 && peak > 0.5, "Лімітер без кліпінгу", "peak=\(peak) при вході ×8")
        }

        // 4. Записувачі
        func feed(_ writer: RecordingWriter, channels: Int, seconds: Int, midway: (() -> Void)? = nil) throws {
            let n = 4_800
            var buf = [Float](repeating: 0, count: n * channels)
            for block in 0..<(seconds * 10) {
                for i in 0..<n {
                    let v = Float(sin(2 * .pi * 440 * Double(block * n + i) / sr)) * 0.5
                    for c in 0..<channels { buf[i * channels + c] = v }
                }
                try writer.write(&buf, frames: n)
                if block == seconds * 5 { midway?() }
            }
        }
        do {
            let url = dir.appendingPathComponent("a.m4a")
            let crashCopy = dir.appendingPathComponent("crash.m4a")
            let writer = try M4AWriter(url: url, channels: 2, bitrate: 160_000)
            try feed(writer, channels: 2, seconds: 20) {
                usleep(300_000)
                try? FileManager.default.copyItem(at: url, to: crashCopy) // імітація збою посеред запису
            }
            let t0 = Date()
            try writer.finish()
            let finalize = Date().timeIntervalSince(t0)
            check(finalize < 0.5, "M4A фіналізація", String(format: "%.3f с", finalize))
            let d = duration(url)
            check(abs(d - 20) < 0.2, "M4A тривалість", String(format: "%.2f с, %d байт", d, writer.bytesWritten))
            let dc = duration(crashCopy)
            check(dc > 5 && dc <= 12, "M4A читається після «збою»", String(format: "%.2f с із ~10 записаних", dc))

            let sem = DispatchSemaphore(value: 0)
            var ok = false
            Task.detached { ok = await M4AOptimizer.defragment(url: url); sem.signal() }
            sem.wait()
            let d2 = duration(url)
            check(ok && abs(d2 - 20) < 0.2, "M4A перепакування", String(format: "%.2f с", d2))

            let mono = dir.appendingPathComponent("mono.m4a")
            let monoWriter = try M4AWriter(url: mono, channels: 1, bitrate: 192_000)
            try feed(monoWriter, channels: 1, seconds: 4)
            try monoWriter.finish()
            check(abs(duration(mono) - 4) < 0.2, "M4A моно")
        } catch {
            check(false, "M4A запис", "\(error)")
        }
        do {
            let url = dir.appendingPathComponent("a.wav")
            let crashCopy = dir.appendingPathComponent("crash.wav")
            let writer = try WAVWriter(url: url, channels: 2)
            try feed(writer, channels: 2, seconds: 10) {
                try? FileManager.default.copyItem(at: url, to: crashCopy)
            }
            try writer.finish()
            check(abs(duration(url) - 10) < 0.01, "WAV тривалість", String(format: "%.2f с", duration(url)))
            let dc = duration(crashCopy)
            check(dc >= 3 && dc <= 5.2, "WAV читається після «збою»", String(format: "%.2f с із ~5 записаних", dc))
        } catch {
            check(false, "WAV запис", "\(error)")
        }

        // 5. Двигун у реальному часі (синтетичні джерела замість мікрофона та SCStream)
        do {
            let engine = RecorderEngine()
            let url = dir.appendingPathComponent("engine.m4a")
            try engine.start(.init(url: url, format: .m4a, bitrate: 128_000, mode: .splitStereo,
                                   micEnabled: false, systemEnabled: false, micUID: nil))
            let startRSS = residentMB()
            var maxRSS = startRSS
            let feeder = DispatchQueue(label: "feeder")
            final class Flag: @unchecked Sendable { var on = true }
            let running = Flag()
            let sync = NSLock()
            feeder.async {
                let n = 480
                var sys = [Float](repeating: 0, count: n * 2)
                var mic = [Float](repeating: 0, count: n)
                var pos = 0
                let begin = DispatchTime.now().uptimeNanoseconds
                while true {
                    sync.lock(); let go = running.on; sync.unlock()
                    if !go { break }
                    let due = Int(Double(DispatchTime.now().uptimeNanoseconds - begin) / 1e9 * sr)
                    while pos < due {
                        for i in 0..<n {
                            let t = Double(pos + i) / sr
                            let s = Float(sin(2 * .pi * 300 * t)) * 0.4
                            sys[2 * i] = s; sys[2 * i + 1] = s
                            mic[i] = Float(sin(2 * .pi * 1_000 * t)) * 0.2
                        }
                        engine.system.sink.ring.write(&sys, frames: n)
                        engine.mic.ring.write(&mic, frames: n)
                        pos += n
                    }
                    usleep(5_000)
                }
            }
            let wallStart = DispatchTime.now().uptimeNanoseconds
            let steps = Int(engineSeconds)
            for s in 0..<steps {
                Thread.sleep(forTimeInterval: 1)
                maxRSS = max(maxRSS, residentMB())
                if steps > 10, s % 30 == 29 {
                    let p = engine.progress()
                    print(String(format: "   … %d с, записано %.1f с, %d КБ, RSS %.1f МБ",
                                 s + 1, Double(p.frames) / sr, p.bytes / 1024, residentMB()))
                }
            }
            let wall = Double(DispatchTime.now().uptimeNanoseconds - wallStart) / 1e9
            let sem = DispatchSemaphore(value: 0)
            var stopError: Error?
            let t0 = Date()
            var finalize = 0.0
            engine.stop(optimize: false) { _, error in
                stopError = error
                finalize = Date().timeIntervalSince(t0)
                sem.signal()
            }
            // completion приходить на main — прокручуємо run loop
            while sem.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            sync.lock(); running.on = false; sync.unlock()
            check(stopError == nil, "Двигун: зупинка без помилок", String(format: "фіналізація %.3f с", finalize))
            let d = duration(url)
            check(abs(d - wall) < 0.25, "Двигун: тривалість = реальному часу",
                  String(format: "%.2f с запису за %.2f с реального часу", d, wall))
            check(maxRSS - startRSS < 30, "Двигун: пам'ять не росте",
                  String(format: "RSS %.1f → max %.1f МБ", startRSS, maxRSS))

            // Перевірка розділення каналів: L — 300 Гц (система) 0.4, R — 1 кГц (мікрофон) 0.2
            if let file = try? AVAudioFile(forReading: url),
               let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 96_000) {
                file.framePosition = 48_000
                try? file.read(into: buf, frameCount: 48_000)
                func rms(_ c: Int) -> Float {
                    let p = buf.floatChannelData![c]
                    var s: Float = 0
                    for i in 0..<Int(buf.frameLength) { s += p[i] * p[i] }
                    return (s / Float(max(1, buf.frameLength))).squareRoot()
                }
                let l = rms(0), r = rms(1)
                check(abs(l - 0.283) < 0.03 && abs(r - 0.141) < 0.03, "Двигун: Split Stereo без пропусків",
                      String(format: "RMS L=%.3f (очік. 0.283), R=%.3f (очік. 0.141)", l, r))
            } else {
                check(false, "Двигун: читання результату")
            }
        } catch {
            check(false, "Двигун", "\(error)")
        }

        // 5а. Пауза: її немає у файлі, а позиція стику й тривалість паузи зберігаються
        do {
            let engine = RecorderEngine()
            let url = dir.appendingPathComponent("pause.m4a")
            try engine.start(.init(url: url, format: .m4a, bitrate: 128_000, mode: .mixStereo,
                                   micEnabled: false, systemEnabled: false, micUID: nil))
            Thread.sleep(forTimeInterval: 1)
            engine.pause()
            Thread.sleep(forTimeInterval: 1.5)
            engine.resume()
            Thread.sleep(forTimeInterval: 1)
            let sem = DispatchSemaphore(value: 0)
            engine.stop(optimize: false) { _, _ in sem.signal() }
            while sem.wait(timeout: .now()) == .timedOut {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            let timeline = engine.timeline()
            let d = duration(url)
            let pause = timeline.pauses.first
            // Двигун пише із затримкою delayFrames; без джерел «хвоста» на стопі немає.
            let delay = Double(AudioConst.delayFrames) / AudioConst.sampleRate
            check(abs(d - (2 - delay)) < 0.2 && timeline.pauses.count == 1
                  && abs((pause?.position ?? 0) - (1 - delay)) < 0.15 && abs((pause?.duration ?? 0) - 1.5) < 0.2
                  && timeline.droppedSeconds == 0,
                  "Двигун: пауза поза файлом, стик зафіксовано",
                  String(format: "файл %.2f с, пауз %d, стик %.2f с, пауза %.2f с, скинуто %.1f с",
                         d, timeline.pauses.count, pause?.position ?? -1, pause?.duration ?? -1,
                         timeline.droppedSeconds))
        } catch {
            check(false, "Двигун: пауза", "\(error)")
        }

        // 6. Історія записів і тексти рядків
        MainActor.assumeIsolated {
            let md = """
            # Транскрипт: test

            *Тривалість 00:01:00 · модель large-v3*

            **[00:00:01] Співрозмовник:** Привіт, як справи?

            **[00:00:05] Я:** Добре.

            **[00:00:09] Я:** [фрагмент не розпізнано]

            **[00:00:30]** Без ролі.
            """
            // Позначки пауз у транскрипті: стик між частинами, абзаци не зливаються через паузу.
            let base = Date(timeIntervalSinceReferenceDate: 0)
            let pause = RecordingPause(position: 10, start: base, end: base.addingTimeInterval(5400))
            let segs = [TranscriptSegment(start: 1, end: 4, text: "До паузи."),
                        TranscriptSegment(start: 10.5, end: 12, text: "Після паузи.")]
            let rendered = TranscriptFormatter.render(segs, format: .md, title: "t", duration: 20,
                                                      model: .largeV3, pauses: [pause])
            let label = TranscriptFormatter.pauseLabel(pause)
            check(label.hasSuffix("(1 год 30 хв) —") && rendered.contains("*\(label)*")
                  && rendered.range(of: "До паузи.")!.lowerBound < rendered.range(of: label)!.lowerBound
                  && rendered.range(of: label)!.lowerBound < rendered.range(of: "Після паузи.")!.lowerBound
                  && rendered.contains("пауз: 1"),
                  "Транскрипт: позначка паузи на стику", rendered.replacingOccurrences(of: "\n", with: "⏎"))
            let tail = TranscriptFormatter.render(segs, format: .txt, title: "t", duration: 20, model: .largeV3,
                                                  pauses: [RecordingPause(position: 20, start: base, end: base)])
            check(!tail.contains("пауза"), "Транскрипт: пауза перед стопом не позначається")
            check(TranscriptText.plain(rendered, format: "md") == "До паузи.\n\n\(label)\n\nПісля паузи.",
                  "Копіювання: позначка паузи лишається")
            let tagFile = FileManager.default.temporaryDirectory.appendingPathComponent("mr-pausetag-\(UUID()).bin")
            FileManager.default.createFile(atPath: tagFile.path, contents: Data())
            PauseTag.write([pause], to: tagFile)
            check(PauseTag.read(from: tagFile) == [pause], "Паузи у розширеному атрибуті файлу")
            PauseTag.write([], to: tagFile)
            check(PauseTag.read(from: tagFile).isEmpty, "Паузи: очищення атрибута")
            try? FileManager.default.removeItem(at: tagFile)

            // Вікно записів: розбір .md (абзаци, спікери, паузи, нерозпізнане) і частки спікерів.
            let doc = TranscriptDocument.parse("""
            # Транскрипт: t

            *Тривалість 00:02:00 · модель large-v3 · пауз: 1*

            **[00:00:00] Спікер 1:** Привіт.

            **[00:00:30] Спікер 2:** [фрагмент не розпізнано]

            *— пауза 13:00–14:30 (1 год 30 хв) —*

            **[00:01:00] Спікер 2:** Продовжимо.

            **[00:01:30]** Без ролі.
            """)
            let shares = doc.speakers(duration: 120)
            check(doc.blocks.count == 5 && doc.paragraphs.count == 4
                  && doc.paragraphs[0].speaker == "Спікер 1" && doc.paragraphs[0].text == "Привіт."
                  && doc.paragraphs[1].isUnrecognized && doc.paragraphs[2].time == 60
                  && doc.paragraphs[3].speaker == nil
                  && { if case .pause = doc.blocks[2] { return true } else { return false } }()
                  && shares.map(\.name) == ["Спікер 1", "Спікер 2"]
                  && abs(shares[0].share - 0.5) < 1e-9,
                  "Вікно записів: розбір транскрипту й частки спікерів",
                  "\(doc.paragraphs.map { "\($0.time) \($0.speaker ?? "—"): \($0.text)" }) · \(shares.map { "\($0.name) \($0.share)" })")

            // Перейменування спікера (7г): лише мітки абзаців, не текст; ім'я в історії; злиття двох спікерів.
            let speakersFile = FileManager.default.temporaryDirectory.appendingPathComponent("mr-speakers-\(UUID()).md")
            try? """
            **[00:00:00] Спікер 1:** Привіт, я Спікер 1.

            **[00:00:10] Спікер 2:** Привіт.

            **[00:00:20] Спікер 3:** Це знову я.
            """.write(to: speakersFile, atomically: true, encoding: .utf8)
            let speakerHistory = RecordingHistory(persistent: false)
            speakerHistory.applyPreview([HistoryEntry(audioPath: "/tmp/sp.m4a", transcriptPath: speakersFile.path,
                                                      date: Date(), duration: 30, status: .ready)])
            if let e = speakerHistory.entries.first { try? speakerHistory.renameSpeaker(e, from: "Спікер 1", to: "Настя: HR*") }
            if let e = speakerHistory.entries.first { try? speakerHistory.renameSpeaker(e, from: "Спікер 3", to: "Настя HR") }
            let renamedText = (try? String(contentsOf: speakersFile, encoding: .utf8)) ?? ""
            let renamedDoc = TranscriptDocument.parse(renamedText)
            check(renamedDoc.paragraphs.map { $0.speaker ?? "" } == ["Настя HR", "Спікер 2", "Настя HR"]
                  && renamedText.contains("Привіт, я Спікер 1.")
                  && renamedDoc.speakers(duration: 30).count == 2
                  && speakerHistory.entries.first?.speakerNames == ["Спікер 1": "Настя HR", "Спікер 3": "Настя HR"],
                  "Перейменування спікера: мітки, ім'я в історії, злиття",
                  renamedText.replacingOccurrences(of: "\n", with: "⏎"))
            try? FileManager.default.removeItem(at: speakersFile)

            // Перетягування файлів (7д): лише формати, які вміємо розшифровувати; текст підказки.
            let dropped = TranscriptionModel.acceptable([
                URL(fileURLWithPath: "/tmp/a.M4A"), URL(fileURLWithPath: "/tmp/b.mov"), URL(fileURLWithPath: "/tmp/c.pdf"),
                URL(fileURLWithPath: "/tmp/d.wav"), URL(string: "https://example.com/e.mp3")!])
            check(dropped.map(\.lastPathComponent) == ["a.M4A", "b.mov", "d.wav"]
                  && StatusItemDropTarget.hintText(1) == "Відпустіть — розшифрувати 1 файл"
                  && StatusItemDropTarget.hintText(3) == "Відпустіть — розшифрувати 3 файли"
                  && StatusItemDropTarget.hintText(5) == "Відпустіть — розшифрувати 5 файлів",
                  "Перетягування: фільтр форматів і підказка", "\(dropped.map(\.lastPathComponent))")

            // Плеєр вікна (7в): тривалість, перехід, відрізки спікерів, поточний абзац, підписи.
            let toneURL = FileManager.default.temporaryDirectory.appendingPathComponent("mr-player-\(UUID()).caf")
            if let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
               let file = try? AVAudioFile(forWriting: toneURL, settings: format.settings),
               let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000) {
                buffer.frameLength = 48_000
                try? file.write(from: buffer)
            }
            let player = RecordingPlayer()
            player.load(toneURL)
            player.seek(to: 1.5)
            let lane = SpeakerLane.segments(doc, duration: 120)
            check(abs(player.duration - 3) < 0.05 && abs(player.time - 1.5) < 0.05 && player.started
                  && lane.count == 3 && lane[0].start == 0 && lane[0].end == 30 && lane[2].start == 60 && lane[2].end == 90
                  && RecordingDetail.current(in: doc, at: 75) == doc.paragraphs[2].id
                  && RecordingDetail.current(in: doc, at: 10) == doc.paragraphs[0].id
                  && RecordingPlayer.rateLabel(1.25) == "1,25×" && RecordingPlayer.clock(3725) == "1:02:05",
                  "Плеєр вікна: перехід, смуга спікерів, поточний абзац",
                  String(format: "тривалість %.2f, позиція %.2f, відрізків %d", player.duration, player.time, lane.count))
            // Прокрутка тексту: перехід смугою — так, клік по абзацу — ні; гучність запам'ятовується.
            let seeks = player.seekCount
            player.seek(to: 0.5, reveal: false)
            let afterTap = player.seekCount
            player.seek(to: 1)
            let savedVolume = UserDefaults.standard.object(forKey: "playerVolume")
            player.volume = 0.4
            let stored = UserDefaults.standard.double(forKey: "playerVolume")
            if let savedVolume { UserDefaults.standard.set(savedVolume, forKey: "playerVolume") }
            else { UserDefaults.standard.removeObject(forKey: "playerVolume") }
            check(afterTap == seeks && player.seekCount == seeks + 1 && abs(stored - 0.4) < 1e-6,
                  "Плеєр: прокрутка лише після переходу смугою, гучність зберігається")
            // Перемотка стрілками: ±N с від поточної позиції, без виходу за межі файлу.
            player.seek(to: 1)
            player.skip(1)
            let forward = player.time
            player.skip(-5)
            let clampedStart = player.time
            player.skip(15)
            check(abs(forward - 2) < 0.05 && clampedStart == 0 && abs(player.time - player.duration) < 0.1,
                  "Плеєр: перемотка ±N с у межах файлу",
                  String(format: "%.2f / %.2f / %.2f", forward, clampedStart, player.time))
            player.stop()
            try? FileManager.default.removeItem(at: toneURL)

            // Вікно записів: групи бічної панелі за датою (REDESIGN.md §9.1).
            let gnow = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 15))!
            func gEntry(_ daysAgo: Double) -> HistoryEntry {
                HistoryEntry(audioPath: "/tmp/g\(daysAgo).m4a", date: gnow.addingTimeInterval(-daysAgo * 86_400),
                             duration: 60, status: .audioOnly)
            }
            let grouped = RecentRecordingsSection.groups([gEntry(0.1), gEntry(1), gEntry(3), gEntry(40), gEntry(400)],
                                                         now: gnow)
            check(grouped.map(\.label) == ["Сьогодні", "Вчора", "Цей тиждень", "Листопад", "Листопад 2025"],
                  "Вікно записів: групи за датою", "\(grouped.map(\.label))")

            // Плавний прогрес: прогноз між звітами, стеля нижче наступної сходинки, без відкату назад.
            let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
            var smooth = TranscriptionModel.ProgressSmoother()
            smooth.real(phase: .transcribing, fraction: 0, at: t0)
            let noRate = smooth.predict(at: t0.addingTimeInterval(5))
            smooth.real(phase: .transcribing, fraction: 0.1, at: t0.addingTimeInterval(10))
            let mid = smooth.predict(at: t0.addingTimeInterval(15))       // 0.1 + 0.01 × 5
            let capped = smooth.predict(at: t0.addingTimeInterval(60))    // стеля 0.1 + 0.1 × 0.95
            smooth.real(phase: .transcribing, fraction: 0.15, at: t0.addingTimeInterval(61))
            let noBack = smooth.shown
            check(noRate == 0 && abs(mid - 0.15) < 1e-9 && abs(capped - 0.195) < 1e-9 && abs(noBack - 0.195) < 1e-9,
                  "Плавний прогрес: прогноз, стеля, без відкату",
                  String(format: "%.3f / %.3f / %.3f / %.3f", noRate, mid, capped, noBack))
            var prior = TranscriptionModel.ProgressSmoother(priorSecondsPerAudioSecond: 0.1, audioDuration: 1_000)
            prior.real(phase: .transcribing, fraction: 0, at: t0)
            let early = prior.predict(at: t0.addingTimeInterval(2))     // апріорі 0.01/с → 0.02
            prior.real(phase: .transcribing, fraction: 0.5, at: t0.addingTimeInterval(40))
            let speed = prior.secondsPerAudioSecond(audioDuration: 1_000) ?? -1   // 40 с / 500 с аудіо
            check(abs(early - 0.02) < 1e-9 && abs(speed - 0.08) < 1e-9,
                  "Плавний прогрес: швидкість з минулих розшифровок і її вимір",
                  String(format: "%.3f, %.3f с/с", early, speed))

            // Діаризація: номери за порядком появи, перекриття переважає, тиша — до найближчого спікера.
            var mixed = [TranscriptSegment(start: 0, end: 4, text: "a"),
                         TranscriptSegment(start: 5, end: 9, text: "b"),
                         TranscriptSegment(start: 9.5, end: 12, text: "c"),
                         TranscriptSegment(start: 30, end: 31, text: "d")]
            let turns: [Diarization.Turn] = [(0, 4.5, 7), (4.5, 8.5, 2), (8.5, 9.2, 7), (9.6, 12, 7)]
            Diarization.label(&mixed, turns: turns, eligible: { $0 == nil }, make: { .numbered($0) })
            check(mixed.map(\.speaker) == [.numbered(1), .numbered(2), .numbered(1), .numbered(1)],
                  "Діаризація: «Спікер N» за порядком появи й перекриттям", "\(mixed.map { $0.speaker?.label ?? "—" })")
            var split = [TranscriptSegment(start: 0, end: 3, text: "x", speaker: .other),
                         TranscriptSegment(start: 3, end: 5, text: "y", speaker: .me),
                         TranscriptSegment(start: 6, end: 8, text: "z", speaker: .other)]
            Diarization.label(&split, turns: [(0, 3, 0), (6, 8, 1)], eligible: { $0 == .other },
                              make: { .otherNumbered($0) })
            check(split.map(\.speaker) == [.otherNumbered(1), .me, .otherNumbered(2)],
                  "Діаризація Split Stereo: «Я» не чіпаємо")
            // Сегмент, що захопив двох людей без паузи, розрізається за часом слів.
            var glued = [TranscriptSegment(start: 0, end: 2.6, text: "Привіт як окей", words: [
                TranscriptWord(start: 0, end: 1, text: " Привіт"), TranscriptWord(start: 1, end: 2, text: " як"),
                TranscriptWord(start: 2.2, end: 2.6, text: " окей")])]
            Diarization.label(&glued, turns: [(0, 2.1, 3), (2.1, 5, 8)], eligible: { $0 == nil },
                              make: { .numbered($0) })
            check(glued.map(\.text) == ["Привіт як", "окей"] && glued.map(\.speaker) == [.numbered(1), .numbered(2)]
                  && abs(glued[1].start - 2.2) < 1e-9,
                  "Діаризація: склеєна репліка розрізається на межі голосу",
                  "\(glued.map { "\($0.speaker?.label ?? "—"): \($0.text)" })")
            var single = [TranscriptSegment(start: 0, end: 3, text: "s")]
            Diarization.label(&single, turns: [(0, 3, 4)], eligible: { $0 == nil }, make: { .numbered($0) })
            check(single[0].speaker == nil, "Діаризація: один спікер — без міток")

            let plain = TranscriptText.plain(md, format: "md")
            check(plain == "Співрозмовник: Привіт, як справи?\n\nЯ: Добре.\n\nЯ: [фрагмент не розпізнано]\n\nБез ролі.",
                  "Копіювання: ролі без таймкодів", plain.replacingOccurrences(of: "\n", with: "⏎"))
            check(TranscriptText.modelName(in: md) == "large-v3", "Модель з транскрипту")
            check(TranscriptText.unrecognizedSeconds(in: md) == 21, "Тривалість пропуску з транскрипту",
                  "\(TranscriptText.unrecognizedSeconds(in: md))")
            check(RecentRecordingsSection.duration(571) == "9:31" && RecentRecordingsSection.duration(6252) == "1:44:12",
                  "Формат тривалості")
            check(RecentRecordingsSection.plural(1, "фрагмент", "фрагменти", "фрагментів") == "фрагмент"
                  && RecentRecordingsSection.plural(3, "фрагмент", "фрагменти", "фрагментів") == "фрагменти"
                  && RecentRecordingsSection.plural(11, "фрагмент", "фрагменти", "фрагментів") == "фрагментів"
                  && RecentRecordingsSection.plural(22, "фрагмент", "фрагменти", "фрагментів") == "фрагменти",
                  "Множина українською")
            let now = Date()
            check(RecentRecordingsSection.title(now, now: now).hasPrefix("Сьогодні, ")
                  && RecentRecordingsSection.title(now.addingTimeInterval(-86_400), now: now).hasPrefix("Вчора, "),
                  "Заголовок рядка: сьогодні/вчора")
            check(RecentRecordingsSection.percent(0.004, minimumOne: true) == "< 1 %"
                  && RecentRecordingsSection.percent(0.02) == "2 %", "Відсоток пропусків")

            check(SourceIssue.system(age: 4.9) == .none && SourceIssue.system(age: 5) == .warning
                  && SourceIssue.system(age: 29) == .warning && SourceIssue.system(age: 30) == .stalled
                  && SourceIssue.mic(age: 60) == .warning && SourceIssue.mic(age: 1) == .none,
                  "Пороги проблем джерел: 5 с / 30 с")

            // Етап 4: без активної моделі файл у чергу не ставиться, програма просить обрати модель.
            let noModel = TranscriptionModel(preview: true)
            noModel.previewNoModel = true
            var askedForModel = false
            noModel.onNeedsModel = { askedForModel = true }
            noModel.enqueue(dir.appendingPathComponent("x.m4a"))
            check(askedForModel && noModel.queued == 0 && noModel.currentURL == nil,
                  "Без моделі: розшифровка не стартує, відкриваються налаштування")

            let storage = dir.appendingPathComponent("history.json")
            let history = RecordingHistory(storage: storage)
            let a = dir.appendingPathComponent("a.m4a"), b = dir.appendingPathComponent("b.m4a")
            FileManager.default.createFile(atPath: a.path, contents: Data([0]))
            FileManager.default.createFile(atPath: b.path, contents: Data([0]))
            history.addRecording(url: a, date: now.addingTimeInterval(-60), duration: 60, status: .audioOnly)
            history.addRecording(url: b, date: now, duration: 30, status: .audioOnly)
            history.markQueued(a)
            check(history.ordered.first?.audioPath == a.path, "Історія: «У черзі» вгорі списку")
            history.markCancelled(a)
            check(history.entry(for: a)?.status == .audioOnly && history.ordered.first?.audioPath == b.path,
                  "Історія: скасування повертає попередній стан і порядок")
            let outcome = TranscriptionOutcome(url: dir.appendingPathComponent("a.md"), unrecognized: 2,
                                               unrecognizedSeconds: 6, duration: 60, words: 120)
            history.markQueued(a)
            history.markTranscribing(a)
            history.markFinished(a, outcome: outcome, model: .largeV3Turbo)
            let finished = history.entry(for: a)
            check(finished?.status == .incomplete && abs((finished?.unrecognizedFraction ?? 0) - 0.1) < 1e-9
                  && finished?.model == "large-v3-turbo", "Історія: неповний транскрипт, частка 10 %")
            let reloaded = RecordingHistory(storage: storage)
            check(reloaded.entries.count == 2 && reloaded.entry(for: a)?.status == .incomplete, "Історія: зберігається на диск")
            history.markQueued(b)
            let afterRestart = RecordingHistory(storage: storage)
            check(afterRestart.entry(for: b)?.status == .audioOnly, "Історія: черга не переживає перезапуску")
            try? FileManager.default.removeItem(at: b)
            afterRestart.pruneMissing()
            check(afterRestart.entry(for: b) == nil && afterRestart.entries.count == 1, "Історія: зниклі файли прибираються")

            // Етап 6: тека на кожен запис, перейменування, видалення з поверненням (REDESIGN.md §3.5).
            let fm = FileManager.default
            let library = dir.appendingPathComponent("library", isDirectory: true)
            try? fm.removeItem(at: library)
            let start = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 14, minute: 2))!
            let first = try? RecordingFiles.newRecording(in: library, date: start, fileExtension: "m4a")
            let second = try? RecordingFiles.newRecording(in: library, date: start, fileExtension: "m4a")
            check(first?.path.hasSuffix("library/2026-12-29 14-02/2026-12-29 14-02.m4a") == true
                  && second?.path.hasSuffix("library/2026-12-29 14-02 (2)/2026-12-29 14-02 (2).m4a") == true,
                  "Файли: тека на кожен запис, зайнята назва → « (2)»",
                  "\(first?.path ?? "—") · \(second?.lastPathComponent ?? "—")")
            if let first {
                fm.createFile(atPath: first.path, contents: Data([1]))
                let md = first.deletingPathExtension().appendingPathExtension("md")
                fm.createFile(atPath: md.path, contents: Data("# t".utf8))
                ChannelTag.write(.splitStereo, to: first)
                let files = RecordingHistory(storage: dir.appendingPathComponent("history-files.json"))
                files.addRecording(url: first, date: start, duration: 60, status: .ready)
                files.update(first) { $0.transcriptPath = md.path }
                if let entry = files.entry(for: first) {
                    try? files.rename(entry, title: "Синк: продукт/план")
                }
                let renamed = files.entries.first
                let folder = library.appendingPathComponent("2026-12-29 14-02 Синк- продукт-план")
                let newAudio = folder.appendingPathComponent("2026-12-29 14-02 Синк- продукт-план.m4a")
                check(renamed?.audioPath == newAudio.path
                      && renamed?.transcriptPath == folder.appendingPathComponent("2026-12-29 14-02 Синк- продукт-план.md").path
                      && renamed?.title == "Синк- продукт-план" && fm.fileExists(atPath: newAudio.path)
                      && !fm.fileExists(atPath: first.deletingLastPathComponent().path)
                      && ChannelTag.read(from: newAudio) == .splitStereo,
                      "Перейменування: тека й файли, дата лишається, позначки на місці",
                      renamed?.audioPath ?? "—")
                if let entry = files.entries.first { try? files.rename(entry, title: "  ") }
                check(files.entries.first?.audioPath.hasSuffix("2026-12-29 14-02/2026-12-29 14-02.m4a") == true
                      && files.entries.first?.title == nil, "Перейменування: порожня назва — лише дата")
                if let entry = files.entries.first, let gone = try? files.moveToTrash(entry) {
                    let wasRemoved = files.entries.isEmpty && !fm.fileExists(atPath: entry.audioPath)
                    try? files.restore(gone)
                    check(wasRemoved && files.entries.count == 1 && fm.fileExists(atPath: entry.audioPath)
                          && fm.fileExists(atPath: entry.transcriptPath ?? ""),
                          "Видалення: тека в Кошик і назад зі «Скасувати»")
                    if let back = files.entries.first, let again = try? files.moveToTrash(back) {
                        // прибираємо за собою з Кошика
                        for item in again.items { try? fm.removeItem(at: item.trashed) }
                    }
                } else {
                    check(false, "Видалення: тека в Кошик і назад зі «Скасувати»")
                }
            }
            // Старий запис у корені теки: перейменовуються лише аудіо й транскрипт.
            let old = library.appendingPathComponent("Recording_2026-01-05_12-17-48.m4a")
            fm.createFile(atPath: old.path, contents: Data([1]))
            let oldFiles = RecordingHistory(storage: dir.appendingPathComponent("history-old.json"))
            oldFiles.addRecording(url: old, date: start, duration: 60, status: .audioOnly)
            if let entry = oldFiles.entry(for: old) { try? oldFiles.rename(entry, title: "Планування") }
            check(oldFiles.entries.first?.audioPath == library.appendingPathComponent("2026-12-29 14-02 Планування.m4a").path,
                  "Перейменування старого запису без власної теки", oldFiles.entries.first?.audioPath ?? "—")
            try? fm.removeItem(at: library)
        }

        print(failures == 0 ? "\nУсі перевірки пройдено." : "\nПровалено перевірок: \(failures)")
        return failures == 0 ? 0 : 1
    }
}
