import SwiftUI

enum XNUTheme {
    static let obsidian = Color(red: 9.0 / 255.0, green: 9.0 / 255.0, blue: 11.0 / 255.0) // #09090B
    static let surface = Color(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 22.0 / 255.0)  // #111116
    static let surfaceElevated = Color(red: 24.0 / 255.0, green: 24.0 / 255.0, blue: 31.0 / 255.0)
    static let hairline = Color.white.opacity(0.08)

    static let cyan = Color(red: 34.0 / 255.0, green: 211.0 / 255.0, blue: 238.0 / 255.0)   // #22D3EE
    static let mint = Color(red: 52.0 / 255.0, green: 211.0 / 255.0, blue: 153.0 / 255.0)   // #34D399
    static let amber = Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)  // #FBBF24
    static let coral = Color(red: 251.0 / 255.0, green: 113.0 / 255.0, blue: 133.0 / 255.0) // #FB7185

    static let textPrimary = Color(white: 0.95)
    static let textMuted = Color(white: 0.60)
}

struct GlassPanelModifier: ViewModifier {
    var cornerRadius: CGFloat = 14
    var accentBorder: Color? = nil

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(XNUTheme.surface.opacity(0.72))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(accentBorder ?? XNUTheme.hairline, lineWidth: 1)
            )
    }
}

extension View {
    func xnuGlass(cornerRadius: CGFloat = 14, border: Color? = nil) -> some View {
        modifier(GlassPanelModifier(cornerRadius: cornerRadius, accentBorder: border))
    }
}

struct StatusChip: View {
    let label: String
    let value: String
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(XNUTheme.textMuted)
            Text(value)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(tint)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule(style: .continuous)
                .fill(tint.opacity(0.10))
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(tint.opacity(0.28), lineWidth: 0.75)
                )
        )
    }
}
