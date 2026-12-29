import SwiftUI

// MARK: - Спільні елементи

/// Акцентний червоний запису (#D70015): білий текст на ньому має контраст ≥ 4.5:1.
let recordRed = Color(red: 0.843, green: 0, blue: 0.082)

private struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
    }
}

extension View {
    func card() -> some View { modifier(CardBackground()) }
}

struct SectionHeader: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }
}

/// Суцільна кнопка (основна дія). У вимкненому стані — нейтральна, але читабельна.
struct FilledButtonStyle: ButtonStyle {
    var color: Color
    var cornerRadius: CGFloat = 10

    func makeBody(configuration: Configuration) -> some View {
        StyledLabel(configuration: configuration, color: color, cornerRadius: cornerRadius)
    }

    private struct StyledLabel: View {
        let configuration: ButtonStyle.Configuration
        let color: Color
        let cornerRadius: CGFloat
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .foregroundStyle(isEnabled ? Color.white : Color.secondary)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(isEnabled ? color : Color.primary.opacity(0.08)))
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .opacity(configuration.isPressed ? 0.8 : 1)
        }
    }
}

/// Кругла кнопка-іконка.
struct CircleButtonStyle: ButtonStyle {
    var fill: Color
    var foreground: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(foreground)
            .background(Circle().fill(fill))
            .contentShape(Circle())
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

/// Маленька кнопка-іконка без фону (футер, дії в рядках).
struct IconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .hoverBackground(cornerRadius: 6)
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Popover

struct PopoverView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: AppSettings
    /// Відкрити налаштування: nil — на останній вкладці, інакше на вказаній.
    var openSettings: (SettingsTab?) -> Void
    var transcribeFile: () -> Void
    var quit: () -> Void

    var body: some View {
        let sources = SourceAvailability(model: model, settings: settings)
        VStack(alignment: .leading, spacing: 10) {
            ControlCard(model: model, ticker: model.ticker, levels: model.levels, availability: sources)
            SourcesSection(model: model, settings: settings, levels: model.levels, availability: sources)
            ModelNotice(transcription: model.transcription, settings: settings,
                        openSettings: { openSettings(.transcription) })
            RecentRecordingsSection(
                history: model.transcription.history, transcription: model.transcription,
                settings: settings, openSettings: openSettings,
                openRecords: { model.openRecords($0) })
            PopoverFooter(
                model: model,
                openSettings: openSettings, transcribeFile: transcribeFile, quit: quit)
        }
        .padding(10)
        .frame(width: 320)
    }
}

/// Чи можна записувати і чому ні. Записувати можна, якщо хоча б одне джерело увімкнене і має доступ.
struct SourceAvailability {
    let micNeedsAccess: Bool
    let systemNeedsAccess: Bool
    let micUsable: Bool
    let systemUsable: Bool

    @MainActor
    init(model: AppModel, settings: AppSettings) {
        micNeedsAccess = model.micPermission != .authorized
        systemNeedsAccess = !model.screenPermission
        micUsable = settings.micEnabled && !micNeedsAccess
        systemUsable = settings.systemEnabled && !systemNeedsAccess
    }

    var canRecord: Bool { micUsable || systemUsable }

    /// Чи заважає записати саме відсутність доступу (а не вимкнені перемикачі).
    private var blockedByAccess: Bool { micNeedsAccess || systemNeedsAccess }

    var blockedLabel: String { blockedByAccess ? "ПОТРІБЕН ДОСТУП" : "ДЖЕРЕЛА ВИМКНЕНО" }
    var blockedHelp: String {
        blockedByAccess ? "Дозвольте доступ хоча б до одного джерела" : "Увімкніть хоча б одне джерело"
    }
}

// MARK: - Картка керування

/// Одна картка для всіх станів: «Почати запис» на місці перетворюється на таймер + пауза + стоп.
/// Висота нижнього рядка фіксована (44 pt), тож при старті запису нічого не стрибає.
struct ControlCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var ticker: TickerModel
    @ObservedObject var levels: LevelModel
    let availability: SourceAvailability

    private var paused: Bool { model.state == .paused }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 8, height: 8)
                        .opacity(model.state == .recording && !ticker.blink ? 0.35 : 1)
                    Text(statusLabel)
                        .font(.system(size: 11, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(statusColor)
                }
                .fixedSize()
                LevelStrip(values: levels.history, state: model.state)
                    .frame(height: 16)
                if model.isActive {
                    Text(AppModel.sizeString(ticker.fileSize))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            Group {
                if model.isActive { recordingRow } else { startButton }
            }
            .frame(height: 44)
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .card()
    }

    private var statusLabel: String {
        switch model.state {
        case .recording: return "ЗАПИС"
        case .paused: return "ПАУЗА"
        case .idle: return availability.canRecord ? "ГОТОВО ДО ЗАПИСУ" : availability.blockedLabel
        }
    }

    private var dotColor: Color {
        switch model.state {
        case .recording: return .red
        case .paused: return .orange
        case .idle: return Color.secondary.opacity(0.5)
        }
    }

    private var statusColor: Color {
        switch model.state {
        case .recording: return recordRed
        case .paused: return .orange
        case .idle: return .secondary
        }
    }

    private var startButton: some View {
        Button(action: model.start) {
            HStack(spacing: 8) {
                Circle()
                    .fill(availability.canRecord ? Color.white : Color.secondary)
                    .frame(width: 14, height: 14)
                Text("Почати запис")
                    .font(.system(size: 15, weight: .semibold))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .buttonStyle(FilledButtonStyle(color: recordRed))
        .disabled(!availability.canRecord)
        .help(availability.canRecord ? "Почати запис  ⌃⌥⌘R" : availability.blockedHelp)
    }

    private var recordingRow: some View {
        HStack(spacing: 10) {
            Text(AppModel.timeString(ticker.elapsedSeconds))
                .font(.system(size: 40, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(paused ? Color.secondary : Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Spacer(minLength: 0)
            Button(action: model.togglePause) {
                Image(systemName: paused ? "play.fill" : "pause.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(CircleButtonStyle(fill: Color.primary.opacity(0.08), foreground: .primary))
            .help(paused ? "Продовжити  ⌃⌥⌘P" : "Пауза  ⌃⌥⌘P")
            .accessibilityLabel(paused ? "Продовжити запис" : "Пауза")
            Button { model.stop() } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(CircleButtonStyle(fill: recordRed, foreground: .white))
            .help("Зупинити й зберегти  ⌃⌥⌘R")
            .accessibilityLabel("Зупинити й зберегти")
        }
    }
}

/// Стрічка гучності: останні ~3,6 с мікшованого рівня, нові стовпчики праворуч.
struct LevelStrip: View {
    let values: [Float]
    let state: AppModel.State

    var body: some View {
        Canvas { context, size in
            let count = values.count
            guard count > 0 else { return }
            let gap: CGFloat = 2
            let width = max(1, (size.width - gap * CGFloat(count - 1)) / CGFloat(count))
            for (index, value) in values.enumerated() {
                let height = state == .idle ? 2 : max(2, CGFloat(value) * size.height)
                let rect = CGRect(
                    x: CGFloat(index) * (width + gap), y: (size.height - height) / 2,
                    width: width, height: height)
                let color: Color
                switch state {
                case .idle: color = Color.primary.opacity(0.15)
                case .paused: color = Color.primary.opacity(0.22)
                case .recording: color = index >= count - 4 ? .red : Color.red.opacity(0.45)
                }
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Джерела

struct SourcesSection: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: AppSettings
    @ObservedObject var levels: LevelModel
    let availability: SourceAvailability

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader("Джерела")
            VStack(spacing: 0) {
                SourceRow(
                    icon: "mic", title: "Ваш голос",
                    isOn: $settings.micEnabled,
                    status: micStatus,
                    level: showMeter(settings.micEnabled, availability.micNeedsAccess, micStatus) ? levels.mic : nil,
                    switchLabel: "Записувати мікрофон",
                    deviceMenu: micMenu)
                Divider().padding(.leading, 42)
                SourceRow(
                    icon: "speaker.wave.2", title: "Співрозмовники",
                    isOn: $settings.systemEnabled,
                    status: systemStatus,
                    level: showMeter(settings.systemEnabled, availability.systemNeedsAccess, systemStatus) ? levels.system : nil,
                    switchLabel: "Записувати системний звук",
                    deviceMenu: [])
            }
            .card()
        }
    }

    /// Шкала — коли джерело увімкнене й має доступ: і під час запису, і до запису при відкритому popover.
    /// Не показуємо, коли потрібна дія (перезапуск програми, «Повторити»).
    private func showMeter(_ enabled: Bool, _ needsAccess: Bool, _ status: SourceStatus) -> Bool {
        switch status {
        case .restartNeeded, .warningAction: return false
        default: return enabled && !needsAccess
        }
    }

    // MARK: Стан мікрофона

    private var micDeviceName: String {
        if let active = model.activeMicName { return active }
        if !settings.micUID.isEmpty, let device = model.micDevices.first(where: { $0.uid == settings.micUID }) {
            return device.name
        }
        return model.defaultMicName.isEmpty ? "Мікрофон" : model.defaultMicName
    }

    private var micStatus: SourceStatus {
        if availability.micNeedsAccess {
            return .needsAccess(help: "macOS попросить дозвіл на мікрофон", action: model.requestMicPermission)
        }
        if model.micIssue != .none {
            return .warning("Немає пристрою", help: "У файл іде тиша: мікрофон недоступний. Підключіть пристрій — запис продовжиться з нього.")
        }
        return .device(micDeviceName, picker: true)
    }

    private var micMenu: [MenuItemSpec] {
        let selected = settings.micUID
        var items: [MenuItemSpec] = [
            .action("За замовчуванням\(model.defaultMicName.isEmpty ? "" : " (\(model.defaultMicName))")",
                    checked: selected.isEmpty) { settings.micUID = "" },
            .separator,
        ]
        for device in model.micDevices {
            items.append(.action(device.name, checked: selected == device.uid) { settings.micUID = device.uid })
        }
        return items
    }

    // MARK: Стан системного звуку

    private var systemStatus: SourceStatus {
        if availability.systemNeedsAccess, model.screenRestartNeeded {
            return .restartNeeded(help: "macOS застосує дозвіл після перезапуску: закрийте програму (⌘Q) і відкрийте знову.")
        }
        if availability.systemNeedsAccess {
            return .needsAccess(
                help: "Потрібен дозвіл «Запис екрана та системного звуку». Відео не записується — лише звук.",
                action: model.requestScreenPermission)
        }
        let problemHelp = "У файл іде тиша. \(model.systemProblem ?? "Потік системного звуку не працює.")"
        switch model.systemIssue {
        case .stalled:
            return .warningAction("Немає звуку", help: problemHelp, title: "Повторити", action: model.retrySystemAudio)
        case .warning:
            return .warning("Немає звуку", help: problemHelp)
        case .none:
            break
        }
        // Звук захоплюється з усіх програм незалежно від пристрою виводу, тож назву виводу не показуємо.
        return .device("Весь звук Mac", picker: false)
    }
}

/// Що показує другий рядок джерела.
enum SourceStatus {
    case device(String, picker: Bool)
    case warning(String, help: String)
    /// ⚠ + кнопка дії замість перемикача (системний звук мовчить > 30 с).
    case warningAction(String, help: String, title: String, action: () -> Void)
    case needsAccess(help: String, action: () -> Void)
    /// Дозвіл надано, але діє лише після перезапуску: ні кнопки, ні перемикача.
    case restartNeeded(help: String)
}

struct SourceRow: View {
    let icon: String
    let title: String
    @Binding var isOn: Bool
    let status: SourceStatus
    let level: Float?
    let switchLabel: String
    /// Пункти меню вибору пристрою (порожньо — пристрій не обирається).
    let deviceMenu: [MenuItemSpec]

    private var needsAccess: Bool {
        switch status {
        case .needsAccess, .restartNeeded: return true
        default: return false
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundStyle(.primary)
                .frame(width: 20)
                .opacity(dimmed ? 0.45 : 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                // Фіксована висота підпису: меню пристрою, текст і ⚠ мають різну природну висоту.
                subtitle
                    .frame(height: 16, alignment: .leading)
                // Місце під шкалу зарезервоване завжди: при вмиканні/вимиканні джерела чи зміні доступу
                // висота рядка не змінюється, і блоки нижче не «скачуть».
                SegmentMeter(level: level ?? 0)
                    .frame(height: 6)
                    .padding(.top, 3)
                    .opacity(level == nil ? 0 : 1)
                    .accessibilityHidden(level == nil)
            }
            .opacity(dimmed ? 0.45 : 1)
            Spacer(minLength: 0)
            trailing
        }
        .padding(.vertical, 10)
        .padding(.leading, 12)
        .padding(.trailing, 10)
    }

    private var dimmed: Bool { !isOn && !needsAccess }

    @ViewBuilder
    private var subtitle: some View {
        switch status {
        case let .device(name, picker):
            if picker, isOn, !deviceMenu.isEmpty {
                NativeMenuButton(items: { deviceMenu }, help: "Обрати мікрофон") {
                    HStack(spacing: 3) {
                        Text(name).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
            } else {
                Text(name)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        case let .warning(text, help), let .warningAction(text, help, _, _):
            Label {
                Text(text)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .font(.system(size: 12))
            .foregroundStyle(.orange)
            .help(help)
        case let .restartNeeded(help):
            Label {
                Text("Потрібно перезапустити програму")
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .font(.system(size: 12))
            .foregroundStyle(.orange)
            .lineLimit(1)
            .help(help)
        case let .needsAccess(help, _):
            Text("Потрібен доступ")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .help(help)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if case let .needsAccess(_, action) = status {
            // Без доступу перемикач вводив би в оману — замість нього дія.
            Button("Дозволити", action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        } else if case let .warningAction(_, _, title, action) = status {
            Button(title, action: action)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .help("Перезапустити захоплення системного звуку")
        } else if case .restartNeeded = status {
            EmptyView()
        } else {
            Toggle(switchLabel, isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .tint(Color(white: 0.28))
                .help(switchLabel)
        }
    }
}

/// Сегментна шкала рівня (24 сегменти): зелений → жовтий → червоний.
struct SegmentMeter: View {
    let level: Float

    var body: some View {
        Canvas { context, size in
            let count = 24
            let gap: CGFloat = 2
            let width = (size.width - gap * CGFloat(count - 1)) / CGFloat(count)
            for index in 0..<count {
                let lit = Float(index) / Float(count) < level
                let color: Color
                if !lit {
                    color = Color.primary.opacity(0.08)
                } else if index < 17 {
                    color = .green
                } else if index < 21 {
                    color = .yellow
                } else {
                    color = .red
                }
                let rect = CGRect(x: CGFloat(index) * (width + gap), y: 0, width: width, height: size.height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(color))
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Футер

struct PopoverFooter: View {
    @ObservedObject var model: AppModel
    var openSettings: (SettingsTab?) -> Void
    var transcribeFile: () -> Void
    var quit: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 2) {
                Button(action: transcribeFile) {
                    Label("Транскрибувати файл…", systemImage: "text.bubble")
                        .font(.system(size: 12))
                }
                .buttonStyle(.link)
                .padding(.leading, 6)
                Spacer()
                IconButton(systemImage: "slider.horizontal.3", help: "Налаштування  ⌘,", action: { openSettings(nil) })
                    .keyboardShortcut(",", modifiers: .command)
                IconButton(systemImage: "power", help: "Закрити програму  ⌘Q", action: quit)
                    .keyboardShortcut("q", modifiers: .command)
            }
            .padding(.top, 6)
        }
    }
}

// MARK: - Модель не обрано (етап 4)

/// Рядок-сповіщення (не картка): поки немає активної моделі, записи зберігаються лише як аудіо (REDESIGN.md §2.3).
struct ModelNotice: View {
    @ObservedObject var transcription: TranscriptionModel
    @ObservedObject var settings: AppSettings
    var openSettings: () -> Void

    var body: some View {
        if transcription.activeModel == nil {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.top, 1)
                (Text("Модель для розшифровки не обрано — записи зберігатимуться лише як аудіо. ")
                    .foregroundColor(.secondary)
                    + Text("[Обрати модель…](meetingrecorder://settings/transcription)"))
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.openURL, OpenURLAction { _ in
                        openSettings()
                        return .handled
                    })
                Spacer(minLength: 0)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.045)))
        }
    }
}
