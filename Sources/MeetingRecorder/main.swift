import AppKit

if let index = CommandLine.arguments.firstIndex(of: "--self-test") {
    let seconds = CommandLine.arguments.dropFirst(index + 1).first.flatMap(Double.init) ?? 5
    exit(SelfTest.run(engineSeconds: seconds))
}

// Діаризація (перевірка точності): MeetingRecorder --diarize <аудіо> [--minutes N] [--srt <файл>] [--out <md>]
if CommandLine.arguments.contains("--diarize") {
    let args = CommandLine.arguments
    Task.detached {
        exit(await DiarizationProbe.run(arguments: args))
    }
    dispatchMain()
}

// Транскрибація з командного рядка:
//   MeetingRecorder --transcribe <файл> [--model large-v3-turbo|large-v3|medium|small|tiny]
//                   [--lang uk|auto|en] [--format md|txt|srt] [--out <шлях>] [--no-speakers]
//   Код виходу 3 — транскрипт створено, але частину фрагментів не розпізнано.
if let index = CommandLine.arguments.firstIndex(of: "--transcribe") {
    let args = CommandLine.arguments
    func value(_ flag: String) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }
    guard index + 1 < args.count else {
        print("Вкажіть файл: --transcribe <файл>")
        exit(2)
    }
    var options = TranscriptionOptions()
    if let m = value("--model").flatMap(TranscriptModel.init(shortName:)) { options.model = m }
    if let l = value("--lang").flatMap(TranscriptLanguage.init(rawValue:)) { options.language = l }
    if let f = value("--format").flatMap(TranscriptFormat.init(rawValue:)) { options.format = f }
    if args.contains("--no-speakers") { options.diarize = false }
    let input = URL(fileURLWithPath: args[index + 1])
    let output = value("--out").map { URL(fileURLWithPath: $0) }
    let started = Date()
    // Довга розшифровка не повинна перериватися сном Mac.
    let activity = ProcessInfo.processInfo.beginActivity(
        options: [.userInitiated, .idleSystemSleepDisabled], reason: "Транскрибація аудіо")
    final class Estimate: @unchecked Sendable {
        private let lock = NSLock()
        private var estimator = TranscriptionModel.RemainingEstimator()
        func next(_ phase: TranscriptionPhase, _ fraction: Double?) -> String? {
            lock.lock(); defer { lock.unlock() }
            return estimator.estimate(phase: phase, fraction: fraction)
        }
    }
    let estimate = Estimate()
    Task.detached {
        do {
            let result = try await TranscriptionManager.shared.transcribe(url: input, options: options, output: output) { phase, fraction, detail in
                let percent = fraction.map { String(format: " %3.0f%%", $0 * 100) } ?? ""
                let parts = [detail, estimate.next(phase, fraction).map { "лишилося \($0)" }].compactMap { $0 }
                let extra = parts.isEmpty ? "" : " · " + parts.joined(separator: " · ")
                FileHandle.standardError.write(Data("\r\(phase.title)\(percent)\(extra)   ".utf8))
            }
            FileHandle.standardError.write(Data(String(format: "\nГотово за %.1f с\n", Date().timeIntervalSince(started)).utf8))
            if result.unrecognized > 0 {
                FileHandle.standardError.write(Data("Не розпізнано фрагментів: \(result.unrecognized)\n".utf8))
            }
            print(result.url.path)
            ProcessInfo.processInfo.endActivity(activity)
            exit(result.unrecognized > 0 ? 3 : 0)
        } catch {
            FileHandle.standardError.write(Data("\nПомилка: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
    dispatchMain()
}

// Пробний імпорт історії з теки (нічого не пише поруч із записами; історія — у тимчасовому файлі):
//   --history-dry-run <тека>
if let index = CommandLine.arguments.firstIndex(of: "--history-dry-run") {
    let args = CommandLine.arguments
    let folder = URL(fileURLWithPath: index + 1 < args.count ? args[index + 1] : ".")
    MainActor.assumeIsolated {
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent("mr-history-\(UUID().uuidString).json")
        let history = RecordingHistory(storage: storage)
        history.importExistingIfEmpty(folder: folder)
        RunLoop.main.run(until: Date().addingTimeInterval(3)) // тривалості читаються асинхронно
        for entry in history.ordered {
            let percent = entry.status == .incomplete ? " " + RecentRecordingsSection.percent(entry.unrecognizedFraction, minimumOne: true) : ""
            print("\(RecentRecordingsSection.title(entry.date))  \(RecentRecordingsSection.duration(entry.duration))  "
                  + "\(entry.status.rawValue)\(percent)  \(entry.model ?? "-")  слів: \(entry.words.map(String.init) ?? "-")  "
                  + URL(fileURLWithPath: entry.audioPath).lastPathComponent)
        }
        try? FileManager.default.removeItem(at: storage)
    }
    exit(0)
}

// Знімки popover у PNG (перевірка вигляду без Menu Bar): --render-popover <тека> [фільтр-стану]
if let index = CommandLine.arguments.firstIndex(of: "--render-popover") {
    let args = CommandLine.arguments
    let directory = URL(fileURLWithPath: index + 1 < args.count ? args[index + 1] : "popover-snapshots")
    let only = index + 2 < args.count ? args[index + 2] : nil
    exit(MainActor.assumeIsolated { PopoverSnapshot.run(directory: directory, only: only) })
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
