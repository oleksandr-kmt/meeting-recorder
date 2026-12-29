import AppKit
import SwiftUI

/// Знімки popover у PNG для перевірки вигляду без Menu Bar і без керування екраном:
/// `MeetingRecorder --render-popover <тека>`. Рендерить справжній `PopoverView` у вікні поза екраном,
/// у світлій і темній темах, у фіксованих станах. Налаштувань користувача не змінює.
///
/// Запускати з бінарника всередині .app (`build/MeetingRecorder.app/Contents/MacOS/MeetingRecorder`):
/// сповіщенням потрібен ідентифікатор бандла.
@MainActor
enum PopoverSnapshot {
    struct Case {
        let name: String
        let apply: (AppModel) -> Void
    }

    static func wave(_ seed: Int) -> [Float] {
        (0..<36).map { i in
            let x = Float(i + seed)
            return max(0.08, min(1, 0.45 + 0.3 * sin(x * 0.9) + 0.2 * sin(x * 2.3)))
        }
    }

    /// Приклад історії: усі шість статусів рядка.
    static func sampleHistory() -> [HistoryEntry] {
        let now = Date()
        func ago(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }
        var ready = HistoryEntry(audioPath: "/tmp/a.m4a", transcriptPath: "/tmp/a.md", date: ago(1), duration: 1928,
                                 status: .ready)
        ready.model = "large-v3"; ready.words = 11_920
        ready.title = "Синк продукту" // етап 6: рядок із назвою
        var incomplete = HistoryEntry(audioPath: "/tmp/b.m4a", transcriptPath: "/tmp/b.md", date: ago(5),
                                      duration: 6252, status: .incomplete)
        incomplete.unrecognizedFraction = 0.02; incomplete.unrecognizedCount = 3; incomplete.model = "large-v3-turbo"
        let audioOnly = HistoryEntry(audioPath: "/tmp/c.m4a", date: ago(26), duration: 571, status: .audioOnly)
        var failed = HistoryEntry(audioPath: "/tmp/d.m4a", date: ago(30), duration: 1455, status: .failed)
        failed.errorText = "файл пошкоджено"
        let transcribing = HistoryEntry(audioPath: "/tmp/e.m4a", date: ago(0.3), duration: 1928, status: .transcribing)
        let queued = HistoryEntry(audioPath: "/tmp/f.m4a", date: ago(0.8), duration: 1120, status: .queued)
        return [ready, incomplete, audioOnly, failed, transcribing, queued]
    }

    static func history(_ statuses: Set<HistoryEntry.Status>) -> (AppModel) -> Void {
        { model in
            model.transcription.history.applyPreview(sampleHistory().filter { statuses.contains($0.status) })
            let transcribing = statuses.contains(.transcribing)
            model.transcription.applyPreview(
                url: transcribing ? URL(fileURLWithPath: "/tmp/e.m4a") : nil,
                model: transcribing ? .largeV3Turbo : nil,
                status: transcribing
                    ? .init(fileName: "e.m4a", phase: .transcribing, fraction: 0.47, detail: nil, remaining: "≈ 4 хв")
                    : nil)
        }
    }

    static let cases: [Case] = [
        // Етап 6: понад 5 записів — список прокручується, видно рівно 5 рядків.
        Case(name: "10-scroll") { model in
            model.applyPreview(state: .idle, elapsed: 0, fileSize: 0, blink: true, micGranted: true,
                               screenGranted: true, activeMic: nil, systemProblem: nil)
            var entries = sampleHistory().filter { $0.status != .transcribing && $0.status != .queued }
            for day in 2...4 {
                entries.append(HistoryEntry(audioPath: "/tmp/old\(day).m4a", transcriptPath: "/tmp/old\(day).md",
                                            date: Date().addingTimeInterval(-Double(day) * 86_400), duration: 2400,
                                            status: .ready))
            }
            model.transcription.history.applyPreview(entries)
            model.transcription.applyPreview(url: nil, model: nil, status: nil)
        },
        Case(name: "1-idle") { model in
            model.applyPreview(state: .idle, elapsed: 0, fileSize: 0, blink: true, micGranted: true,
                               screenGranted: true, activeMic: nil, systemProblem: nil)
            // етап 3: шкали до запису, поки popover відкритий
            model.levels.applyPreview(mic: 0.45, system: 0.55, history: Array(repeating: 0, count: 36))
            history([.ready, .incomplete, .audioOnly])(model)
        },
        Case(name: "2-recording") { model in
            model.applyPreview(state: .recording, elapsed: 5055, fileSize: 48_200_000, blink: true, micGranted: true,
                               screenGranted: true, activeMic: "MacBook Pro Microphone", systemProblem: nil)
            model.levels.applyPreview(mic: 0.62, system: 0.78, history: wave(0))
            history([.ready, .incomplete, .audioOnly])(model)
        },
        Case(name: "3-paused") { model in
            model.applyPreview(state: .paused, elapsed: 5055, fileSize: 48_200_000, blink: true, micGranted: true,
                               screenGranted: true, activeMic: "MacBook Pro Microphone", systemProblem: nil)
            model.levels.applyPreview(mic: 0, system: 0, history: wave(0))
            history([.transcribing, .queued, .ready])(model)
        },
        Case(name: "6-hover") { model in
            model.applyPreview(state: .idle, elapsed: 0, fileSize: 0, blink: true, micGranted: true,
                               screenGranted: true, activeMic: nil, systemProblem: nil)
            model.levels.applyPreview(mic: 0, system: 0, history: Array(repeating: 0, count: 36))
            history([.ready, .audioOnly])(model)
            RecentRecordingsSection.previewHoverFirst = true
        },
        Case(name: "4-first-launch") { model in
            model.applyPreview(state: .idle, elapsed: 0, fileSize: 0, blink: true, micGranted: false,
                               screenGranted: false, activeMic: nil, systemProblem: nil)
            model.levels.applyPreview(mic: 0, system: 0, history: Array(repeating: 0, count: 36))
            history([])(model)
            model.transcription.previewNoModel = true
        },
        Case(name: "9-no-model") { model in
            model.applyPreview(state: .idle, elapsed: 0, fileSize: 0, blink: true, micGranted: true,
                               screenGranted: true, activeMic: nil, systemProblem: nil)
            model.levels.applyPreview(mic: 0.4, system: 0.5, history: Array(repeating: 0, count: 36))
            history([.audioOnly])(model)
            model.transcription.previewNoModel = true
        },
        Case(name: "5-source-problem") { model in
            model.applyPreview(state: .recording, elapsed: 754, fileSize: 7_300_000, blink: false, micGranted: true,
                               screenGranted: true, activeMic: nil,
                               systemProblem: "Системний звук недоступний: потік зупинено")
            model.levels.applyPreview(mic: 0, system: 0, history: wave(5))
            history([.failed, .incomplete, .ready])(model)
            model.applyPreviewIssues(mic: .warning, system: .warning, alert: true)
        },
        Case(name: "7-no-sound-30s") { model in
            model.applyPreview(state: .recording, elapsed: 2282, fileSize: 21_900_000, blink: true, micGranted: true,
                               screenGranted: true, activeMic: "MacBook Pro Microphone",
                               systemProblem: "Системний звук недоступний: потік зупинено")
            model.levels.applyPreview(mic: 0.5, system: 0, history: wave(9))
            history([.ready, .incomplete, .audioOnly])(model)
            model.applyPreviewIssues(system: .stalled, alert: true)
        },
        Case(name: "8-restart-needed") { model in
            model.applyPreview(state: .idle, elapsed: 0, fileSize: 0, blink: true, micGranted: true,
                               screenGranted: false, activeMic: nil, systemProblem: nil)
            model.levels.applyPreview(mic: 0.4, system: 0, history: Array(repeating: 0, count: 36))
            history([.ready, .incomplete, .audioOnly])(model)
            model.applyPreviewIssues(restartNeeded: true)
        },
    ]

    static func run(directory: URL, only: String? = nil) -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        AppModel.previewMode = true
        let model = AppModel()
        var written = 0
        for item in cases where only == nil || item.name.contains(only!) {
            for dark in [false, true] {
                RecentRecordingsSection.previewHoverFirst = false
                model.transcription.previewNoModel = false
                item.apply(model)
                let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
                let root = PopoverView(model: model, settings: model.settings,
                                       openSettings: { _ in }, transcribeFile: {}, quit: {})
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.controlActiveState, .key)
                let host = NSHostingView(rootView: root)
                host.appearance = appearance
                let size = host.fittingSize
                let window = SnapshotWindow(contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = appearance
                window.contentView = host
                window.orderFrontRegardless()
                window.makeKey()
                // даємо SwiftUI і AppKit-контролам домалюватися
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                host.layoutSubtreeIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: rep)
                let url = directory.appendingPathComponent("\(item.name)-\(dark ? "dark" : "light").png")
                if let data = rep.representation(using: .png, properties: [:]), (try? data.write(to: url)) != nil {
                    print(url.path)
                    written += 1
                }
                window.orderOut(nil)
            }
        }
        if only == "rows" {
            measureSourceRows()
            return 0
        }
        if only == "progress" {
            return measureIndeterminateBar() ? 0 : 1
        }
        if only == nil || "settings".contains(only!) {
            written += renderSettings(model: model, directory: directory)
        }
        if only == nil || "menubar".contains(only!) {
            if renderMenuBar(to: directory.appendingPathComponent("menubar.png")) { written += 1 }
        }
        if only == nil || "window".contains(only!) {
            written += renderRecordsWindow(model: model, directory: directory)
        }
        return written > 0 ? 0 : 1
    }

    /// Вікно записів (REDESIGN.md §9): обраний запис із транскриптом, запис без транскрипту, порожня бібліотека.
    static func renderRecordsWindow(model: AppModel, directory: URL) -> Int {
        var written = 0
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mr-window-preview", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transcript = folder.appendingPathComponent("a.md")
        try? """
        # Транскрипт: a

        *Тривалість 00:32:08 · модель large-v3*

        **[00:00:04] Спікер 1:** Всім привіт. Почнемо з цілей кварталу, далі — план на наступний місяць і питання по релізу.

        **[00:00:21] Спікер 2:** Так, нову функцію випустили минулого тижня, перші відгуки вже є.

        **[00:01:02] Спікер 3:** Можемо вже подивитися цифри, але лише за кілька днів — повний період ще не минув.

        **[00:01:15] Спікер 2:** [фрагмент не розпізнано]

        **[00:01:40] Спікер 2:** Давайте оновимо зараз, щоб бачити динаміку, а через місяць перерахуємо.

        *— пауза 11:00–11:20 (20 хв) —*

        **[00:12:10] Спікер 1:** Продовжимо. Наступний блок — оцінка: скільки людей і скільки часу потрібно.

        **[00:12:38] Спікер 3:** Закладаємо запас часу: тестування зазвичай триває довше, ніж плануємо.
        """.write(to: transcript, atomically: true, encoding: .utf8)
        var entries = sampleHistory()
        entries[0].transcriptPath = transcript.path
        model.transcription.history.applyPreview(entries)
        model.transcription.applyPreview(url: URL(fileURLWithPath: "/tmp/e.m4a"), model: .largeV3Turbo,
                                         status: .init(fileName: "e.m4a", phase: .transcribing, fraction: 0.47,
                                                       detail: nil, remaining: "≈ 4 хв"))
        // Новий стан на кожен знімок: попередні вікна-знімки ще живі й теж слухають запити стану.
        func shot(_ name: String, select: UUID?, dark: Bool, rename: Bool = false) {
            let state = RecordingsWindowController.State()
            state.selected = select
            if rename { state.renameRequest = select }
            let view = RecordingsWindowView(model: model, transcription: model.transcription,
                                            history: model.transcription.history, state: state)
                .frame(width: 1100, height: 720)
                .environment(\.controlActiveState, .key)
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            if snapshot(view, appearance: appearance, to: directory.appendingPathComponent("\(name).png")) { written += 1 }
        }
        shot("window-1-transcript-light", select: entries[0].id, dark: false)
        shot("window-1-transcript-dark", select: entries[0].id, dark: true)
        shot("window-2-transcribing-light", select: entries.first { $0.status == .transcribing }?.id, dark: false)
        shot("window-4-rename-light", select: entries[0].id, dark: false, rename: true)
        // Перетягування файлів на вікно (7д).
        let dropState = RecordingsWindowController.State()
        dropState.selected = entries[0].id
        let drop = ZStack {
            RecordingsWindowView(model: model, transcription: model.transcription,
                                 history: model.transcription.history, state: dropState)
            FileDropOverlay(count: 2, model: .largeV3Full)
        }
        .frame(width: 1100, height: 720)
        .environment(\.controlActiveState, .key)
        if snapshot(drop, appearance: NSAppearance(named: .aqua)!,
                    to: directory.appendingPathComponent("window-5-drop-light.png")) { written += 1 }
        model.transcription.history.applyPreview([])
        shot("window-3-empty-light", select: nil, dark: false)
        return written
    }

    /// Вкладки налаштувань (світла тема): Файли, Аудіо, Транскрибація (з моделями і без), Система.
    /// Рендериться лише вміст вкладки — панель вкладок-іконок малює AppKit у заголовку вікна.
    static func renderSettings(model: AppModel, directory: URL) -> Int {
        var written = 0
        let light = NSAppearance(named: .aqua)!
        func page<V: View>(_ name: String, _ view: V) {
            let root = view.frame(width: SettingsLayout.width).environment(\.controlActiveState, .key)
            if snapshot(root, appearance: light, to: directory.appendingPathComponent("\(name).png")) { written += 1 }
        }
        model.transcription.previewReadyModels = [.largeV3Turbo, .largeV3Full]
        model.transcription.previewNoModel = false
        page("settings-1-files", FilesSettingsTab(model: model, settings: model.settings))
        page("settings-2-audio", AudioSettingsTab(model: model, settings: model.settings))
        page("settings-3-transcription", TranscriptionSettingsTab(model: model, transcription: model.transcription,
                                                                  settings: model.settings))
        model.transcription.previewReadyModels = []
        model.transcription.previewNoModel = true
        page("settings-3-transcription-no-model", TranscriptionSettingsTab(model: model, transcription: model.transcription,
                                                                           settings: model.settings))
        model.transcription.previewNoModel = false
        model.transcription.previewReadyModels = nil
        model.applyPreview(state: .idle, elapsed: 0, fileSize: 0, blink: true, micGranted: true, screenGranted: false,
                           activeMic: nil, systemProblem: nil)
        page("settings-4-system", SystemSettingsTab(model: model, settings: model.settings))
        return written
    }

    /// Рендерить довільний SwiftUI-вид у вікні поза екраном і пише PNG.
    static func snapshot<V: View>(_ view: V, appearance: NSAppearance, to url: URL) -> Bool {
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = appearance
        let size = host.fittingSize
        let window = SnapshotWindow(contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size),
                                    styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = host
        window.orderFrontRegardless()
        window.makeKey()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: url)) != nil
    }

    /// Смужка без частки («Підготовка моделі») має пробігати всю доріжку, а не лише її ліву третину:
    /// `--render-popover <тека> progress`. Знімає смужку протягом одного циклу анімації і друкує,
    /// до якої частки ширини доходив її правий край.
    static func measureIndeterminateBar() -> Bool {
        let width: CGFloat = 300
        let host = NSHostingView(rootView: ThinProgress(fraction: nil).frame(width: width, height: 4)
            .background(Color.white))
        host.appearance = NSAppearance(named: .aqua)
        let window = SnapshotWindow(contentRect: NSRect(x: -4000, y: -4000, width: width, height: 4),
                                    styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        var rightmost: CGFloat = 0
        for _ in 0..<14 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            // Синій піксель — смужка; сіра доріжка й біле тло — ні.
            for x in stride(from: rep.pixelsWide - 1, through: 0, by: -1) {
                guard let c = rep.colorAt(x: x, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { continue }
                if c.blueComponent - c.redComponent > 0.3 {
                    rightmost = max(rightmost, CGFloat(x + 1) / CGFloat(rep.pixelsWide))
                    break
                }
            }
        }
        print(String(format: "Смужка без частки: правий край доходить до %.0f%% ширини", rightmost * 100))
        return rightmost > 0.9
    }

    /// Висота рядка джерела в усіх станах (перевірка, що рядок не «скаче» при вмиканні/вимиканні):
    /// `--render-popover <тека> rows`.
    static func measureSourceRows() {
        let menu: [MenuItemSpec] = [.action("Пристрій") {}]
        let cases: [(String, Bool, SourceStatus, Float?, [MenuItemSpec])] = [
            ("мікрофон, увімкнено, шкала", true, .device("MacBook Pro Microphone", picker: true), 0.5, menu),
            ("мікрофон, вимкнено", false, .device("MacBook Pro Microphone", picker: true), nil, menu),
            ("системний, увімкнено, шкала", true, .device("Весь звук Mac", picker: false), 0.5, []),
            ("системний, вимкнено", false, .device("Весь звук Mac", picker: false), nil, []),
            ("потрібен доступ", true, .needsAccess(help: "", action: {}), nil, []),
            ("потрібно перезапустити", true, .restartNeeded(help: ""), nil, []),
            ("немає звуку, шкала", true, .warning("Немає звуку", help: ""), 0, []),
            ("немає звуку > 30 с", true, .warningAction("Немає звуку", help: "", title: "Повторити", action: {}), nil, []),
        ]
        for (name, on, status, level, items) in cases {
            let row = SourceRow(icon: "mic", title: "Ваш голос", isOn: .constant(on), status: status, level: level,
                                switchLabel: "", deviceMenu: items)
                .frame(width: 300)
            let host = NSHostingView(rootView: row)
            print(String(format: "%5.1f pt  %@", host.fittingSize.height, name))
        }
    }

    /// Іконки Menu Bar у збільшенні (×6) на світлому і темному фоні: очікування, запис, запис + джерело мовчить,
    /// пауза, розшифровка, запис + розшифровка + джерело мовчить.
    static func renderMenuBar(to url: URL) -> Bool {
        func symbol(_ name: String, _ color: NSColor?) -> NSImage {
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)!
            guard let color else { image.isTemplate = true; return image }
            let colored = image.withSymbolConfiguration(.init(paletteColors: AppDelegate.palette(name, color)))!
            colored.isTemplate = false
            return colored
        }
        let icons: [NSImage] = [
            symbol("waveform", nil),
            symbol("circle.fill", .systemRed),
            AppDelegate.alertBadge(symbol("circle.fill", .systemRed)),
            symbol("pause.circle.fill", .systemOrange),
            AppDelegate.ringImage(symbol: "text.bubble", color: nil, fraction: 0.47, spinPhase: 0),
            AppDelegate.alertBadge(AppDelegate.ringImage(symbol: "circle.fill", color: .systemRed, fraction: 0.6,
                                                         spinPhase: 0)),
        ]
        let scale: CGFloat = 6, cell: CGFloat = 22 * scale
        let sheet = NSImage(size: NSSize(width: cell * CGFloat(icons.count), height: cell * 2))
        sheet.lockFocus()
        for (row, dark) in [false, true].enumerated() {
            (dark ? NSColor(white: 0.17, alpha: 1) : NSColor(white: 0.92, alpha: 1)).setFill()
            NSRect(x: 0, y: CGFloat(1 - row) * cell, width: sheet.size.width, height: cell).fill()
            for (index, icon) in icons.enumerated() {
                let size = NSSize(width: icon.size.width * scale, height: icon.size.height * scale)
                let rect = NSRect(x: CGFloat(index) * cell + (cell - size.width) / 2,
                                  y: CGFloat(1 - row) * cell + (cell - size.height) / 2,
                                  width: size.width, height: size.height)
                if icon.isTemplate {
                    let tinted = NSImage(size: icon.size, flipped: false) { r in
                        icon.draw(in: r)
                        (dark ? NSColor.white : NSColor.black).set()
                        r.fill(using: .sourceAtop)
                        return true
                    }
                    tinted.draw(in: rect)
                } else {
                    NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance { icon.draw(in: rect) }
                }
            }
        }
        sheet.unlockFocus()
        guard let tiff = sheet.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let data = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? data.write(to: url)) != nil
    }
}

/// Вікно, яке може стати ключовим без рамки: контроли малюються як в активному popover.
private final class SnapshotWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
