import AppKit
import UserNotifications

/// Системні сповіщення про готовність транскриптів.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    enum Category: String {
        case done = "transcript.done"
        case incomplete = "transcript.incomplete"
        case failed = "transcript.failed"
        case batch = "transcript.batch"
        /// Джерело не записується під час запису.
        case source = "recording.source"
    }

    private enum Action {
        static let reveal = "reveal"
        static let retry = "retry"
    }

    private enum Key {
        static let transcript = "transcript"
        static let audio = "audio"
        static let folder = "folder"
    }

    /// Повторна розшифровка файлу (кнопка «Спробувати ще раз» у сповіщенні).
    var onRetry: ((URL) -> Void)?
    /// Клік по сповіщенню з аудіо — відкрити вікно записів на ньому.
    var onOpenRecord: ((URL) -> Void)?

    private var center: UNUserNotificationCenter { .current() }

    func setUp() {
        center.delegate = self
        let reveal = UNNotificationAction(identifier: Action.reveal, title: "Показати у Finder")
        let retry = UNNotificationAction(identifier: Action.retry, title: "Спробувати ще раз")
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Category.done.rawValue, actions: [reveal], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.incomplete.rawValue, actions: [retry, reveal],
                                   intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.failed.rawValue, actions: [retry], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.batch.rawValue, actions: [], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.source.rawValue, actions: [], intentIdentifiers: []),
        ])
    }

    func status() async -> UNAuthorizationStatus {
        await center.notificationSettings().authorizationStatus
    }

    /// Запитує дозвіл лише один раз — коли він ще не визначений.
    func requestIfNeeded() async {
        guard await status() == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    func post(title: String, body: String, category: Category, sound: Bool,
              transcript: URL? = nil, audio: URL? = nil, folder: URL? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = category.rawValue
        if sound { content.sound = .default }
        var info: [String: String] = [:]
        if let transcript { info[Key.transcript] = transcript.path }
        if let audio { info[Key.audio] = audio.path }
        if let folder { info[Key.folder] = folder.path }
        content.userInfo = info
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(request) { error in
            if let error { NSLog("MeetingRecorder: сповіщення не показано: \(error.localizedDescription)") }
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Показувати банер, навіть якщо програма зараз активна (наприклад, відкрито меню).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler:
                                            @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let transcript = (info[Key.transcript] as? String).map { URL(fileURLWithPath: $0) }
        let audio = (info[Key.audio] as? String).map { URL(fileURLWithPath: $0) }
        let folder = (info[Key.folder] as? String).map { URL(fileURLWithPath: $0, isDirectory: true) }
        let action = response.actionIdentifier
        Task { @MainActor in
            switch action {
            case Action.retry:
                if let audio { Notifier.shared.onRetry?(audio) }
            case Action.reveal:
                if let target = transcript ?? audio {
                    NSWorkspace.shared.activateFileViewerSelecting([target])
                }
            case UNNotificationDefaultActionIdentifier:
                // Клік по сповіщенню про запис — вікно записів на ньому (REDESIGN.md §9.2).
                if let audio, let open = Notifier.shared.onOpenRecord {
                    open(audio)
                } else if let transcript, FileManager.default.fileExists(atPath: transcript.path) {
                    NSWorkspace.shared.open(transcript)
                } else if let folder {
                    NSWorkspace.shared.open(folder)
                }
            default:
                break
            }
            completionHandler()
        }
    }
}
