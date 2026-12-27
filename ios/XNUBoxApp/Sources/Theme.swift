import SwiftUI

/// Строгая чёрно-белая OLED-палитра XNUBox (Swiss / Linear monochrome).
/// Никаких цветных акцентов, градиентов или свечений.
enum XNUTheme {
    static let black = Color(red: 0, green: 0, blue: 0)                        // #000000
    static let surface = Color(red: 12 / 255, green: 12 / 255, blue: 12 / 255) // #0C0C0C
    static let elevated = Color(red: 20 / 255, green: 20 / 255, blue: 20 / 255) // #141414
    static let hairline = Color.white.opacity(0.14)                             // ~#262626
    static let white = Color.white                                              // #FFFFFF
    static let secondary = Color(red: 142 / 255, green: 142 / 255, blue: 142 / 255) // #8E8E8E
    static let muted = Color(red: 85 / 255, green: 85 / 255, blue: 85 / 255)   // #555555

    static let pagePadding: CGFloat = 16
    static let blockSpacing: CGFloat = 12
    static let cardPadding: CGFloat = 12
    static let cardRadius: CGFloat = 10
    static let controlRadius: CGFloat = 6
    static let rowHeight: CGFloat = 48
}

enum MonoStatusKind {
    case on
    case off
    case warn
    case error

    var symbol: String {
        switch self {
        case .on: return "●"
        case .off: return "○"
        case .warn: return "▲"
        case .error: return "×"
        }
    }

    var defaultLabel: String {
        switch self {
        case .on: return "ON"
        case .off: return "OFF"
        case .warn: return "WARN"
        case .error: return "ERR"
        }
    }

    var foreground: Color {
        switch self {
        case .on, .warn, .error:
            return XNUTheme.white
        case .off:
            return XNUTheme.secondary
        }
    }
}

struct MonoStatusBadge: View {
    let kind: MonoStatusKind
    let label: String?

    init(_ kind: MonoStatusKind, label: String? = nil) {
        self.kind = kind
        self.label = label
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(kind.symbol)
            Text(label ?? kind.defaultLabel)
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .foregroundStyle(kind.foreground)
        .lineLimit(1)
    }
}

struct XNUCardModifier: ViewModifier {
    var padding: CGFloat = XNUTheme.cardPadding
    var fill: Color = XNUTheme.surface

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(fill)
            .clipShape(RoundedRectangle(cornerRadius: XNUTheme.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: XNUTheme.cardRadius, style: .continuous)
                    .strokeBorder(XNUTheme.hairline, lineWidth: 0.5)
            )
    }
}

extension View {
    func xnuCard(padding: CGFloat = XNUTheme.cardPadding, fill: Color = XNUTheme.surface) -> some View {
        modifier(XNUCardModifier(padding: padding, fill: fill))
    }
}

struct MonoPrimaryButtonStyle: ButtonStyle {
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11 : 13, weight: .semibold, design: .monospaced))
            .foregroundStyle(XNUTheme.black)
            .padding(.horizontal, compact ? 10 : 14)
            .frame(height: compact ? 30 : 40)
            .background(configuration.isPressed ? XNUTheme.secondary : XNUTheme.white)
            .clipShape(RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous))
    }
}

struct MonoSecondaryButtonStyle: ButtonStyle {
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11 : 13, weight: .medium, design: .monospaced))
            .foregroundStyle(XNUTheme.white)
            .padding(.horizontal, compact ? 10 : 14)
            .frame(height: compact ? 30 : 40)
            .background(configuration.isPressed ? XNUTheme.elevated : XNUTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous)
                    .strokeBorder(XNUTheme.hairline, lineWidth: 0.5)
            )
    }
}
