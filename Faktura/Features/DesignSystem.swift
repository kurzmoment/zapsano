import FakturaCore
import SwiftUI

enum Desk {
    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
                return NSColor(
                    srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                    blue: CGFloat(hex & 255) / 255, alpha: 1)
            })
    }

    static let accent = adaptive(0x5049cc, 0xaaa6ff)
    static let primary = adaptive(0x554ed2, 0x655de3)
    static let canvas = adaptive(0xffffff, 0x191a1e)
    static let surface = adaptive(0xffffff, 0x1e1f24)
    static let sidebar = adaptive(0xf7f8fa, 0x141519)
    static let raised = adaptive(0xf8f9fb, 0x24252b)
    static let selection = adaptive(0xe9eaf0, 0x2a2b33)
    static let line = adaptive(0xe5e6eb, 0x303138)
    static let controlLine = adaptive(0xd7d8df, 0x43444e)
    static let muted = adaptive(0x636673, 0xa2a4b0)
    static let warning = adaptive(0xb24b22, 0xff986d)
    static let success = adaptive(0x188264, 0x58c6a0)
    static let radius: CGFloat = 9
}

extension View {
    func deskPanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: Desk.radius)
        return background(Desk.surface).clipShape(shape).overlay(shape.strokeBorder(Desk.line))
    }

    func deskColumnTitles() -> some View {
        font(.system(size: 12, weight: .medium)).foregroundStyle(Desk.muted)
            .padding(.horizontal, 16).frame(height: 36).background(Desk.raised)
    }
}

struct DeskRowButton: ButtonStyle {
    @State private var hovering = false
    @Environment(\.isFocused) private var focused
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle())
            .background((configuration.isPressed || focused) ? Desk.selection : (hovering ? Desk.raised : .clear))
            .onHover { hovering = $0 }
    }
}

struct DeskTabs<T: Hashable>: View {
    let values: [T]
    @Binding var selection: T
    let label: (T) -> String
    var body: some View {
        HStack(spacing: 4) {
            ForEach(values, id: \.self) { value in
                let selected = selection == value
                Button {
                    if !selected { selection = value }
                } label: {
                    Text(label(value)).font(.system(size: 12, weight: .medium)).lineLimit(1)
                        .padding(.horizontal, 10).frame(height: 29)
                        .foregroundStyle(selected ? Color.primary : Desk.muted)
                        .background(selected ? Desk.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

struct DeskPrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 12).frame(minHeight: 32)
            .foregroundStyle(enabled ? Color.white : Desk.muted)
            .background(
                enabled ? Desk.primary.opacity(configuration.isPressed ? 0.8 : 1) : Desk.selection,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(focused ? Desk.accent : .clear, lineWidth: 2))
    }
}
struct DeskSecondaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 12).frame(minHeight: 32)
            .foregroundStyle(enabled ? Color.primary : Desk.muted)
            .background(configuration.isPressed ? Desk.selection : Desk.surface, in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6).stroke(focused ? Desk.accent : Desk.controlLine, lineWidth: focused ? 2 : 1))
    }
}
struct DeskCard<Content: View>: View {
    let title: String
    var subtitle: String = ""
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !title.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    if !subtitle.isEmpty { Text(subtitle).font(.system(size: 12)).foregroundStyle(Desk.muted) }
                }
            }
            content
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            .deskPanel()
    }
}
struct DeskField: View {
    let label: String
    @Binding var text: String
    var placeholder = ""
    var multiline = false
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 12, weight: .medium)).foregroundStyle(Desk.muted)
            TextField(placeholder, text: $text, axis: multiline ? .vertical : .horizontal)
                .lineLimit(multiline ? 2...3 : 1...1).textFieldStyle(.plain).focused($focused)
                .font(.system(size: 13)).padding(.horizontal, 10).padding(.vertical, 7)
                .background(Desk.surface, in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6).stroke(focused ? Desk.accent : Desk.controlLine, lineWidth: focused ? 2 : 1)
                )
                .accessibilityLabel(label)
        }
    }
}
struct DeskSearchField: View {
    @FocusState private var focused: Bool
    let placeholder: String
    @Binding var text: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Desk.muted)
            TextField(placeholder, text: $text).focused($focused).textFieldStyle(.plain).accessibilityLabel(placeholder)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Desk.muted)
                }
                .buttonStyle(.plain).help("Vymazat hledání").accessibilityLabel("Vymazat hledání")
            }
        }.font(.system(size: 12)).padding(.horizontal, 10).frame(height: 32)
            .background(Desk.surface, in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6).stroke(focused ? Desk.accent : Desk.controlLine, lineWidth: focused ? 2 : 1)
            )
            .background { Button("Hledat") { focused = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true) }
    }
}
struct DeskHeading: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 21, weight: .semibold)).tracking(-0.45).accessibilityAddTraits(.isHeader)
            if !subtitle.isEmpty { Text(subtitle).font(.system(size: 12)).foregroundStyle(Desk.muted) }
        }
    }
}
struct StatusBadge: View {
    let label: String
    var color: Color = Desk.muted
    var icon = "circle.dashed"
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(color).font(.system(size: 13, weight: .medium))
            Text(label).font(.system(size: 12))
        }.fixedSize().accessibilityElement(children: .ignore).accessibilityLabel(label)
    }
}

extension IssuedInvoice {
    func isPastDue(at date: Date = Date()) -> Bool {
        dueDate.date() < Calendar.current.startOfDay(for: date)
    }
    func paymentBadge(remaining: Decimal) -> StatusBadge {
        if remaining == 0 { return StatusBadge(label: "Uhrazeno", color: Desk.success, icon: "checkmark.circle.fill") }
        if isPastDue() { return StatusBadge(label: "Po splatnosti", color: Desk.warning, icon: "exclamationmark.circle.fill") }
        if remaining < total { return StatusBadge(label: "Část uhrazena", color: Desk.accent, icon: "circle.lefthalf.filled") }
        return StatusBadge(label: "Neuhrazeno", color: Desk.accent, icon: "circle")
    }
}
