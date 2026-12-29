import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private var model: AppModel!
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var settingsController: SettingsWindowController?
    private var recordsController: RecordingsWindowController?
    /// Перетягування файлів на іконку в рядку меню (REDESIGN.md §9.3).
    private var dropTarget: StatusItemDropTarget?
    private var cancellables: Set<AnyCancellable> = []
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        model = AppModel()
        model.openSettingsHandler = { [weak self] _ in self?.presentSettings() }
        model.openRecordsHandler = { [weak self] audio in self?.presentRecords(selecting: audio) }
        Notifier.shared.onOpenRecord = { [weak self] audio in self?.presentRecords(selecting: audio) }
        buildMainMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover)
            button.imagePosition = .imageLeading
        }
        // Вікно кнопки з'являється після першого показу іконки — реєструємося на наступному кроці циклу.
        DispatchQueue.main.async { [weak self] in
            guard let self, let button = self.statusItem.button else { return }
            self.dropTarget = StatusItemDropTarget(button: button) { [weak self] urls in
                guard let self else { return 0 }
                let added = self.model.transcription.enqueueDropped(urls)
                if added > 0 { self.showPopover() }
                return added
            }
        }

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        let root = PopoverView(
            model: model, settings: model.settings,
            openSettings: { [weak self] tab in self?.model.openSettings(tab) },
            transcribeFile: { [weak self] in
                guard let self else { return }
                self.popover.performClose(nil)
                // Після вибору popover відкривається знову: новий рядок «У черзі» видно одразу (REDESIGN.md §3.5).
                if self.model.transcription.chooseFileAndTranscribe() { self.showPopover() }
            },
            quit: { NSApp.terminate(nil) })
        let host = NSHostingController(rootView: root)
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host

        model.objectWillChange
            .merge(with: model.settings.objectWillChange)
            .merge(with: model.ticker.objectWillChange)
            .merge(with: model.transcription.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.updateStatusItem() } }
            .store(in: &cancellables)
        updateStatusItem()
    }

    // MARK: - Menu Bar

    /// Таймер обертання кільця, поки прогрес невідомий (підготовка моделі).
    private var spinTimer: Timer?
    private var spinPhase: CGFloat = 0

    /// Поточний прогрес розшифровки або завантаження моделі; nil — нічого не відбувається.
    private var transcriptionStatus: TranscriptionModel.Status? {
        model.transcription.status ?? model.transcription.prepareStatus
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let progress = transcriptionStatus
        let symbol: String
        var color: NSColor?
        var title = ""
        switch model.state {
        case .idle:
            symbol = progress != nil ? "text.bubble" : "waveform"
        case .recording:
            symbol = "circle.fill"
            color = model.blink ? .systemRed : NSColor.systemRed.withAlphaComponent(0.4)
        case .paused:
            symbol = "pause.circle.fill"
            color = .systemOrange
        }
        if model.isActive, model.settings.showTimerInMenuBar {
            title = " " + AppModel.timeString(model.elapsedSeconds)
        } else if !model.isActive, let fraction = progress?.fraction, model.settings.showTranscriptPercent {
            title = " \(Int((fraction * 100).rounded()))%"
        }

        // Кільце крутиться лише тоді, коли відсотка немає.
        let spinning = progress != nil && progress?.fraction == nil
        if spinning, spinTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 12, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.spinPhase = (self.spinPhase + 0.06).truncatingRemainder(dividingBy: 1)
                    self.updateStatusItem()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            spinTimer = timer
        } else if !spinning, let timer = spinTimer {
            timer.invalidate()
            spinTimer = nil
        }

        let ring: String
        if let progress {
            ring = progress.fraction.map { "p\(Int(($0 * 100).rounded()))" } ?? "s\(Int(spinPhase * 100))"
        } else {
            ring = "-"
        }
        // «Запис · джерело мовчить» (REDESIGN.md §4): помаранчева крапка-бейдж поверх іконки запису.
        let alert = model.isActive && model.sourceAlert
        let key = "\(symbol)|\(color?.description ?? "")|\(ring)|\(alert)"
        if button.identifier?.rawValue != key {
            button.identifier = NSUserInterfaceItemIdentifier(key)
            var image: NSImage?
            if let progress {
                image = Self.ringImage(symbol: symbol, color: color, fraction: progress.fraction,
                                       spinPhase: spinPhase)
            } else {
                image = NSImage(systemSymbolName: symbol, accessibilityDescription: "MeetingRecorder")
                if let color {
                    image = image?.withSymbolConfiguration(.init(paletteColors: Self.palette(symbol, color)))
                    image?.isTemplate = false
                } else {
                    image?.isTemplate = true
                }
            }
            if alert, let base = image { image = Self.alertBadge(base) }
            button.image = image
        }
        if button.title != title {
            button.attributedTitle = NSAttributedString(string: title, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
            ])
        }

        var tooltip = "MeetingRecorder"
        if let progress {
            tooltip = "\(progress.text)\n\(progress.fileName)"
            if let subtitle = progress.subtitle { tooltip += "\n\(subtitle)" }
            if model.transcription.queued > 0 { tooltip += "\nУ черзі ще \(model.transcription.queued)" }
        }
        if button.toolTip != tooltip { button.toolTip = tooltip }
    }

    /// Іконка з кільцем прогресу: символ у центрі, тонка дуга навколо.
    /// Без кольору — шаблонне зображення, яке macOS сама підлаштовує під світлу й темну тему.
    /// Кольори шарів символу. У `pause.circle.fill` два шари: риски паузи — білі, коло — колір стану
    /// (одним кольором символ зафарбовувався в суцільне коло без рисок).
    static func palette(_ symbol: String, _ color: NSColor) -> [NSColor] {
        symbol.hasSuffix(".circle.fill") ? [.white, color] : [color]
    }

    /// Помаранчева крапка (r ≈ 2,7) у верхньому правому куті іконки: джерело мовчить > 15 с під час запису.
    static func alertBadge(_ base: NSImage) -> NSImage {
        let size = NSSize(width: max(base.size.width, 16), height: max(base.size.height, 16))
        let image = NSImage(size: size, flipped: false) { rect in
            base.draw(in: NSRect(x: (rect.width - base.size.width) / 2, y: (rect.height - base.size.height) / 2,
                                 width: base.size.width, height: base.size.height))
            let radius: CGFloat = 2.7
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.maxX - radius * 2, y: rect.maxY - radius * 2,
                                        width: radius * 2, height: radius * 2)).fill()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "MeetingRecorder — джерело не записується"
        return image
    }

    static func ringImage(symbol: String, color: NSColor?, fraction: Double?, spinPhase: CGFloat) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let inner = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(color.map { .init(pointSize: 8, weight: .semibold).applying(.init(paletteColors: palette(symbol, $0))) }
                ?? .init(pointSize: 8, weight: .semibold))
        let image = NSImage(size: size, flipped: false) { rect in
            let ink: NSColor = color == nil ? .black : .labelColor
            let center = NSPoint(x: rect.midX, y: rect.midY)
            let radius: CGFloat = 7.6
            let track = NSBezierPath()
            track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
            track.lineWidth = 1.4
            ink.withAlphaComponent(0.25).setStroke()
            track.stroke()

            let start: CGFloat
            let end: CGFloat
            if let fraction {
                start = 90
                end = 90 - 360 * CGFloat(max(0.02, min(1, fraction)))
            } else {
                start = 90 - 360 * spinPhase
                end = start - 100
            }
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: radius, startAngle: start, endAngle: end, clockwise: true)
            arc.lineWidth = 2
            arc.lineCapStyle = .round
            // дуга завжди кольору тексту: під час запису червоною лишається тільки крапка
            ink.setStroke()
            arc.stroke()

            if let inner {
                let innerSize = inner.size
                inner.draw(in: NSRect(x: center.x - innerSize.width / 2, y: center.y - innerSize.height / 2,
                                      width: innerSize.width, height: innerSize.height))
            }
            return true
        }
        image.isTemplate = color == nil
        image.accessibilityDescription = "MeetingRecorder — розшифровка"
        return image
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover(from: button)
        }
    }

    private func showPopover(from button: NSStatusBarButton? = nil) {
        guard let button = button ?? statusItem.button, !popover.isShown else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    /// Файли, кинуті на іконку в Dock або відкриті через «Відкрити в програмі» (REDESIGN.md §9.3).
    func application(_ application: NSApplication, open urls: [URL]) {
        let files = TranscriptionModel.acceptable(urls)
        guard !files.isEmpty else { return }
        if model.transcription.enqueueDropped(files) > 0 {
            presentRecords(selecting: files.first)
        }
    }

    func popoverWillShow(_ notification: Notification) {
        model.setPopoverVisible(true)
    }

    func popoverDidClose(_ notification: Notification) {
        model.setPopoverVisible(false)
    }

    // MARK: - Налаштування

    /// ⌘, і пункт меню: налаштування на останній відкритій вкладці.
    @objc private func showSettings() {
        model.openSettings(nil)
    }

    /// Вікно записів на записі `audio` (REDESIGN.md §9).
    private func presentRecords(selecting audio: URL?) {
        popover.performClose(nil)
        if recordsController == nil {
            recordsController = RecordingsWindowController(model: model)
        }
        recordsController?.show(selecting: audio)
    }

    /// Відкриває вікно налаштувань на вкладці `model.settingsTab` (REDESIGN.md §7).
    private func presentSettings() {
        popover.performClose(nil)
        if settingsController == nil {
            settingsController = SettingsWindowController(model: model)
        }
        settingsController?.show()
    }

    /// Мінімальне головне меню: без нього в полях вводу не працюють ⌘C/⌘V, а ⌘Q — у вікні налаштувань.
    private func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Налаштування…", action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Закрити MeetingRecorder", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Редагування")
        edit.addItem(withTitle: "Скасувати", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Повторити", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Вирізати", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Скопіювати", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Вставити", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Вибрати все", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Вікно")
        window.addItem(withTitle: "Закрити вікно", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.mainMenu = main
    }

    // MARK: - Завершення

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateNow }
        guard model.isActive else {
            guard model.transcription.isBusy else { return .terminateNow }
            popover.performClose(nil)
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Триває розшифровка"
            alert.informativeText = "Якщо закрити програму зараз, транскрипт не буде створено. Аудіозапис уже збережено."
            alert.addButton(withTitle: "Перервати й закрити")
            alert.addButton(withTitle: "Скасувати")
            return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
        }
        popover.performClose(nil)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Триває запис"
        alert.informativeText = "Зупинити запис, зберегти файл і закрити програму?"
        alert.addButton(withTitle: "Зупинити, зберегти й закрити")
        alert.addButton(withTitle: "Скасувати")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        terminating = true
        // без фонового перепакування: файл уже повністю валідний, а процес зараз завершиться
        model.stop(postProcess: false) {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
