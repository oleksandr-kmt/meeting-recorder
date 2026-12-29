import AppKit
import SwiftUI

/// Опис пункту меню. Один опис рендериться і як `NSMenu` (кнопка «⋯», вибір мікрофона),
/// і як SwiftUI `.contextMenu` (правий клік), щоб пункти не розходилися.
enum MenuItemSpec {
    case action(String, key: String = "", checked: Bool = false, action: () -> Void)
    /// Пункт із приглушеним текстом праворуч (наприклад, «large-v3-turbo   швидка»).
    case detailed(String, detail: String, enabled: Bool = true, action: () -> Void)
    /// Неактивний сірий рядок-пояснення (текст помилки, фаза розшифровки).
    case info(String)
    case submenu(String, [MenuItemSpec])
    case separator
}

/// Тримає замикання пункту меню живим (target у `NSMenuItem` — слабке посилання).
private final class MenuActionBox: NSObject {
    let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func run() { action() }
}

@MainActor
enum NativeMenu {
    static func make(_ items: [MenuItemSpec]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for spec in items { menu.addItem(item(spec)) }
        return menu
    }

    private static func item(_ spec: MenuItemSpec) -> NSMenuItem {
        switch spec {
        case let .action(title, key, checked, action):
            let item = NSMenuItem(title: title, action: #selector(MenuActionBox.run), keyEquivalent: key)
            let box = MenuActionBox(action)
            item.target = box
            item.representedObject = box
            item.state = checked ? .on : .off
            return item
        case let .detailed(title, detail, enabled, action):
            let item = NSMenuItem(title: title, action: #selector(MenuActionBox.run), keyEquivalent: "")
            item.isEnabled = enabled
            let box = MenuActionBox(action)
            item.target = box
            item.representedObject = box
            let paragraph = NSMutableParagraphStyle()
            paragraph.tabStops = [NSTextTab(textAlignment: .right, location: 230)]
            let text = NSMutableAttributedString(
                string: title, attributes: [.font: NSFont.menuFont(ofSize: 0), .paragraphStyle: paragraph])
            text.append(NSAttributedString(string: "\t" + detail, attributes: [
                .font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ]))
            item.attributedTitle = text
            return item
        case let .info(text):
            let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
            item.isEnabled = false
            return item
        case let .submenu(title, children):
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = make(children)
            return item
        case .separator:
            return .separator()
        }
    }

    /// Ті самі пункти для SwiftUI `.contextMenu`.
    @ViewBuilder
    static func swiftUI(_ items: [MenuItemSpec]) -> some View {
        ForEach(Array(items.enumerated()), id: \.offset) { _, spec in
            swiftUIItem(spec)
        }
    }

    private static func swiftUIItem(_ spec: MenuItemSpec) -> AnyView {
        switch spec {
        case let .action(title, _, checked, action):
            return AnyView(Button(checked ? "✓ \(title)" : title, action: action))
        case let .detailed(title, detail, enabled, action):
            return AnyView(Button("\(title)  —  \(detail)", action: action).disabled(!enabled))
        case let .info(text):
            return AnyView(Text(text))
        case let .submenu(title, children):
            return AnyView(Menu(title) { swiftUI(children) })
        case .separator:
            return AnyView(Divider())
        }
    }
}

/// Кнопка з довільним SwiftUI-підписом, що відкриває нативне меню під собою.
/// (SwiftUI `Menu` на macOS малює власний системний підпис і ігнорує шрифт і порядок елементів.)
struct NativeMenuButton<Label: View>: View {
    let items: () -> [MenuItemSpec]
    let help: String
    @ViewBuilder let label: () -> Label
    @State private var anchor = MenuAnchorView.Holder()

    var body: some View {
        Button {
            guard let view = anchor.view else { return }
            NativeMenu.make(items()).popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
        } label: {
            label()
        }
        .buttonStyle(.plain)
        .background(MenuAnchorView(holder: anchor))
        .help(help)
    }
}

/// Невидимий NSView — точка, від якої відкривається меню.
struct MenuAnchorView: NSViewRepresentable {
    final class Holder {
        weak var view: NSView?
    }

    final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    let holder: Holder

    func makeNSView(context: Context) -> NSView {
        let view = FlippedView()
        holder.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        holder.view = nsView
    }
}
