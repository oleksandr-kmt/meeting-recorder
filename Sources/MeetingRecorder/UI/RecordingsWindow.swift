import AppKit
import SwiftUI

/// Вікно записів (REDESIGN.md §9): бічна панель зі списком (як у popover) + обраний запис.
/// Поки вікно відкрите, програма є в Dock і ⌘Tab; закрили — знову лише в рядку меню.
@MainActor
final class RecordingsWindowController: NSObject, NSWindowDelegate {
    /// Стан, спільний для вікна й того, хто його відкриває (вибір запису ззовні).
    final class State: ObservableObject {
        @Published var selected: UUID?
        /// «Перейменувати…» з бічної панелі: шапка запису відкриває поле назви.
        @Published var renameRequest: UUID?
    }

    static let autosaveName = "MeetingRecorderRecordsWindow"

    private let model: AppModel
    private let state = State()
    private var window: NSWindow?

    init(model: AppModel) {
        self.model = model
    }

    /// Показує вікно; `audio` — запис, який обрати (nil — лишити обраний або найновіший).
    func show(selecting audio: URL?) {
        let history = model.transcription.history
        if let audio, let entry = history.entry(for: audio) {
            state.selected = entry.id
        } else if state.selected == nil || !history.entries.contains(where: { $0.id == state.selected }) {
            state.selected = history.ordered.first?.id
        }
        let window = self.window ?? makeWindow()
        self.window = window
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let root = RecordingsWindowView(model: model, transcription: model.transcription,
                                        history: model.transcription.history, state: state)
        let host = NSHostingController(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.contentViewController = host
        window.title = "Записи"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 900, height: 600)
        window.delegate = self
        window.setContentSize(NSSize(width: 1100, height: 720))
        window.center()
        window.setFrameAutosaveName(Self.autosaveName)
        return window
    }

    func windowWillClose(_ notification: Notification) {
        // Без вікна програма живе лише в рядку меню (LSUIElement).
        DispatchQueue.main.async { NSApp.setActivationPolicy(.accessory) }
    }
}

/// Розмітка вікна: бічна панель + деталі. Порожня історія — окремий порожній стан на все вікно.
struct RecordingsWindowView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var transcription: TranscriptionModel
    @ObservedObject var history: RecordingHistory
    @ObservedObject var state: RecordingsWindowController.State
    @State private var filter = ""
    /// Перетягування файлів на вікно (REDESIGN.md §9.3).
    @State private var dropTargeted = false
    @State private var dropCount = 0
    @FocusState private var searchFocused: Bool

    var body: some View {
        HStack(spacing: 0) {
            // Бічна панель заходить під заголовок вікна (кнопки вікна над пошуком), а деталі — ні:
            // зона заголовка перехоплює наведення, і там не працювали б підказки й ховер кнопок дій.
            sidebar
                .frame(width: 272)
                .ignoresSafeArea(.container, edges: .top)
            Divider()
                .ignoresSafeArea(.container, edges: .top)
            Group {
                if history.entries.isEmpty {
                    RecordingsEmptyState(model: model)
                } else if let entry = history.entries.first(where: { $0.id == state.selected }) {
                    RecordingDetail(entry: entry, transcription: transcription, history: history, state: state,
                                    openSettings: { model.openSettings($0) })
                        .id(entry.id)
                } else {
                    Text("Оберіть запис ліворуч")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
        }
        .frame(minWidth: 900, minHeight: 600)
        .overlay {
            if dropTargeted {
                FileDropOverlay(count: dropCount, model: transcription.activeModel)
                    .transition(.opacity)
            }
        }
        .onDrop(of: [.fileURL], delegate: FileDropDelegate(targeted: $dropTargeted, count: $dropCount) { urls in
            transcription.enqueueDropped(urls)
        })
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            // Місце під кнопки вікна (вікно без заголовка).
            Color.clear.frame(height: 52)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField("Пошук", text: $filter)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($searchFocused)
                    .onExitCommand { filter = ""; searchFocused = false }
                    .help("Пошук за назвою або датою  ⌘F")
                if !filter.isEmpty {
                    Button { filter = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Очистити пошук")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.07)))
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            .background(
                // ⌘F — до пошуку.
                Button("") { searchFocused = true }
                    .keyboardShortcut("f", modifiers: .command)
                    .opacity(0)
                    .accessibilityHidden(true))
            RecentRecordingsSection(
                history: history, transcription: transcription, settings: model.settings,
                openSettings: { model.openSettings($0) },
                selection: $state.selected, filter: filter,
                onRename: { entry in
                    state.selected = entry.id
                    state.renameRequest = entry.id
                })
            Divider()
            Button {
                model.transcription.chooseFileAndTranscribe()
            } label: {
                Label("Транскрибувати файл…", systemImage: "text.bubble")
                    .font(.system(size: 13))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.link)
            .help("Обрати аудіо або відео для розшифровки. Файли можна й просто перетягнути у вікно")
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .background(SidebarMaterial())
    }
}

/// Системне тло бічної панелі (як у Finder / Notes).
private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Обраний запис. Етап 7а: шапка, панель дій, текст транскрипту (абзаци зі спікерами й плеєр — 7б, 7в).
struct RecordingDetail: View {
    let entry: HistoryEntry
    @ObservedObject var transcription: TranscriptionModel
    @ObservedObject var history: RecordingHistory
    @ObservedObject var state: RecordingsWindowController.State
    var openSettings: (SettingsTab?) -> Void
    @State private var copied = false
    /// Редагування назви в шапці (REDESIGN.md §9.1): ✓ / Enter — зберегти, ✕ / Esc — скасувати.
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @FocusState private var titleFocused: Bool
    /// Розібраний .md; перечитується, коли змінюється шлях (перейменування, повторна розшифровка).
    @State private var document: TranscriptDocument?
    @State private var documentPath: String?
    @StateObject private var player = RecordingPlayer()
    @State private var editingSpeaker: String?
    /// Стрілки ← → перемотують (поза полями вводу).
    @State private var keyMonitor: Any?

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    // Окремої шапки немає (29.12); кнопки дій закріплено поверх тексту вгорі праворуч —
                    // місце під них праворуч від назви лишаємо вільним.
                    titleView
                        .padding(.trailing, editingTitle ? 0 : 120)
                    Text(Self.meta(entry, speakers: document?.speakers(duration: entry.duration).count ?? 0))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(.top, 6)
                    if entry.hasTranscript, let doc = document, !doc.blocks.isEmpty {
                        TranscriptBody(document: doc, duration: entry.duration,
                                       current: currentParagraph,
                                       onTap: { player.seek(to: $0.time, play: true, reveal: false) },
                                       renameSpeaker: renamable ? { old, new in renameSpeaker(old, new) } : nil,
                                       editingSpeaker: $editingSpeaker)
                    } else if entry.hasTranscript, let text = entry.transcriptURL.flatMap(TranscriptText.plain(contentsOf:)) {
                        // .txt / .srt або транскрипт без таймкодів — простим текстом.
                        Text(text.isEmpty ? "Мовлення не розпізнано." : text)
                            .font(.system(size: 15))
                            .lineSpacing(5)
                            .foregroundStyle(text.isEmpty ? .secondary : .primary)
                            .textSelection(.enabled)
                            .padding(.top, 24)
                    } else {
                        statePanel.padding(.top, 28)
                    }
                }
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 40)
                .padding(.top, 14)
                .padding(.bottom, 24)
            }
            // Текст іде за звуком (REDESIGN.md §9.1): під час відтворення — до кожного нового абзацу,
            // після переходу смугою — одразу до потрібного місця.
            .onChange(of: currentParagraph) { _, id in
                if player.isPlaying { reveal(id, proxy: proxy) }
            }
            .onChange(of: player.seekCount) { _, _ in reveal(currentParagraph, proxy: proxy) }
            // Дії завжди видно: закріплені вгорі праворуч, на напівпрозорому тлі поверх тексту.
            .overlay(alignment: .topTrailing) {
                if !editingTitle {
                    actions
                        .padding(3)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.regularMaterial))
                        .padding(.top, 10)
                        .padding(.trailing, 16)
                }
            }
            }
            Divider()
            PlayerBar(player: player,
                      segments: SpeakerLane.segments(document, duration: max(player.duration, entry.duration)),
                      fallbackDuration: entry.duration,
                      spaceEnabled: !editingTitle && editingSpeaker == nil)
        }
        .onAppear {
            loadDocument()
            player.load(entry.audioURL)
            installArrowKeys()
        }
        .onDisappear {
            player.stop()
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
        .onChange(of: entry.transcriptPath) { _, _ in loadDocument() }
        .onChange(of: entry.status) { _, _ in loadDocument() }
        .onChange(of: entry.audioPath) { _, _ in
            // Перейменування переносить файл — відкриваємо його знову на тій самій позиції.
            let at = player.time
            player.load(entry.audioURL)
            if at > 0 { player.seek(to: at) }
        }
    }

    /// ← / → — 5 с назад / вперед, з ⇧ — 15 с. Лише у вікні записів і не тоді, коли курсор у полі вводу
    /// (пошук, назва, ім'я спікера): там стрілки рухають курсор.
    private func installArrowKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [player] event in
            guard event.window?.frameAutosaveName == RecordingsWindowController.autosaveName,
                  event.keyCode == 123 || event.keyCode == 124 else { return event }
            if let editor = event.window?.firstResponder as? NSTextView, editor.isEditable { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags.subtracting([.shift, .numericPad, .function]).isEmpty else { return event }
            let step: Double = flags.contains(.shift) ? 15 : 5
            player.skip(event.keyCode == 123 ? -step : step)
            return nil
        }
    }

    /// Абзац, що звучить зараз (nil — ще нічого не відтворювали).
    private var currentParagraph: Int? {
        guard player.started, let document else { return nil }
        return Self.current(in: document, at: player.time)
    }

    /// Прокрутити до абзацу: верхня третина видимої області — там зручно читати далі.
    private func reveal(_ id: Int?, proxy: ScrollViewProxy) {
        guard let id else { return }
        withAnimation(.easeInOut(duration: 0.35)) {
            proxy.scrollTo(id, anchor: UnitPoint(x: 0.5, y: 0.3))
        }
    }

    /// Абзац, що звучить на позиції `time` (останній, що почався не пізніше).
    static func current(in document: TranscriptDocument, at time: Double) -> Int? {
        document.paragraphs.last { $0.time <= time + 0.05 }?.id
    }

    private func loadDocument() {
        guard entry.hasTranscript, let url = entry.transcriptURL else {
            document = nil
            documentPath = nil
            return
        }
        // Повторна розшифровка пише той самий шлях — перечитуємо й тоді, коли змінився статус.
        documentPath = url.path
        document = TranscriptDocument.load(url)
    }

    // MARK: Панель угорі

    /// Дії із записом: копіювати, показати у Finder, «⋯» (те саме меню, що в рядку запису).
    private var actions: some View {
        HStack(spacing: 4) {
            if entry.hasTranscript {
                // Без ⌘C: у вікні ⌘C копіює виділений фрагмент тексту або назву, що редагується.
                toolButton(copied ? "checkmark" : "doc.on.doc", help: "Копіювати весь текст", action: copy)
            }
            toolButton("folder", help: "Показати у Finder", action: reveal)
            NativeMenuButton(items: { menu }, help: "Ще: перейменувати, розшифрувати знову, видалити…") {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .hoverBackground(cornerRadius: 7)
        }
    }

    private func toolButton(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundStyle(copied && icon == "checkmark" ? Color.green : Color.secondary)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverBackground(cornerRadius: 7)
        .help(help)
        .accessibilityLabel(help)
    }

    /// Те саме меню, що в рядку запису (REDESIGN.md §3.3).
    private var menu: [MenuItemSpec] {
        RecordMenu.items(entry, transcription: transcription, handlers: .init(
            copy: { _ in copy() },
            rename: { _ in beginTitleEdit() },
            delete: { history.trashWithUndo($0) },
            openSettings: openSettings))
    }

    // MARK: Назва

    private var renamable: Bool { entry.status != .transcribing && entry.status != .queued }

    @ViewBuilder
    private var titleView: some View {
        let title = entry.title ?? RecentRecordingsSection.title(entry.date)
        if editingTitle {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    TextField("Назва запису", text: $titleDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 24, weight: .bold))
                        .focused($titleFocused)
                        .onSubmit(commitTitle)
                        .onExitCommand(perform: cancelTitle)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 2))
                        .padding(.horizontal, -6)
                    Button(action: commitTitle) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.accentColor))
                    }
                    .buttonStyle(.plain)
                    .help("Зберегти  ↩")
                    .accessibilityLabel("Зберегти назву")
                    Button(action: cancelTitle) {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.2)))
                    }
                    .buttonStyle(.plain)
                    .help("Скасувати  Esc")
                    .accessibilityLabel("Скасувати")
                }
                Text("Тека: \(RecordingFiles.baseName(date: entry.date, title: titleDraft))/")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        } else {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 24, weight: .bold))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .hoverBackground(cornerRadius: 6, hover: 0.06, enabled: renamable)
            .padding(.horizontal, -6)
            .contentShape(Rectangle())
            .onTapGesture { beginTitleEdit() }
            .help(renamable ? "Клікніть, щоб перейменувати" : "Перейменувати можна після розшифровки")
            .accessibilityAddTraits(.isButton)
            .onAppear(perform: handleRenameRequest)
            .onChange(of: state.renameRequest) { _, _ in handleRenameRequest() }
        }
    }

    private func renameSpeaker(_ old: String, _ new: String) {
        do {
            try history.renameSpeaker(entry, from: old, to: new)
            loadDocument()
        } catch {
            NSSound.beep()
        }
    }

    private func handleRenameRequest() {
        guard state.renameRequest == entry.id else { return }
        state.renameRequest = nil
        beginTitleEdit()
    }

    private func beginTitleEdit() {
        guard renamable else { NSSound.beep(); return }
        titleDraft = entry.title ?? ""
        editingTitle = true
        DispatchQueue.main.async { titleFocused = true }
    }

    private func commitTitle() {
        guard editingTitle else { return }
        editingTitle = false
        guard RecordingFiles.sanitize(titleDraft) != (entry.title ?? "") else { return }
        do {
            try history.rename(entry, title: titleDraft)
        } catch {
            NSSound.beep()
        }
    }

    private func cancelTitle() {
        editingTitle = false
    }

    // MARK: Без транскрипту

    @ViewBuilder
    private var statePanel: some View {
        let (title, text, action, run) = stateInfo
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 15, weight: .semibold))
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let action {
                Button(action, action: run)
                    .controlSize(.large)
                    .padding(.top, 2)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
    }

    private var stateInfo: (String, String, String?, () -> Void) {
        let audio = entry.audioURL
        switch entry.status {
        case .transcribing:
            let percent = transcription.currentURL == audio
                ? transcription.status?.fraction.map { RecentRecordingsSection.percent($0) } : nil
            return ("Розшифровується" + (percent.map { " · \($0)" } ?? ""),
                    "Транскрипт з'явиться тут, щойно буде готовий. Аудіо можна слухати вже зараз.",
                    "Скасувати розшифровку", { transcription.cancel(audio) })
        case .queued:
            return ("У черзі на розшифровку", "Почнеться після поточного запису.",
                    "Прибрати з черги", { transcription.cancel(audio) })
        case .failed:
            return ("Не вдалося розшифрувати", "\(entry.errorText ?? "Невідома помилка"). Аудіо збережено.",
                    "Повторити", { transcription.enqueue(audio) })
        default:
            return ("Лише аудіо", "Транскрипту ще немає.", "Розшифрувати", { transcription.enqueue(audio) })
        }
    }

    // MARK: Дії та тексти

    private func copy() {
        guard let url = entry.transcriptURL, let text = TranscriptText.plain(contentsOf: url) else {
            NSSound.beep()
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }

    private func reveal() {
        let target = FileManager.default.fileExists(atPath: entry.audioPath) ? entry.audioURL : entry.transcriptURL
        if let target { NSWorkspace.shared.activateFileViewerSelecting([target]) }
    }

    /// «29 грудня 2026, 10:03 · 1:59:14 · large-v3 · 1 пауза · ≈ 2 % не розпізнано»
    static func meta(_ entry: HistoryEntry, speakers: Int = 0) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "uk_UA")
        formatter.dateFormat = "d MMMM yyyy, HH:mm"
        var parts = [formatter.string(from: entry.date), RecentRecordingsSection.duration(entry.duration)]
        if entry.hasTranscript, let model = entry.model { parts.append(model) }
        if speakers > 1 {
            parts.append("\(speakers) \(RecentRecordingsSection.plural(speakers, "спікер", "спікери", "спікерів"))")
        }
        if let pauses = entry.pauses, !pauses.isEmpty {
            parts.append("\(pauses.count) \(RecentRecordingsSection.plural(pauses.count, "пауза", "паузи", "пауз"))")
        }
        if entry.status == .incomplete {
            parts.append("≈ \(RecentRecordingsSection.percent(entry.unrecognizedFraction, minimumOne: true)) не розпізнано")
        }
        return parts.joined(separator: " · ")
    }
}

/// Порожня бібліотека (REDESIGN.md §9.1).
struct RecordingsEmptyState: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "waveform")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tertiary)
            Text("Тут з'являться ваші зустрічі")
                .font(.system(size: 20, weight: .semibold))
            Text("Почніть запис з рядка меню — після зупинки запис розшифрується й відкриється тут разом зі спікерами.")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            HStack(spacing: 10) {
                Button {
                    model.toggleRecording()
                } label: {
                    Label("Почати запис", systemImage: "record.circle")
                }
                .controlSize(.large)
                .tint(.red)
                .buttonStyle(.borderedProminent)
                Button("Транскрибувати файл…") { model.transcription.chooseFileAndTranscribe() }
                    .controlSize(.large)
            }
            .padding(.top, 4)
            HStack(spacing: 4) {
                Text("Файли зберігаються в \((model.settings.outputFolder as NSString).abbreviatingWithTildeInPath) ·")
                Button("Змінити теку…") { model.openSettings(.files) }
                    .buttonStyle(.link)
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .padding(.top, 6)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Кольори спікерів у межах запису (REDESIGN.md §9.1): сталий порядок, той самий колір — на смузі плеєра (7в).
enum SpeakerPalette {
    static let colors: [Color] = [
        Color(red: 0.18, green: 0.44, blue: 0.87),   // синій
        Color(red: 0.78, green: 0.38, blue: 0.10),   // помаранчевий
        Color(red: 0.07, green: 0.54, blue: 0.48),   // бірюзовий
        Color(red: 0.48, green: 0.31, blue: 0.84),   // фіолетовий
        Color(red: 0.76, green: 0.24, blue: 0.47),   // малиновий
        Color(red: 0.36, green: 0.52, blue: 0.13),   // оливковий
    ]

    static func color(_ index: Int) -> Color { colors[index % colors.count] }
}

/// Транскрипт у вікні: мітки спікерів із часткою, абзаци «час · хто · текст», паузи роздільником.
struct TranscriptBody: View {
    let document: TranscriptDocument
    let duration: Double
    /// Абзац, що звучить зараз (підсвічується).
    var current: Int? = nil
    /// Клік по абзацу — плеєр переходить на його початок.
    var onTap: ((TranscriptDocument.Paragraph) -> Void)? = nil
    /// Перейменувати спікера (стара мітка → нове ім'я); nil — недоступно (розшифровується).
    var renameSpeaker: ((String, String) -> Void)? = nil
    @State private var hovered: Int?
    /// Спікер, ім'я якого редагується (REDESIGN.md §9.1): ✓ / Enter — зберегти, ✕ / Esc — скасувати.
    /// Стан у вікні: поки поле відкрите, пробіл не керує плеєром.
    @Binding var editingSpeaker: String?
    @State private var speakerDraft = ""
    @FocusState private var speakerFocused: Bool

    var body: some View {
        let speakers = document.speakers(duration: duration)
        let colorOf = Dictionary(uniqueKeysWithValues: speakers.map { ($0.name, SpeakerPalette.color($0.index)) })
        VStack(alignment: .leading, spacing: 0) {
            if speakers.count > 1 {
                speakerChips(speakers)
                    .padding(.top, 18)
            }
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(document.blocks) { block in
                    Group {
                        switch block {
                        case let .paragraph(p):
                            paragraph(p, color: p.speaker.flatMap { colorOf[$0] } ?? .secondary)
                        case let .pause(_, label):
                            pause(label)
                        }
                    }
                    .id(block.id)
                }
            }
            .padding(.top, 20)
        }
    }

    private func speakerChips(_ speakers: [TranscriptDocument.SpeakerShare]) -> some View {
        HStack(spacing: 8) {
            Text("Спікери")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            ForEach(speakers) { speaker in
                if editingSpeaker == speaker.name {
                    speakerEditor(speaker)
                } else {
                    speakerChip(speaker)
                }
            }
        }
    }

    private func speakerChip(_ speaker: TranscriptDocument.SpeakerShare) -> some View {
        Button {
            guard renameSpeaker != nil else { return }
            speakerDraft = speaker.name
            editingSpeaker = speaker.name
            DispatchQueue.main.async { speakerFocused = true }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(SpeakerPalette.color(speaker.index)).frame(width: 8, height: 8)
                Text(speaker.name).font(.system(size: 13))
                Text(RecentRecordingsSection.percent(speaker.share))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .hoverBackground(cornerRadius: 14, idle: 0.06, hover: 0.13, enabled: renameSpeaker != nil)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(renameSpeaker == nil
              ? "\(speaker.name) — \(RecentRecordingsSection.percent(speaker.share)) розмови. Перейменувати можна після розшифровки"
              : "\(speaker.name) — \(RecentRecordingsSection.percent(speaker.share)) розмови. Клікніть, щоб дати ім'я в усьому транскрипті")
    }

    private func speakerEditor(_ speaker: TranscriptDocument.SpeakerShare) -> some View {
        HStack(spacing: 6) {
            Circle().fill(SpeakerPalette.color(speaker.index)).frame(width: 8, height: 8)
            TextField("Ім'я", text: $speakerDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .frame(width: 130)
                .focused($speakerFocused)
                .onSubmit { commitSpeaker(speaker.name) }
                .onExitCommand { editingSpeaker = nil }
            // ✓ / ✕ — як у полі назви запису.
            Button { commitSpeaker(speaker.name) } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(Color.accentColor))
            }
            .buttonStyle(.plain)
            .pointingCursor()
            .help("Зберегти  ↩")
            .accessibilityLabel("Зберегти ім'я")
            Button { editingSpeaker = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(Circle().strokeBorder(Color.primary.opacity(0.2)))
            }
            .buttonStyle(.plain)
            .pointingCursor()
            .help("Скасувати  Esc")
            .accessibilityLabel("Скасувати")
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: 1.5))
    }

    private func commitSpeaker(_ old: String) {
        let name = speakerDraft
        editingSpeaker = nil
        guard !TranscriptText.speakerName(name).isEmpty else { return }
        renameSpeaker?(old, name)
    }

    private func paragraph(_ p: TranscriptDocument.Paragraph, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(TranscriptFormatter.timecode(p.time))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                if let speaker = p.speaker {
                    Text(speaker)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(color)
                }
                Text(p.text)
                    .font(.system(size: 15))
                    .italic(p.isUnrecognized)
                    .foregroundStyle(p.isUnrecognized ? .secondary : .primary)
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(current == p.id ? Color.accentColor.opacity(0.12)
                      : hovered == p.id ? Color.primary.opacity(0.04) : .clear)
                .padding(.horizontal, -12))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = p.id } else if hovered == p.id { hovered = nil }
        }
        .onTapGesture { onTap?(p) }
        .help(onTap == nil ? "" : "Відтворити з \(TranscriptFormatter.timecode(p.time))")
    }

    private func pause(_ label: String) -> some View {
        HStack(spacing: 12) {
            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1)
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize()
            Rectangle().fill(Color.primary.opacity(0.12)).frame(height: 1)
        }
        .padding(.vertical, 14)
    }
}

// MARK: - Перетягування файлів (REDESIGN.md §9.3)

/// Приймає файли, що перетягують на вікно: рахує їх під час наведення, після відпускання — у чергу.
struct FileDropDelegate: DropDelegate {
    @Binding var targeted: Bool
    @Binding var count: Int
    var onDrop: ([URL]) -> Void

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL]) }

    func dropEntered(info: DropInfo) {
        count = info.itemProviders(for: [.fileURL]).count
        withAnimation(.easeOut(duration: 0.12)) { targeted = true }
    }

    func dropExited(info: DropInfo) {
        withAnimation(.easeOut(duration: 0.12)) { targeted = false }
    }

    func performDrop(info: DropInfo) -> Bool {
        targeted = false
        let providers = info.itemProviders(for: [.fileURL])
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { onDrop(urls) }
        return true
    }
}

/// Підсвітка вікна під час перетягування: синій відтінок, пунктирна рамка, картка по центру.
struct FileDropOverlay: View {
    let count: Int
    let model: TranscriptModel?

    var body: some View {
        ZStack {
            Color.accentColor.opacity(0.10)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                .padding(14)
            VStack(spacing: 10) {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 36, weight: .regular))
                    .foregroundStyle(Color.accentColor)
                Text("Відпустіть, щоб розшифрувати")
                    .font(.system(size: 20, weight: .bold))
                Text(detail)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text("M4A · WAV · MP3 · AIFF · MOV · MP4 — можна кілька одразу")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 28)
            .frame(width: 420)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
                .shadow(color: .black.opacity(0.16), radius: 18, y: 8))
        }
        .allowsHitTesting(false)
    }

    private var detail: String {
        let files = count > 0
            ? "\(count) \(RecentRecordingsSection.plural(count, "файл стане", "файли стануть", "файлів стануть"))"
            : "Файли стануть"
        guard let model else { return "Спершу оберіть модель розшифровки — відкриються налаштування." }
        return "\(files) у чергу на розшифровку моделлю \(model.shortName) і з'являться у списку ліворуч."
    }
}
