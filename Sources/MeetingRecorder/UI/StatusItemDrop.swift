import AppKit

/// Перетягування файлів на іконку в рядку меню (REDESIGN.md §9.3): під час наведення іконка підсвічена й під нею
/// підказка «Відпустіть — розшифрувати N файл(и)»; після відпускання — у чергу й відкривається popover.
///
/// Вікно кнопки рядка меню реєструється як ціль перетягування, а NSWindow пересилає повідомлення перетягування
/// своєму делегату — цьому об'єкту.
@MainActor
final class StatusItemDropTarget: NSObject, NSWindowDelegate, NSDraggingDestination {
    private weak var button: NSStatusBarButton?
    private let accept: ([URL]) -> Int
    private let hint = DropHintPanel()

    init(button: NSStatusBarButton, accept: @escaping ([URL]) -> Int) {
        self.button = button
        self.accept = accept
        super.init()
        button.window?.registerForDraggedTypes([.fileURL])
        button.window?.delegate = self
    }

    private func files(_ info: NSDraggingInfo) -> [URL] {
        let urls = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return TranscriptionModel.acceptable(urls)
    }

    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let count = files(sender).count
        guard count > 0, let button else { return [] }
        button.highlight(true)
        hint.show(Self.hintText(count), below: button)
        return .copy
    }

    func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        files(sender).isEmpty ? [] : .copy
    }

    func draggingExited(_ sender: NSDraggingInfo?) {
        finish()
    }

    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = files(sender)
        finish()
        guard !urls.isEmpty else { return false }
        _ = accept(urls)
        return true
    }

    func concludeDragOperation(_ sender: NSDraggingInfo?) {
        finish()
    }

    private func finish() {
        button?.highlight(false)
        hint.hide()
    }

    /// «Відпустіть — розшифрувати 1 файл» / «… 3 файли» / «… 5 файлів».
    static func hintText(_ count: Int) -> String {
        "Відпустіть — розшифрувати \(count) \(RecentRecordingsSection.plural(count, "файл", "файли", "файлів"))"
    }
}

/// Маленька темна підказка під іконкою в рядку меню.
@MainActor
private final class DropHintPanel {
    private var panel: NSPanel?
    private let label = NSTextField(labelWithString: "")

    func show(_ text: String, below button: NSStatusBarButton) {
        guard let buttonWindow = button.window else { return }
        let panel = self.panel ?? make()
        label.stringValue = text
        label.sizeToFit()
        let size = NSSize(width: label.frame.width + 20, height: label.frame.height + 10)
        let iconFrame = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        var origin = NSPoint(x: iconFrame.midX - size.width / 2, y: iconFrame.minY - size.height - 6)
        if let screen = buttonWindow.screen?.visibleFrame {
            origin.x = min(max(screen.minX + 8, origin.x), screen.maxX - size.width - 8)
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        label.frame.origin = NSPoint(x: 10, y: 5)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func make() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        let background = NSView()
        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.9).cgColor
        background.layer?.cornerRadius = 8
        label.textColor = .white
        label.font = .systemFont(ofSize: 12)
        background.addSubview(label)
        panel.contentView = background
        self.panel = panel
        return panel
    }
}
