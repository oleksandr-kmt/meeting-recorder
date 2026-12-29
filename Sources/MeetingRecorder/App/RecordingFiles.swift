import Foundation

/// Розкладка файлів запису на диску (REDESIGN.md §3.5):
///
///     <тека записів>/2026-12-29 14-02 Синк продукту/2026-12-29 14-02 Синк продукту.m4a
///                                                  /2026-12-29 14-02 Синк продукту.md
///
/// Кожен новий запис — у власній теці, створеній на старті. Назва = дата й час старту (завжди) + назва від
/// користувача (необов'язково). Старі записи лежать файлами в корені теки записів — їх не переносимо.
enum RecordingFiles {
    /// «2026-12-29 14-02» — незмінна частина назви.
    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm"
        return formatter.string(from: date)
    }

    /// Назва від користувача, придатна для імені файлу: без «/» і «:», без переносів, до 80 символів.
    static func sanitize(_ title: String) -> String {
        var text = title.components(separatedBy: .newlines).joined(separator: " ")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespaces)
        while text.hasPrefix(".") { text.removeFirst() } // прихований файл
        if text.count > 80 { text = String(text.prefix(80)).trimmingCharacters(in: .whitespaces) }
        return text
    }

    /// «2026-12-29 14-02» або «2026-12-29 14-02 Синк продукту».
    static func baseName(date: Date, title: String?) -> String {
        let clean = sanitize(title ?? "")
        return clean.isEmpty ? stamp(date) : "\(stamp(date)) \(clean)"
    }

    /// Створює теку нового запису й повертає шлях аудіофайлу в ній. Зайнята назва → « (2)», « (3)»…
    static func newRecording(in folder: URL, date: Date, fileExtension: String) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let base = stamp(date)
        var name = base
        var index = 2
        while manager.fileExists(atPath: folder.appendingPathComponent(name).path) {
            name = "\(base) (\(index))"
            index += 1
        }
        let directory = folder.appendingPathComponent(name, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory.appendingPathComponent("\(name).\(fileExtension)")
    }

    /// Чи лежить аудіо у власній теці запису (нова розкладка): тека називається так само, як файл.
    static func ownFolder(of audio: URL) -> URL? {
        let folder = audio.deletingLastPathComponent()
        return folder.lastPathComponent == audio.deletingPathExtension().lastPathComponent ? folder : nil
    }

    struct Renamed: Equatable {
        var audio: URL
        var transcript: URL?
    }

    /// Перейменовує запис: власну теку й усі файли в ній з тим самим іменем (або, для старого запису,
    /// лише аудіо й транскрипт). Дата й час лишаються. Нічого не змінює, якщо назва та сама.
    static func rename(audio: URL, transcript: URL?, date: Date, title: String?) throws -> Renamed {
        let manager = FileManager.default
        let oldBase = audio.deletingPathExtension().lastPathComponent
        var newBase = baseName(date: date, title: title)
        guard newBase != oldBase else { return Renamed(audio: audio, transcript: transcript) }

        if let folder = ownFolder(of: audio) {
            let parent = folder.deletingLastPathComponent()
            var index = 2
            let wanted = newBase
            while manager.fileExists(atPath: parent.appendingPathComponent(newBase).path) {
                newBase = "\(wanted) (\(index))"
                index += 1
            }
            // Спершу файли всередині (ім'я = стара назва + будь-яке розширення), потім саму теку.
            let contents = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            var moved: [(URL, URL)] = []
            do {
                for file in contents where file.deletingPathExtension().lastPathComponent == oldBase {
                    let target = folder.appendingPathComponent(newBase).appendingPathExtension(file.pathExtension)
                    try manager.moveItem(at: file, to: target)
                    moved.append((file, target))
                }
                let newFolder = parent.appendingPathComponent(newBase, isDirectory: true)
                try manager.moveItem(at: folder, to: newFolder)
                func relocate(_ url: URL) -> URL {
                    newFolder.appendingPathComponent(newBase).appendingPathExtension(url.pathExtension)
                }
                return Renamed(audio: relocate(audio), transcript: transcript.map(relocate))
            } catch {
                for (from, to) in moved.reversed() { try? manager.moveItem(at: to, to: from) }
                throw error
            }
        }

        // Старий запис у корені теки: лише аудіо й транскрипт.
        let folder = audio.deletingLastPathComponent()
        let wanted = newBase
        var index = 2
        func taken(_ base: String) -> Bool {
            manager.fileExists(atPath: folder.appendingPathComponent(base).appendingPathExtension(audio.pathExtension).path)
                || (transcript.map {
                    manager.fileExists(atPath: folder.appendingPathComponent(base).appendingPathExtension($0.pathExtension).path)
                } ?? false)
        }
        while taken(newBase) {
            newBase = "\(wanted) (\(index))"
            index += 1
        }
        let newAudio = folder.appendingPathComponent(newBase).appendingPathExtension(audio.pathExtension)
        try manager.moveItem(at: audio, to: newAudio)
        var newTranscript: URL?
        if let transcript, manager.fileExists(atPath: transcript.path) {
            let target = folder.appendingPathComponent(newBase).appendingPathExtension(transcript.pathExtension)
            do {
                try manager.moveItem(at: transcript, to: target)
            } catch {
                try? manager.moveItem(at: newAudio, to: audio)
                throw error
            }
            newTranscript = target
        }
        return Renamed(audio: newAudio, transcript: newTranscript ?? transcript)
    }

    /// Що переміщувати в Кошик для запису: власну теку цілком або окремі файли старого запису.
    static func trashTargets(audio: URL, transcript: URL?) -> [URL] {
        if let folder = ownFolder(of: audio) { return [folder] }
        return [audio, transcript].compactMap { $0 }.filter { FileManager.default.fileExists(atPath: $0.path) }
    }
}
