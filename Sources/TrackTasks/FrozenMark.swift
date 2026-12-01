import SwiftUI
import TrackTasksCore

/// Frozen looks the same everywhere: light blue, a snowflake, the word and a dashed outline, so colour isn't the only sign.
enum FrozenLook {
    static let color = Color(red: 0.30, green: 0.68, blue: 0.98)
}

struct FrozenBadge: View {
    var body: some View {
        Label(Freeze.badge, systemImage: "snowflake")
            .font(.caption.weight(.medium))
            .foregroundStyle(FrozenLook.color)
            .help("Фоновые агенты не выполняют задачу, пока её не разморозят")
    }
}

extension View {
    func frozenLook(_ on: Bool, radius: CGFloat) -> some View {
        background { if on { RoundedRectangle(cornerRadius: radius).fill(FrozenLook.color.opacity(0.16)) } }
            .overlay {
                if on { RoundedRectangle(cornerRadius: radius).strokeBorder(FrozenLook.color, style: StrokeStyle(lineWidth: 1.5, dash: [5, 3])) }
            }
            .accessibilityValue(on ? Freeze.badge : "")
    }
}
