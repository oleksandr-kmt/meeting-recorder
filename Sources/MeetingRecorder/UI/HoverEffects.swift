import AppKit
import SwiftUI

/// Ховер для активних елементів (REDESIGN.md §9.1): тло темнішає й курсор — «рука», щоб було видно, що на
/// це можна натиснути. Неактивний елемент (`enabled: false`) лишає звичайне тло й курсор.
struct HoverBackground: ViewModifier {
    var cornerRadius: CGFloat
    /// Тло без наведення (частка `primary`).
    var idle: Double = 0
    /// Тло під курсором.
    var hover: Double = 0.08
    var enabled: Bool = true
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(hovering && enabled ? hover : idle)))
            .onHover { inside in
                guard enabled else { return }
                hovering = inside
                inside ? NSCursor.pointingHand.push() : NSCursor.pop()
            }
            .onDisappear {
                if hovering { NSCursor.pop() }
                hovering = false
            }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

/// Лише курсор-«рука» (для смуги плеєра, кнопок зі своїм тлом).
struct PointingCursor: ViewModifier {
    var enabled: Bool = true
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                guard enabled else { return }
                hovering = inside
                inside ? NSCursor.pointingHand.push() : NSCursor.pop()
            }
            .onDisappear {
                if hovering { NSCursor.pop() }
                hovering = false
            }
    }
}

extension View {
    func hoverBackground(cornerRadius: CGFloat = 7, idle: Double = 0, hover: Double = 0.08,
                         enabled: Bool = true) -> some View {
        modifier(HoverBackground(cornerRadius: cornerRadius, idle: idle, hover: hover, enabled: enabled))
    }

    func pointingCursor(_ enabled: Bool = true) -> some View {
        modifier(PointingCursor(enabled: enabled))
    }
}
