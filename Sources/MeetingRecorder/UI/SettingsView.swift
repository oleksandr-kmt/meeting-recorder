import AppKit
import AVFoundation
import SwiftUI

// MARK: - Вікно налаштувань (REDESIGN.md §7)

/// Вікно налаштувань у стилі macOS: вкладки-іконки в панелі інструментів, заголовок вікна = назва вкладки,
/// висота вікна підлаштовується під вміст вкладки.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let tabs: SettingsTabController
    private let model: AppModel

    init(model: AppModel) {
        self.model = model
        tabs = SettingsTabController(model: model)
        tabs.tabStyle = .toolbar
        func item(_ tab: SettingsTab, _ title: String, _ symbol: String, _ view: some View) -> NSTabViewItem {
            let host = NSHostingController(rootView: view.frame(width: SettingsLayout.width).fixedSize(horizontal: false, vertical: true))
            host.sizingOptions = [.preferredContentSize]
            host.title = title
            let item = NSTabViewItem(viewController: host)
            item.label = title
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            item.identifier = tab.rawValue
            return item
        }
        tabs.addTabViewItem(item(.files, "Файли", "folder", FilesSettingsTab(model: model, settings: model.settings)))
        tabs.addTabViewItem(item(.audio, "Аудіо", "waveform", AudioSettingsTab(model: model, settings: model.settings)))
        tabs.addTabViewItem(item(.transcription, "Транскрибація", "text.bubble",
                                 TranscriptionSettingsTab(model: model, transcription: model.transcription,
                                                          settings: model.settings)))
        tabs.addTabViewItem(item(.system, "Система", "slider.horizontal.3", SystemSettingsTab(model: model, settings: model.settings)))
        window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        super.init()
        window.delegate = self
        select(model.settingsTab)
        window.center()
    }

    func select(_ tab: SettingsTab) {
        if let index = tabs.tabViewItems.firstIndex(where: { ($0.identifier as? String) == tab.rawValue }) {
            tabs.selectedTabViewItemIndex = index
        }
    }

    func show() {
        select(model.settingsTab)
        model.refreshDevices()
        model.refreshPermissions()
        model.transcription.refreshModels()
        model.transcription.refreshNotificationStatus()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Дозволи могли змінити в Параметрах — оновлюємо, щойно вікно знову активне.
        model.refreshPermissions()
        model.transcription.refreshNotificationStatus()
    }
}

/// Тримає `AppModel.settingsTab` у відповідності з обраною вкладкою.
private final class SettingsTabController: NSTabViewController {
    private let model: AppModel

    init(model: AppModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не підтримується") }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard let raw = tabViewItem?.identifier as? String, let tab = SettingsTab(rawValue: raw) else { return }
        MainActor.assumeIsolated { if model.settingsTab != tab { model.settingsTab = tab } }
    }
}

// MARK: - Спільні елементи

enum SettingsLayout {
    /// Ширина вмісту вкладки (вікно — 680 pt разом із відступами).
    static let width: CGFloat = 680
    static let padding: CGFloat = 28
}

/// Секція: заголовок, картка з рядками, підпис під карткою.
struct SettingsSection<Content: View, Footer: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer

    init(_ title: String, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder footer: @escaping () -> Footer = { EmptyView() }) {
        self.title = title
        self.content = content
        self.footer = footer
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .padding(.leading, 2)
            VStack(spacing: 0) { content() }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .card()
            footer()
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
    }
}

/// Рядок картки: заголовок (+ підпис) ліворуч, елемент керування праворуч.
struct SettingsRow<Trailing: View>: View {
    let title: String
    var subtitle: String?
    var dimmed = false
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(dimmed ? .secondary : .primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
    }
}

struct RowDivider: View {
    var body: some View { Divider().padding(.leading, 14) }
}

/// Сторінка вкладки: секції з відступами.
struct SettingsPage<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 22) { content() }
            .padding(.horizontal, SettingsLayout.padding)
            .padding(.top, 22)
            .padding(.bottom, 26)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .windowBackgroundColor))
    }
}

private func segmented<T: Hashable>(_ selection: Binding<T>, _ options: [(T, String)]) -> some View {
    Picker("", selection: selection) {
        ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
    }
    .pickerStyle(.segmented)
    .labelsHidden()
    .fixedSize()
}

// MARK: - Файли

struct FilesSettingsTab: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        SettingsPage {
            SettingsSection("Збереження") {
                SettingsRow(title: "Тека для записів") {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.fill").foregroundStyle(Color.accentColor)
                        Text((settings.outputFolder as NSString).abbreviatingWithTildeInPath)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Змінити…", action: chooseFolder)
                    }
                }
                RowDivider()
                SettingsRow(title: "Назви записів",
                            subtitle: "Кожен запис — у власній теці з датою й часом старту. Назву можна дати в списку записів: «⋯» → «Перейменувати…».") {
                    EmptyView()
                }
                (Text("Приклад: ").foregroundColor(.secondary)
                    + Text("\(RecordingFiles.stamp(Date())) Синк продукту/").font(.system(size: 12, design: .monospaced)))
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
            }
            SettingsSection("Формат") {
                SettingsRow(title: "Формат аудіо") {
                    segmented($settings.format, [(.m4a, "M4A (AAC)"), (.wav, "WAV")])
                }
                RowDivider()
                if settings.format == .m4a {
                    SettingsRow(title: "Якість", subtitle: "≈ \(Self.megabytesPerHour(settings.bitrate)) МБ на годину стерео") {
                        segmented($settings.bitrate, [(128_000, "128 kbps"), (160_000, "160 kbps"), (192_000, "192 kbps")])
                    }
                } else {
                    SettingsRow(title: "Якість",
                                subtitle: "Без стиснення: PCM 16 біт, 48 kHz · ≈ 660 МБ на годину стерео, до ≈ 6 год у файлі") {
                        EmptyView()
                    }
                }
            } footer: {
                if model.isActive { Text("Зміни формату застосуються до наступного запису.") }
            }
        }
    }

    /// Виміряний розмір: AAC у середньому ≈ 0,375 МБ на годину на кожен kbps (160 kbps → ≈ 60 МБ/год).
    static func megabytesPerHour(_ bitrate: Int) -> Int {
        Int((Double(bitrate) / 1000 * 0.375).rounded())
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = settings.outputFolderURL
        panel.prompt = "Обрати"
        if panel.runModal() == .OK, let url = panel.url {
            settings.outputFolder = url.path
        }
    }
}

// MARK: - Аудіо

struct AudioSettingsTab: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: AppSettings

    enum LaneKind { case mix, other, me }

    var body: some View {
        SettingsPage {
            SettingsSection("Режим каналів") {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top, spacing: 10) {
                        modeCard(.mixStereo, title: "Стерео-мікс",
                                 text: "Усі голоси в обох каналах. Звичайний запис для прослуховування.",
                                 lanes: [("L", "Я + Співр.", .mix), ("R", "Я + Співр.", .mix)])
                        modeCard(.mixMono, title: "Моно-мікс", text: "Один канал, менший файл. Без розділення голосів.",
                                 lanes: [("M", "Я + Співр.", .mix)])
                        modeCard(.splitStereo, title: "Роздільні канали", text: "Ліворуч — співрозмовники, праворуч — ви.",
                                 lanes: [("L", "Співр.", .other), ("R", "Я", .me)], badge: "Ролі в транскрипті")
                    }
                    Label("Для ролей «Я / Співрозмовник» записуйте в навушниках — інакше мікрофон чутиме співрозмовників із динаміків, і їхні слова потраплять у «Я».",
                          systemImage: "headphones")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
            } footer: {
                if model.isActive { Text("Режим каналів застосується до наступного запису.") }
            }
            SettingsSection("Мікрофон") {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsRow(title: "Мікрофон за замовчуванням") {
                        Picker("", selection: $settings.micUID) {
                            Text("Системний\(model.defaultMicName.isEmpty ? "" : " (\(model.defaultMicName))")").tag("")
                            ForEach(model.micDevices) { Text($0.name).tag($0.uid) }
                            if !settings.micUID.isEmpty, !model.micDevices.contains(where: { $0.uid == settings.micUID }) {
                                Text("Обраний пристрій відключено").tag(settings.micUID)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    Text("Якщо пристрій відключиться посеред запису, програма перейде на системний мікрофон і продовжить запис.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                }
            }
            SettingsSection("Підсилення") {
                gainRow("Мікрофон", value: $settings.micGainDB)
                RowDivider()
                gainRow("Системний звук", value: $settings.systemGainDB)
            } footer: {
                Text("Змінюється на льоту, навіть під час запису. Лімітер захищає запис від перевантаження.")
            }
        }
    }

    /// Картка режиму каналів зі схемою L/R.
    private func modeCard(_ mode: ChannelMode, title: String, text: String, lanes: [(String, String, LaneKind)],
                          badge: String? = nil) -> some View {
        let selected = settings.channelMode == mode
        return Button {
            settings.channelMode = mode
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                VStack(spacing: 5) {
                    ForEach(lanes, id: \.0) { lane in
                        HStack(spacing: 8) {
                            Text(lane.0)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 10)
                            Text(lane.1)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(laneText(lane.2))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 4).fill(laneFill(lane.2)))
                        }
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                HStack(spacing: 6) {
                    Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    Text(title).font(.system(size: 13, weight: .semibold))
                }
                Text(text)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let badge {
                    Text(badge)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.green.opacity(0.12)))
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, minHeight: 170, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.06) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: selected ? 1.5 : 0.5))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func laneFill(_ kind: LaneKind) -> Color {
        switch kind {
        case .mix: return Color.orange.opacity(0.15)
        case .other: return Color.blue.opacity(0.15)
        case .me: return Color.orange.opacity(0.18)
        }
    }

    private func laneText(_ kind: LaneKind) -> Color {
        switch kind {
        case .mix: return .primary.opacity(0.75)
        case .other: return .blue
        case .me: return .brown
        }
    }

    private func gainRow(_ title: String, value: Binding<Double>) -> some View {
        SettingsRow(title: title) {
            HStack(spacing: 10) {
                // Без `step`: інакше macOS малює ряд поділок, якого в макеті немає; крок 1 dB — округленням.
                Slider(value: Binding(get: { value.wrappedValue }, set: { value.wrappedValue = $0.rounded() }),
                       in: -20...20)
                    .frame(width: 220)
                Text(value.wrappedValue == 0 ? "0 dB" : String(format: "%+.0f dB", value.wrappedValue))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 50, alignment: .trailing)
                Button { value.wrappedValue = 0 } label: { Image(systemName: "arrow.counterclockwise") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Скинути до 0 dB")
            }
        }
    }
}

// MARK: - Транскрибація

struct TranscriptionSettingsTab: View {
    @ObservedObject var model: AppModel
    @ObservedObject var transcription: TranscriptionModel
    @ObservedObject var settings: AppSettings
    @State private var showOthers = false

    private var noModels: Bool { transcription.readyModels.isEmpty }
    private var others: [TranscriptModel] { TranscriptModel.selectable.filter { !$0.isVerified } }

    var body: some View {
        SettingsPage {
            // Модель — перша секція (REDESIGN.md §7).
            VStack(alignment: .leading, spacing: 8) {
                Text("Модель розшифровки").font(.system(size: 13, weight: .semibold)).padding(.leading, 2)
                if noModels {
                    Label("Жодної моделі ще не завантажено. Завантажте одну — вона стане активною автоматично. Доти записи зберігаються лише як аудіо.",
                          systemImage: "info.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.045)))
                }
                VStack(spacing: 0) {
                    ForEach(TranscriptModel.selectable.filter(\.isVerified)) { item in
                        ModelRow(model: item, transcription: transcription, settings: settings,
                                 recommended: noModels && item == .largeV3Turbo)
                        RowDivider()
                    }
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { showOthers.toggle() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .rotationEffect(.degrees(othersExpanded ? 90 : 0))
                            Text("Інші моделі · \(others.count) (не перевірені для української)")
                            Spacer()
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if othersExpanded {
                        ForEach(others) { item in
                            RowDivider()
                            ModelRow(model: item, transcription: transcription, settings: settings, recommended: false)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .card()
                Text("Розпізнавання офлайн, на цьому Mac. Модель займає пам'ять лише під час розшифровки. Перша підготовка нової моделі — від кількох до десятків хвилин, одноразово.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
            SettingsSection("Після запису") {
                let hasModel = transcription.activeModel != nil
                SettingsRow(title: "Розшифровувати автоматично",
                            subtitle: hasModel ? "Після «Зупинити» запис стає в чергу на розшифровку"
                                : "Увімкнеться, щойно з'явиться модель",
                            dimmed: !hasModel) {
                    Toggle("", isOn: Binding(get: { hasModel && settings.autoTranscribe },
                                             set: { settings.autoTranscribe = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .disabled(!hasModel)
                }
            }
            SettingsSection("Результат") {
                SettingsRow(title: "Мова") {
                    segmented($settings.transcriptLanguage, [(.uk, "Українська"), (.auto, "Авто"), (.en, "English")])
                }
                RowDivider()
                SettingsRow(title: "Формат транскрипту") {
                    segmented($settings.transcriptFormat, [(.md, "Markdown"), (.txt, "Текст"), (.srt, "Субтитри SRT")])
                }
                RowDivider()
                SettingsRow(title: "Розпізнавати, хто говорить",
                            subtitle: "«Спікер 1, 2…» у транскрипті. Офлайн, моделі ~11 МБ завантажуються один раз") {
                    Toggle("", isOn: $settings.identifySpeakers)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            } footer: {
                (Text("Транскрипт зберігається поруч з аудіо під тим самим іменем. У режимі «Роздільні канали» ваш голос — «Я», решта — «Співрозмовник 1, 2…». Розпізнавання спікерів — pyannote.audio (CC-BY-4.0). ")
                    + Text("[Налаштувати канали](meetingrecorder://settings/audio)"))
                    .environment(\.openURL, OpenURLAction { _ in
                        model.openSettings(.audio)
                        return .handled
                    })
            }
            if let error = transcription.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// «Інші моделі» розгорнуті, якщо хтось із них активний або завантажується.
    private var othersExpanded: Bool {
        showOthers || others.contains { $0 == settings.transcriptModel || $0 == transcription.preparing }
    }
}

/// Рядок моделі: радіокнопка (лише для моделі на диску), назва, розмір, позначки, опис, стан і дія.
private struct ModelRow: View {
    let model: TranscriptModel
    @ObservedObject var transcription: TranscriptionModel
    @ObservedObject var settings: AppSettings
    let recommended: Bool

    private var ready: Bool { transcription.readyModels.contains(model) }
    private var active: Bool { transcription.activeModel == model && ready }
    private var downloading: Bool { transcription.preparing == model }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Button {
                if ready { settings.transcriptModel = model }
            } label: {
                radio
            }
            .buttonStyle(.plain)
            .disabled(!ready)
            .help(ready ? "Зробити активною" : "Спершу завантажте модель")
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(model.shortName).font(.system(size: 13, weight: .semibold, design: .monospaced))
                    Text(model.sizeText).font(.system(size: 12)).foregroundStyle(.secondary)
                    if active { tag("Активна", .accentColor) }
                    if recommended { tag("Рекомендована", .green) }
                }
                if downloading, let status = transcription.prepareStatus {
                    Text([status.text, status.subtitle].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 12))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if let fraction = status.fraction {
                        ProgressView(value: fraction).frame(maxWidth: 360)
                    } else {
                        ProgressView().progressViewStyle(.linear).frame(maxWidth: 360)
                    }
                } else {
                    Text(model.summary).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(active ? Color.accentColor.opacity(0.06) : Color.clear)
    }

    /// Радіокнопка; для моделі, якої немає на диску, — пунктирна й неактивна.
    @ViewBuilder
    private var radio: some View {
        if ready {
            Image(systemName: active ? "largecircle.fill.circle" : "circle")
                .font(.system(size: 16))
                .foregroundStyle(active ? Color.accentColor : Color.secondary)
        } else {
            Circle()
                .strokeBorder(Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                .frame(width: 16, height: 16)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if downloading {
            EmptyView() // скасування завантаження свідомо немає (REDESIGN.md §7)
        } else if ready {
            HStack(spacing: 16) {
                Label("На диску", systemImage: "checkmark")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .labelStyle(CheckLabelStyle())
                Button("Видалити") { transcription.delete(model) }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .disabled(transcription.isBusy)
                    .help("Видалити модель з диска")
            }
        } else if recommended {
            Button { transcription.prepare(model) } label: {
                Label("Завантажити", systemImage: "arrow.down.to.line")
            }
            .buttonStyle(.borderedProminent)
            .disabled(transcription.isBusy)
        } else {
            Button { transcription.prepare(model) } label: {
                Label("Завантажити", systemImage: "arrow.down.to.line")
            }
            .disabled(transcription.isBusy)
        }
    }

    private func tag(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(color.opacity(0.12)))
    }
}

/// «✓ На диску» / «✓ Надано» — галочка зелена, текст сірий.
private struct CheckLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.foregroundStyle(.green)
            configuration.title
        }
    }
}

// MARK: - Система

struct SystemSettingsTab: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        SettingsPage {
            SettingsSection("Гарячі клавіші (глобальні)") {
                SettingsRow(title: "Почати / зупинити запис") { HotKeyRecorder(hotKey: $settings.toggleHotKey) }
                RowDivider()
                SettingsRow(title: "Пауза / продовжити") { HotKeyRecorder(hotKey: $settings.pauseHotKey) }
                RowDivider()
                SettingsRow(title: "Відкрити вікно записів") { HotKeyRecorder(hotKey: $settings.recordsHotKey) }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Клікніть комбінацію, щоб змінити. Esc — скасувати, ⌫ — вимкнути. Потрібен ⌘, ⌥ або ⌃.")
                    if let problem = model.hotKeyProblem {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                }
            }
            SettingsSection("Загальне") {
                SettingsRow(title: "Запускати разом із macOS") {
                    toggle(Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                }
                RowDivider()
                SettingsRow(title: "Показувати таймер у Menu Bar під час запису") { toggle($settings.showTimerInMenuBar) }
                RowDivider()
                SettingsRow(title: "Показувати відсоток розшифровки в Menu Bar") { toggle($settings.showTranscriptPercent) }
            }
            SettingsSection("Сповіщення") {
                SettingsRow(title: "Транскрипт готовий", subtitle: "Або неповний чи з помилкою") {
                    toggle($settings.notifyTranscript)
                }
                RowDivider()
                SettingsRow(title: "Джерело не записується",
                            subtitle: "Якщо під час запису мікрофон чи системний звук мовчить понад 15 с") {
                    toggle($settings.notifySourceProblem)
                }
                RowDivider()
                let anyNotification = settings.notifyTranscript || settings.notifySourceProblem
                SettingsRow(title: "Зі звуковим сигналом", dimmed: !anyNotification) {
                    toggle($settings.notifySound).disabled(!anyNotification)
                }
            }
            SettingsSection("Системні дозволи") {
                SettingsRow(title: "Мікрофон") {
                    PermissionState(granted: model.micPermission == .authorized, action: model.requestMicPermission)
                }
                RowDivider()
                SettingsRow(title: "Запис екрана та системного звуку") {
                    PermissionState(granted: model.screenPermission, restartNeeded: model.screenRestartNeeded,
                                    action: model.requestScreenPermission)
                }
                RowDivider()
                NotificationPermissionRow(transcription: model.transcription)
            } footer: {
                Text("Після дозволу на запис екрана програму треба перезапустити (⌘Q і відкрити знову). Відео не записується — дозвіл потрібен лише для системного звуку.")
            }
        }
    }

    private func toggle(_ binding: Binding<Bool>) -> some View {
        Toggle("", isOn: binding).toggleStyle(.switch).labelsHidden()
    }
}

/// Стан дозволу — як у popover: надано — сірим «✓ Надано»; ні — «Потрібен доступ» + синя «Дозволити»
/// (вона ж веде в Параметри, якщо доступ уже заборонено); потрібен перезапуск — лише текст.
struct PermissionState: View {
    let granted: Bool
    var restartNeeded = false
    let action: () -> Void

    var body: some View {
        if granted {
            Label("Надано", systemImage: "checkmark")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .labelStyle(CheckLabelStyle())
        } else if restartNeeded {
            Text("Потрібно перезапустити програму")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .help("macOS застосує дозвіл після перезапуску: ⌘Q і відкрийте знову.")
        } else {
            HStack(spacing: 10) {
                Text("Потрібен доступ").font(.system(size: 12)).foregroundStyle(.secondary)
                Button("Дозволити", action: action).buttonStyle(.borderedProminent)
            }
        }
    }
}

/// Стан дозволу на сповіщення (окремий View, бо стежить за моделлю транскрибації).
struct NotificationPermissionRow: View {
    @ObservedObject var transcription: TranscriptionModel

    var body: some View {
        SettingsRow(title: "Сповіщення") {
            PermissionState(granted: transcription.notificationsAllowed == true, action: transcription.requestNotifications)
        }
        .onAppear(perform: transcription.refreshNotificationStatus)
    }
}

// MARK: - Гарячі клавіші

/// Комбінація у вигляді клавіш-«ковпачків». Клік — записати нову; Esc — скасувати, ⌫ або ⓧ — вимкнути.
struct HotKeyRecorder: View {
    @Binding var hotKey: HotKey?
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 10) {
            Button(action: toggle) {
                Group {
                    if recording {
                        Text("Натисніть комбінацію…")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 8)
                    } else if let hotKey {
                        HStack(spacing: 3) {
                            ForEach(Array(Self.keys(hotKey).enumerated()), id: \.offset) { _, key in keycap(key) }
                        }
                    } else {
                        Text("Не задано").font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 8)
                    }
                }
                .frame(minHeight: 26)
                .padding(3)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.04)))
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(recording ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: recording ? 1.5 : 0.5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(recording ? "Esc — скасувати, ⌫ — вимкнути" : "Клікніть, щоб змінити")
            Button {
                hotKey = nil
            } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .opacity(hotKey != nil && !recording ? 1 : 0)
            .disabled(hotKey == nil || recording)
            .help("Вимкнути гарячу клавішу")
        }
        .onDisappear(perform: stopRecording)
    }

    private func keycap(_ key: String) -> some View {
        Text(key)
            .font(.system(size: 12, weight: .medium))
            .frame(minWidth: 22, minHeight: 22)
            .padding(.horizontal, key.count > 1 ? 4 : 0)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5))
    }

    static func keys(_ hotKey: HotKey) -> [String] {
        let flags = NSEvent.ModifierFlags(rawValue: hotKey.modifiers)
        var keys: [String] = []
        if flags.contains(.control) { keys.append("⌃") }
        if flags.contains(.option) { keys.append("⌥") }
        if flags.contains(.shift) { keys.append("⇧") }
        if flags.contains(.command) { keys.append("⌘") }
        keys.append(hotKey.label)
        return keys
    }

    private func toggle() {
        recording ? stopRecording() : startRecording()
    }

    private func startRecording() {
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 { // Esc
                stopRecording()
                return nil
            }
            if event.keyCode == 51, flags.isEmpty { // Delete
                hotKey = nil
                stopRecording()
                return nil
            }
            // потрібен хоча б один з ⌘ ⌥ ⌃, щоб не перехоплювати звичайний набір тексту
            guard !flags.intersection([.command, .option, .control]).isEmpty else {
                NSSound.beep()
                return nil
            }
            hotKey = HotKey(keyCode: UInt32(event.keyCode), modifiers: flags.rawValue, label: Self.label(for: event))
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        recording = false
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private static func label(for event: NSEvent) -> String {
        let special: [UInt16: String] = [
            36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 117: "⌦", 123: "←", 124: "→", 125: "↓", 126: "↑",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
            101: "F9", 109: "F10", 103: "F11", 111: "F12",
        ]
        if let s = special[event.keyCode] { return s }
        let chars = event.charactersIgnoringModifiers?.uppercased() ?? ""
        return chars.isEmpty ? "Key\(event.keyCode)" : chars
    }
}
