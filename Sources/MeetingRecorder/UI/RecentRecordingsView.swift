import AppKit
import SwiftUI

/// «Останні записи»: до 5 рядків видно, решта — прокруткою; розшифровка живе в рядку свого запису
/// (REDESIGN.md §3, §3.5).
struct RecentRecordingsSection: View {
    @ObservedObject var history: RecordingHistory
    @ObservedObject var transcription: TranscriptionModel
    @ObservedObject var settings: AppSettings
    var openSettings: (SettingsTab?) -> Void
    /// Відкрити вікно записів на записі (nil — без вибору). Клік по рядку в popover веде туди (REDESIGN.md §9.2).
    var openRecords: ((URL?) -> Void)? = nil
    /// Бічна панель вікна записів: обраний запис. nil — режим popover.
    var selection: Binding<UUID?>? = nil
    /// Пошук у бічній панелі (за назвою й датою).
    var filter: String = ""
    /// Вікно записів: «Перейменувати…» редагує назву в шапці запису, а не в рядку.
    var onRename: ((HistoryEntry) -> Void)? = nil

    private var deleted: [RecordingHistory.Deleted] { history.recentlyDeleted }

    private var isSidebar: Bool { selection != nil }

    @State private var hovered: UUID?
    @State private var copied: UUID?
    /// Рядок, назва якого зараз редагується.
    @State private var editing: UUID?
    @State private var draft = ""
    @FocusState private var titleFocused: Bool
    /// Щойно видалені записи: на їхньому місці ~8 с «Запис видалено · Скасувати».
    /// Виміряні висоти рядків — щоб висота списку дорівнювала рівно 5 рядкам.
    @State private var rowHeights: [UUID: CGFloat] = [:]

    private static let visibleRows = 5
    /// Лише для знімків інтерфейсу: показати перший рядок «під курсором».
    static var previewHoverFirst = false

    private enum Item: Identifiable {
        case entry(HistoryEntry)
        case deleted(RecordingHistory.Deleted)
        var id: UUID {
            switch self {
            case let .entry(entry): return entry.id
            case let .deleted(item): return item.id
            }
        }
    }

    /// Рядки списку: історія + заглушки щойно видалених на тому місці, де вони стояли (за датою).
    private var items: [Item] {
        var result = history.ordered.map(Item.entry)
        for item in deleted {
            let index = result.firstIndex {
                guard case let .entry(entry) = $0 else { return false }
                return entry.status != .transcribing && entry.status != .queued && entry.date < item.entry.date
            } ?? result.count
            result.insert(.deleted(item), at: index)
        }
        return result
    }

    var body: some View {
        if isSidebar {
            sidebarBody
        } else {
            popoverBody
        }
    }

    // MARK: Бічна панель вікна записів

    struct DateGroup: Identifiable {
        var label: String
        var items: [HistoryEntry]
        var id: String { label }
    }

    /// «Сьогодні», «Вчора», «Цей тиждень», далі місяці («Грудень», «Листопад 2025»).
    static func groups(_ entries: [HistoryEntry], now: Date = Date()) -> [DateGroup] {
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "uk_UA")
        func label(_ date: Date) -> String {
            if calendar.isDate(date, inSameDayAs: now) { return "Сьогодні" }
            if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
               calendar.isDate(date, inSameDayAs: yesterday) { return "Вчора" }
            if let week = calendar.date(byAdding: .day, value: -7, to: now), date > week { return "Цей тиждень" }
            formatter.dateFormat = calendar.isDate(date, equalTo: now, toGranularity: .year) ? "LLLL" : "LLLL yyyy"
            return formatter.string(from: date).capitalizedFirst
        }
        var result: [DateGroup] = []
        for entry in entries.sorted(by: { $0.date > $1.date }) {
            let name = label(entry.date)
            if result.last?.label == name {
                result[result.count - 1].items.append(entry)
            } else {
                result.append(DateGroup(label: name, items: [entry]))
            }
        }
        return result
    }

    private var sidebarBody: some View {
        let query = filter.trimmingCharacters(in: .whitespaces).lowercased()
        let visible = history.entries.filter { entry in
            query.isEmpty || (entry.title ?? "").lowercased().contains(query)
                || Self.title(entry.date).lowercased().contains(query)
        }
        return ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(Self.groups(visible)) { group in
                    Text(group.label.uppercased())
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.top, 12)
                        .padding(.bottom, 4)
                    ForEach(group.items) { entry in
                        row(entry)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                ForEach(deleted) { gone in deletedRow(gone) }
                if visible.isEmpty && !query.isEmpty {
                    Text("Нічого не знайдено")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(14)
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 12)
        }
    }

    // MARK: Popover

    private var popoverBody: some View {
        let rows = items
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionHeader("Записи")
                Spacer()
                if !rows.isEmpty, let openRecords {
                    IconButton(systemImage: "arrow.up.right", help: "Відкрити у вікні") { openRecords(nil) }
                        .frame(width: 24, height: 24)
                }
            }
            if rows.isEmpty {
                emptyState
            } else {
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { Divider().padding(.leading, 42) }
                            Group {
                                switch item {
                                case let .entry(entry): row(entry)
                                case let .deleted(gone): deletedRow(gone)
                                }
                            }
                            .background(GeometryReader { geo in
                                Color.clear.preference(key: RowHeightKey.self, value: [item.id: geo.size.height])
                            })
                        }
                    }
                }
                .scrollIndicators(rows.count > Self.visibleRows ? .automatic : .never)
                .frame(height: listHeight(rows))
                .onPreferenceChange(RowHeightKey.self) { rowHeights = $0 }
                // підсвітка рядка не виходить за заокруглені кути картки
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .card()
            }
        }
        .background(copyShortcut)
        .onAppear {
            if Self.previewHoverFirst { hovered = history.ordered.first?.id }
        }
        .onDisappear {
            // Popover закрито: скасувати видалення вже не можна, недописану назву зберігаємо.
            history.clearRecentlyDeleted()
            if editing != nil { commitRename() }
        }
    }

    /// Висота списку = перші 5 рядків (з розділювачами); до вимірювання — оцінка.
    private func listHeight(_ rows: [Item]) -> CGFloat {
        let shown = rows.prefix(Self.visibleRows)
        let heights = shown.map { rowHeights[$0.id] ?? 50 }
        return heights.reduce(0, +) + CGFloat(max(0, shown.count - 1)) * 1
    }

    private struct RowHeightKey: PreferenceKey {
        static let defaultValue: [UUID: CGFloat] = [:]
        static func reduce(value: inout [UUID: CGFloat], nextValue: () -> [UUID: CGFloat]) {
            value.merge(nextValue()) { $1 }
        }
    }

    // MARK: Щойно видалений запис

    private func deletedRow(_ gone: RecordingHistory.Deleted) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "trash")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 20)
            Text("Запис видалено")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button("Скасувати") { undoDelete(gone) }
                .buttonStyle(.link)
                .font(.system(size: 12))
        }
        .padding(.vertical, 8)
        .padding(.leading, 12)
        .padding(.trailing, 12)
        .frame(minHeight: 50)
        .help("Файли в Кошику — «Скасувати» поверне їх на місце")
    }

    // MARK: Порожній стан

    private var emptyState: some View {
        VStack(spacing: 6) {
            Text("Тут з'являться ваші записи й транскрипти.\nФайли зберігаються в\n\((settings.outputFolder as NSString).abbreviatingWithTildeInPath)")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Змінити теку…") { openSettings(.files) }
                .buttonStyle(.link)
                .font(.system(size: 12))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .padding(.horizontal, 12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.18), style: StrokeStyle(lineWidth: 0.5, dash: [3, 3])))
    }

    // MARK: Рядок

    private func row(_ entry: HistoryEntry) -> some View {
        let isHovered = hovered == entry.id
        let progress = entry.status == .transcribing && transcription.currentURL == entry.audioURL
            ? transcription.status : nil
        return HStack(spacing: 10) {
            Image(systemName: entry.hasTranscript ? "doc.text" : "waveform")
                .font(.system(size: 14))
                .foregroundStyle(entry.hasTranscript ? Color.primary.opacity(0.75) : Color.secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                if editing == entry.id {
                    TextField("Назва запису", text: $draft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, weight: .medium))
                        .focused($titleFocused)
                        .onSubmit { commitRename() }
                        .onExitCommand { cancelRename() }
                        .onChange(of: titleFocused) { _, focused in
                            if !focused, editing == entry.id { commitRename() }
                        }
                } else {
                    Text(entry.title ?? Self.title(entry.date))
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                subtitle(entry, progress: progress)
                if entry.status == .transcribing {
                    ThinProgress(fraction: progress?.fraction)
                        .frame(height: 3)
                        .padding(.top, 3)
                }
            }
            .help(help(entry, progress: progress))
            Spacer(minLength: 4)
            // Popover: місце під кнопки зарезервоване, при наведенні текст не стрибає.
            // Бічна панель вікна вужча за текст — там кнопки займають місце лише при наведенні.
            HStack(spacing: 4) {
                quickAction(entry)
                NativeMenuButton(items: { menu(entry) }, help: "Ще") {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Дії із записом")
            }
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
            .frame(width: isSidebar && !isHovered ? 0 : nil)
            .clipped()
        }
        .padding(.vertical, 8)
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .background(rowBackground(entry, hovered: isHovered))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = entry.id } else if hovered == entry.id { hovered = nil }
        }
        .onTapGesture {
            guard editing != entry.id else { return }
            if let selection {
                selection.wrappedValue = entry.id
            } else if let openRecords {
                openRecords(entry.audioURL)
            } else {
                open(entry)
            }
        }
        .contextMenu { NativeMenu.swiftUI(menu(entry)) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private func rowBackground(_ entry: HistoryEntry, hovered: Bool) -> Color {
        // Обраний рядок у вікні — сірим, не синім: ⚠ і % лишаються читабельними (REDESIGN.md §9.1).
        if selection?.wrappedValue == entry.id { return Color.primary.opacity(0.11) }
        if entry.status == .transcribing { return Color.accentColor.opacity(isSidebar ? 0.08 : 0.06) }
        return hovered ? Color.primary.opacity(0.04) : .clear
    }

    /// Другий рядок: тривалість завжди + через «·» коротке значення стану. Слова — лише в підказці.
    @ViewBuilder
    private func subtitle(_ entry: HistoryEntry, progress: TranscriptionModel.Status?) -> some View {
        // Із назвою дата переходить у другий рядок перед тривалістю (REDESIGN.md §3.5).
        let duration = entry.title == nil
            ? Text(Self.duration(entry.duration))
            : Text("\(Self.title(entry.date)) · \(Self.duration(entry.duration))")
        let dot = Text(" · ")
        Group {
            switch entry.status {
            case .audioOnly, .ready:
                duration
            case .queued:
                duration + dot + Text(Image(systemName: "clock"))
            case .transcribing:
                (duration + dot + Text(progress?.fraction.map { Self.percent($0) } ?? "…"))
                    .foregroundColor(.accentColor)
            case .incomplete:
                duration + dot
                    + Text(Image(systemName: "exclamationmark.triangle")).foregroundColor(.orange)
                    + Text(" " + Self.percent(entry.unrecognizedFraction, minimumOne: true)).foregroundColor(.orange)
            case .failed:
                duration + dot + Text(Image(systemName: "exclamationmark.triangle")).foregroundColor(.red)
            }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    @ViewBuilder
    private func quickAction(_ entry: HistoryEntry) -> some View {
        switch entry.status {
        case .ready, .incomplete:
            let done = copied == entry.id
            rowButton(done ? "checkmark" : "doc.on.doc", help: "Копіювати текст  ⌘C",
                      tint: done ? .green : .secondary) { copy(entry) }
        case .audioOnly:
            // Без моделі швидка дія веде в налаштування (enqueue сам відкриє вкладку «Транскрибація»).
            rowButton("text.bubble", help: transcription.activeModel == nil ? "Оберіть модель для розшифровки" : "Розшифрувати") {
                transcription.enqueue(entry.audioURL)
            }
        case .failed:
            rowButton("arrow.clockwise", help: transcription.activeModel == nil ? "Оберіть модель для розшифровки" : "Повторити") {
                transcription.enqueue(entry.audioURL)
            }
        case .transcribing:
            rowButton("xmark", help: "Скасувати розшифровку") { transcription.cancel(entry.audioURL) }
        case .queued:
            rowButton("xmark", help: "Прибрати з черги") { transcription.cancel(entry.audioURL) }
        }
    }

    private func rowButton(_ icon: String, help: String, tint: Color = .secondary,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    // MARK: Меню «⋯» (те саме — правим кліком)

    private func menu(_ entry: HistoryEntry) -> [MenuItemSpec] {
        RecordMenu.items(entry, transcription: transcription, handlers: .init(
            copy: { copy($0) },
            rename: { entry in
                if let onRename { onRename(entry) } else { beginRename(entry) }
            },
            delete: { history.trashWithUndo($0) },
            openSettings: openSettings))
    }

    private func open(_ entry: HistoryEntry) { RecordMenu.open(entry) }

    private func openFolder() {
        let url = settings.outputFolderURL
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    /// Текст із ролями «Я / Співрозмовник», без таймкодів; позначки пропусків лишаються.
    private func copy(_ entry: HistoryEntry) {
        guard entry.hasTranscript, let url = entry.transcriptURL,
              let text = TranscriptText.plain(contentsOf: url) else {
            NSSound.beep()
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = entry.id
        let id = entry.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copied == id { copied = nil }
        }
    }

    private func undoDelete(_ gone: RecordingHistory.Deleted) {
        history.undoDelete(gone)
    }

    private func beginRename(_ entry: HistoryEntry) {
        draft = entry.title ?? ""
        editing = entry.id
        // Поле з'являється в наступному кадрі — тоді й ставимо фокус.
        DispatchQueue.main.async { titleFocused = true }
    }

    private func commitRename() {
        guard let id = editing else { return }
        editing = nil
        titleFocused = false
        guard let entry = history.entries.first(where: { $0.id == id }),
              RecordingFiles.sanitize(draft) != (entry.title ?? "") else { return }
        do {
            try history.rename(entry, title: draft)
        } catch {
            NSSound.beep()
        }
    }

    private func cancelRename() {
        editing = nil
        titleFocused = false
    }

    /// ⌘C копіює рядок під курсором.
    private var copyShortcut: some View {
        Button("") {
            // Під час редагування назви ⌘C належить полю вводу.
            guard editing == nil else { return }
            if let id = hovered, let entry = history.entries.first(where: { $0.id == id }), entry.hasTranscript {
                copy(entry)
            }
        }
        .keyboardShortcut("c", modifiers: .command)
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    // MARK: Тексти

    private func help(_ entry: HistoryEntry, progress: TranscriptionModel.Status?) -> String {
        switch entry.status {
        case .audioOnly:
            return "Лише аудіо, транскрипту немає"
        case .queued:
            return "У черзі на розшифровку"
        case .transcribing:
            let model = (transcription.currentModel ?? transcription.activeModel)?.shortName ?? "—"
            guard let progress else { return "Розшифровується · \(model)" }
            let tail = progress.phase == .downloading ? progress.detail : progress.remaining.map { "лишилося \($0)" }
            return ([Self.phaseName(progress.phase), model] + [tail].compactMap { $0 }).joined(separator: " · ")
        case .ready:
            var parts = ["Транскрипт готовий"]
            if let model = entry.model { parts.append(model) }
            if let words = entry.words { parts.append("\(Self.number(words)) \(Self.plural(words, "слово", "слова", "слів"))") }
            return parts.joined(separator: " · ")
        case .incomplete:
            let count = entry.unrecognizedCount
            var text = "≈ \(Self.percent(entry.unrecognizedFraction, minimumOne: true)) запису не розпізнано"
            if count > 0 { text += " (\(count) \(Self.plural(count, "фрагмент", "фрагменти", "фрагментів")))" }
            if let model = entry.model { text += " · \(model)" }
            return text
        case .failed:
            return "Не вдалося розшифрувати: \(entry.errorText ?? "невідома помилка")"
        }
    }

    static func phaseName(_ phase: TranscriptionPhase) -> String {
        switch phase {
        case .downloading: return "Завантаження моделі"
        case .loading: return "Підготовка моделі"
        case .transcribing: return "Розпізнавання"
        case .retrying: return "Повторна розшифровка пропусків"
        case .diarizing: return "Визначення спікерів"
        }
    }

    /// «Сьогодні, 14:02» / «Вчора, 15:05» / «12 листопада, 14:02» / «12 листопада 2025, 14:02».
    static func title(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "uk_UA")
        formatter.dateFormat = "HH:mm"
        let time = formatter.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return "Сьогодні, \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Вчора, \(time)"
        }
        formatter.dateFormat = calendar.isDate(date, equalTo: now, toGranularity: .year) ? "d MMMM" : "d MMMM yyyy"
        return "\(formatter.string(from: date)), \(time)"
    }

    /// «9:31», «32:08», «1:44:12».
    static func duration(_ seconds: Double) -> String {
        guard seconds > 0 else { return "–:––" }
        let total = Int(seconds.rounded())
        let h = total / 3600, m = total / 60 % 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func percent(_ fraction: Double, minimumOne: Bool = false) -> String {
        let value = Int((fraction * 100).rounded())
        if minimumOne, fraction > 0, value < 1 { return "< 1 %" }
        return "\(value) %"
    }

    static func number(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "uk_UA")
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    /// Українські форми множини: 1 фрагмент, 2 фрагменти, 5 фрагментів.
    static func plural(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let mod10 = n % 10, mod100 = n % 100
        if mod10 == 1 && mod100 != 11 { return one }
        if (2...4).contains(mod10) && !(12...14).contains(mod100) { return few }
        return many
    }
}

/// Тонка смужка прогресу в рядку; без частки — біжить по колу.
struct ThinProgress: View {
    let fraction: Double?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                if let fraction {
                    Capsule().fill(Color.accentColor)
                        .frame(width: max(3, geo.size.width * CGFloat(min(1, max(0, fraction)))))
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 20)) { context in
                        let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                        Capsule().fill(Color.accentColor)
                            .frame(width: geo.size.width * 0.3)
                            .offset(x: (geo.size.width * 1.3) * CGFloat(phase) - geo.size.width * 0.3)
                    }
                    // Без цього TimelineView бере ширину вмісту (30 % доріжки), і обрізка
                    // ховає смужку поза лівою третиною.
                    .frame(width: geo.size.width, alignment: .leading)
                    .clipShape(Capsule())
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Меню запису — одне для рядка в popover, рядка в бічній панелі й «⋯» у вікні записів (REDESIGN.md §3.3, §9.1).
@MainActor
enum RecordMenu {
    struct Handlers {
        var copy: (HistoryEntry) -> Void
        var rename: (HistoryEntry) -> Void
        var delete: (HistoryEntry) -> Void
        var openSettings: (SettingsTab?) -> Void
    }

    static func items(_ entry: HistoryEntry, transcription: TranscriptionModel, handlers h: Handlers) -> [MenuItemSpec] {
        let reveal = MenuItemSpec.action("Показати у Finder") { Self.reveal(entry) }
        let delete = MenuItemSpec.action("Видалити") { h.delete(entry) }
        let rename = MenuItemSpec.action("Перейменувати…") { h.rename(entry) }
        // Під час розшифровки файли зайняті — перейменування після неї (REDESIGN.md §3.5).
        let renameLater = MenuItemSpec.detailed("Перейменувати…", detail: "після розшифровки", enabled: false) {}
        let models = { (used: String?) in modelMenu(entry, used: used, transcription: transcription, handlers: h) }
        switch entry.status {
        case .ready, .incomplete:
            return [
                .action("Копіювати текст", key: "c") { h.copy(entry) },
                .action("Відкрити транскрипт") { open(entry) },
                reveal,
                rename,
                .separator,
                .submenu("Розшифрувати знову", models(entry.model)),
                .separator,
                delete,
            ]
        case .audioOnly:
            return [.submenu("Розшифрувати", models(nil)), reveal, rename, .separator, delete]
        case .failed:
            return [
                .info("Не вдалося: \(entry.errorText ?? "невідома помилка")"),
                .separator,
                .submenu("Повторити", models(entry.model)),
                reveal,
                rename,
                .separator,
                delete,
            ]
        case .transcribing:
            return [
                .info(progressInfo(entry, transcription: transcription)),
                .separator,
                .action("Скасувати розшифровку") { transcription.cancel(entry.audioURL) },
                reveal,
                renameLater,
            ]
        case .queued:
            return [
                .info("У черзі · \((transcription.queuedModel(for: entry.audioURL) ?? transcription.activeModel)?.shortName ?? "—")"),
                .separator,
                .action("Прибрати з черги") { transcription.cancel(entry.audioURL) },
                reveal,
                renameLater,
            ]
        }
    }

    /// Підменю вибору моделі для повторної розшифровки.
    static func modelMenu(_ entry: HistoryEntry, used: String?, transcription: TranscriptionModel,
                          handlers h: Handlers) -> [MenuItemSpec] {
        var items: [MenuItemSpec] = []
        if let used {
            items += [.info("Використано: \(used)"), .separator]
        }
        // Обрати можна лише модель, що є на диску (REDESIGN.md §5); решта — неактивні з позначкою.
        func item(_ model: TranscriptModel, _ detail: String) -> MenuItemSpec {
            let ready = transcription.readyModels.contains(model)
            return .detailed(model.shortName, detail: ready ? detail : "не завантажена", enabled: ready) {
                transcription.enqueue(entry.audioURL, model: model)
            }
        }
        items += [
            item(.largeV3Turbo, "швидка"),
            item(.largeV3Full, "точніша"),
            .separator,
            .action("Інші моделі — у налаштуваннях…") { h.openSettings(.transcription) },
        ]
        return items
    }

    static func open(_ entry: HistoryEntry) {
        if entry.hasTranscript, let url = entry.transcriptURL, FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.open(url)
        } else {
            reveal(entry)
        }
    }

    static func reveal(_ entry: HistoryEntry) {
        let target = FileManager.default.fileExists(atPath: entry.audioPath) ? entry.audioURL : entry.transcriptURL
        if let target { NSWorkspace.shared.activateFileViewerSelecting([target]) }
    }

    static func progressInfo(_ entry: HistoryEntry, transcription: TranscriptionModel) -> String {
        let model = (transcription.currentModel ?? transcription.activeModel)?.shortName ?? "—"
        guard let status = transcription.status, transcription.currentURL == entry.audioURL else {
            return "Розшифровується · \(model)"
        }
        return ([RecentRecordingsSection.phaseName(status.phase), model]
                + [status.remaining.map { "лишилося \($0)" }].compactMap { $0 })
            .joined(separator: " · ")
    }
}
