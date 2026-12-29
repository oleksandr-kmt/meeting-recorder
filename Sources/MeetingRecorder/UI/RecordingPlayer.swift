import AVFoundation
import SwiftUI

/// Відтворення запису у вікні записів (REDESIGN.md §9.1, етап 7в). Один плеєр на обраний запис.
@MainActor
final class RecordingPlayer: ObservableObject {
    @Published private(set) var isPlaying = false
    /// Поточна позиція, с.
    @Published private(set) var time: Double = 0
    @Published private(set) var duration: Double = 0
    /// Чи вже щось відтворювали (до того поточний абзац не підсвічується).
    @Published private(set) var started = false
    @Published var rate: Float = 1 { didSet { player?.rate = rate } }
    /// Гучність 0…1; запам'ятовується між записами й запусками.
    @Published var volume: Float = RecordingPlayer.storedVolume {
        didSet {
            player?.volume = volume
            UserDefaults.standard.set(Double(volume), forKey: "playerVolume")
        }
    }
    /// Лічильник явних переходів (смуга, абзац): вікно прокручує текст до поточного абзацу.
    @Published private(set) var seekCount = 0

    private static var storedVolume: Float {
        let value = UserDefaults.standard.object(forKey: "playerVolume") as? Double
        return Float(value ?? 1)
    }

    static let rates: [Float] = [1, 1.25, 1.5, 2]

    private var player: AVAudioPlayer?
    private var timer: Timer?

    var isAvailable: Bool { player != nil }

    func load(_ url: URL) {
        stop()
        guard FileManager.default.fileExists(atPath: url.path),
              let player = try? AVAudioPlayer(contentsOf: url) else {
            self.player = nil
            duration = 0
            return
        }
        player.enableRate = true
        player.rate = rate
        player.volume = volume
        player.prepareToPlay()
        self.player = player
        duration = player.duration
        time = 0
        started = false
    }

    func toggle() {
        isPlaying ? pause() : play()
    }

    func play() {
        guard let player else { return }
        if player.currentTime >= player.duration - 0.05 { player.currentTime = 0 }
        player.play()
        isPlaying = true
        started = true
        startTimer()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        timer?.invalidate()
        timer = nil
        syncTime()
    }

    /// Перейти на `seconds`; `play` — одразу відтворювати; `reveal` — прокрутити текст до цього місця
    /// (смуга — так; клік по абзацу — ні, він і так на екрані).
    func seek(to seconds: Double, play: Bool = false, reveal: Bool = true) {
        guard let player else { return }
        // Рівно на кінці AVAudioPlayer скидає позицію на 0 — ставимо трохи раніше.
        player.currentTime = min(max(0, seconds), max(0, player.duration - 0.05))
        started = true
        if reveal { seekCount += 1 }
        syncTime()
        if play && !isPlaying { self.play() }
    }

    /// Перемотка відносно поточної позиції (стрілки: ±5 с, з ⇧ — ±15 с).
    func skip(_ seconds: Double) {
        guard player != nil else { return }
        seek(to: time + seconds)
    }

    func stop() {
        player?.stop()
        isPlaying = false
        timer?.invalidate()
        timer = nil
    }

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncTime() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func syncTime() {
        guard let player else { return }
        time = player.currentTime
        if isPlaying && !player.isPlaying {
            // Дійшли до кінця.
            isPlaying = false
            timer?.invalidate()
            timer = nil
        }
    }

    /// «1×», «1,25×».
    static func rateLabel(_ rate: Float) -> String {
        let text = rate == rate.rounded() ? String(format: "%.0f", rate) : String(format: "%g", rate)
        return text.replacingOccurrences(of: ".", with: ",") + "×"
    }

    /// «4:05», «1:02:10».
    static func clock(_ seconds: Double) -> String {
        let total = Int(max(0, seconds).rounded(.down))
        let h = total / 3600, m = total / 60 % 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// Смуга плеєра: відрізки кольорами спікерів (з таймкодів абзаців), повзунок, клік / перетягування — перехід.
struct SpeakerLane: View {
    struct Segment: Equatable {
        var start: Double
        var end: Double
        var color: Color
    }

    let segments: [Segment]
    let duration: Double
    let time: Double
    var seek: (Double) -> Void
    /// Позиція курсора над смугою — підказка «куди перейде» (час над курсором).
    @State private var hoverX: CGFloat?

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let total = max(duration, 1)
            ZStack(alignment: .leading) {
                // Доріжка й відрізки спікерів — одним Canvas, обрізаним по капсулі доріжки.
                Canvas { context, size in
                    let track = Path(roundedRect: CGRect(x: 0, y: (size.height - 6) / 2, width: size.width, height: 6),
                                     cornerRadius: 3)
                    context.fill(track, with: .color(.primary.opacity(0.1)))
                    context.clip(to: track)
                    for segment in segments {
                        let x = CGFloat(segment.start / total) * size.width
                        let w = max(1, CGFloat((segment.end - segment.start) / total) * size.width)
                        context.fill(Path(CGRect(x: x, y: 0, width: w, height: size.height)),
                                     with: .color(segment.color))
                    }
                }
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.primary)
                    .frame(width: 2, height: 20)
                    .offset(x: min(width - 2, CGFloat(time / total) * width))
            }
            .frame(height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                seek(Double(min(max(0, value.location.x / width), 1)) * duration)
            })
            .onContinuousHover { phase in
                switch phase {
                case let .active(location): hoverX = location.x
                case .ended: hoverX = nil
                }
            }
            .pointingCursor(duration > 0)
            .overlay(alignment: .topLeading) {
                if let x = hoverX, duration > 0 {
                    let at = Double(min(max(0, x / width), 1)) * duration
                    Text(RecordingPlayer.clock(at))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.75)))
                        .fixedSize()
                        .offset(x: min(max(0, x - 22), width - 44), y: -20)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(height: 28)
        .accessibilityElement()
        .accessibilityLabel("Позиція відтворення")
        .accessibilityValue(RecordingPlayer.clock(time))
        .accessibilityAdjustableAction { direction in
            seek(time + (direction == .increment ? 10 : -10))
        }
    }

    /// Відрізки з абзаців: абзац звучить до початку наступного (останній — до кінця запису).
    static func segments(_ document: TranscriptDocument?, duration: Double) -> [Segment] {
        guard let document else { return [] }
        let speakers = document.speakers(duration: duration)
        let index = Dictionary(uniqueKeysWithValues: speakers.map { ($0.name, $0.index) })
        let paragraphs = document.paragraphs
        return paragraphs.enumerated().compactMap { i, p in
            guard let name = p.speaker, let colorIndex = index[name], speakers.count > 1 else { return nil }
            let end = i + 1 < paragraphs.count ? paragraphs[i + 1].time : duration
            guard end > p.time else { return nil }
            return Segment(start: p.time, end: end, color: SpeakerPalette.color(colorIndex))
        }
    }
}

/// Панель плеєра внизу вікна.
struct PlayerBar: View {
    @ObservedObject var player: RecordingPlayer
    let segments: [SpeakerLane.Segment]
    /// Тривалість з історії: смуга й час кінця видно й до завантаження аудіо (або коли файлу немає).
    var fallbackDuration: Double = 0
    /// Пробіл — ▶ / пауза; вимикається, поки редагується назва.
    var spaceEnabled: Bool

    private var total: Double { player.duration > 0 ? player.duration : fallbackDuration }
    @State private var playHover = false

    var body: some View {
        HStack(spacing: 14) {
            Button(action: player.toggle) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .windowBackgroundColor))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.primary))
            }
            .buttonStyle(.plain)
            .pointingCursor()
            .opacity(playHover ? 0.82 : 1)
            .onHover { playHover = $0 }
            .keyboardShortcut(spaceEnabled ? KeyboardShortcut(.space, modifiers: []) : nil)
            .help((player.isPlaying ? "Пауза  ␣" : "Відтворити  ␣") + " · ← → — 5 с, ⇧← ⇧→ — 15 с")
            .accessibilityLabel(player.isPlaying ? "Пауза" : "Відтворити")
            Text(RecordingPlayer.clock(player.time))
                .font(.system(size: 12))
                .monospacedDigit()
                .frame(width: 58, alignment: .leading)
            SpeakerLane(segments: segments, duration: total, time: player.time) { player.seek(to: $0) }
            Text(RecordingPlayer.clock(total))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .trailing)
            VolumeControl(volume: $player.volume)
            Menu {
                ForEach(RecordingPlayer.rates, id: \.self) { rate in
                    Button((player.rate == rate ? "✓ " : "") + RecordingPlayer.rateLabel(rate)) { player.rate = rate }
                }
            } label: {
                Text(RecordingPlayer.rateLabel(player.rate))
                    .font(.system(size: 12))
                    .monospacedDigit()
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Швидкість відтворення")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 10)
        .disabled(!player.isAvailable)
        .opacity(player.isAvailable ? 1 : 0.5)
    }
}

/// Гучність: іконка (клік — вимкнути / повернути звук) і повзунок.
struct VolumeControl: View {
    @Binding var volume: Float
    @State private var beforeMute: Float = 1

    var body: some View {
        HStack(spacing: 6) {
            Button {
                if volume > 0 {
                    beforeMute = volume
                    volume = 0
                } else {
                    volume = beforeMute > 0 ? beforeMute : 1
                }
            } label: {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverBackground(cornerRadius: 6)
            .help(volume > 0 ? "Вимкнути звук" : "Увімкнути звук")
            .accessibilityLabel(volume > 0 ? "Вимкнути звук" : "Увімкнути звук")
            Slider(value: Binding(get: { Double(volume) }, set: { volume = Float($0) }), in: 0...1)
                .controlSize(.mini)
                .frame(width: 80)
                .help("Гучність")
                .accessibilityLabel("Гучність")
        }
    }

    private var icon: String {
        switch volume {
        case 0: return "speaker.slash.fill"
        case ..<0.34: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }
}
