import SwiftUI

/// Hover tracking without `@State` (which needs Xcode's macro plugin); `@StateObject` is fine.
final class HoverModel: ObservableObject {
    /// Debug: render every hoverable in its hover state (used by --render-previews).
    nonisolated(unsafe) static var forceHover = false
    @Published var isHovering = HoverModel.forceHover
}

/// Wraps any content and hands it the current hover state.
struct Hovering<Content: View>: View {
    @StateObject private var model = HoverModel()
    let content: (Bool) -> Content

    init(@ViewBuilder _ content: @escaping (Bool) -> Content) { self.content = content }

    var body: some View {
        content(model.isHovering)
            .onHover { inside in
                withAnimation(.easeOut(duration: 0.12)) { model.isHovering = inside }
            }
    }
}

/// The rounded chips used for presets, extend buttons, and Start. `prominent` fills it with the
/// accent color (the running ∞ preset).
struct ChipStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        Hovering { hovering in
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .frame(maxWidth: .infinity, minHeight: 28)
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(fill(pressed: configuration.isPressed, hovering: hovering))
                )
                .brightness(prominent && hovering && !configuration.isPressed ? 0.06 : 0)
                .opacity(prominent && configuration.isPressed ? 0.8 : 1)
                .contentShape(Rectangle())
        }
    }

    private func fill(pressed: Bool, hovering: Bool) -> Color {
        prominent ? .accentColor : Color.primary.opacity(pressed ? 0.16 : hovering ? 0.11 : 0.07)
    }
}

/// Plain text/icon button that brightens from secondary to primary on hover.
struct SubtleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Hovering { hovering in
            configuration.label
                .foregroundStyle(hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .opacity(configuration.isPressed ? 0.6 : 1)
                .contentShape(Rectangle())
        }
    }
}

/// Shows a soft rounded highlight behind the label on hover (used for the Settings back button).
struct HighlightButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Hovering { hovering in
            configuration.label
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : hovering ? 0.07 : 0))
                )
                .padding(.horizontal, -6)
                .padding(.vertical, -3)
                .contentShape(Rectangle())
        }
    }
}

/// The settings summary card: lifts slightly on hover so it reads as clickable.
struct CardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Hovering { hovering in
            configuration.label
                .background(
                    RoundedRectangle(cornerRadius: 9)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.11 : hovering ? 0.08 : 0.045))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(Color.primary.opacity(hovering ? 0.1 : 0), lineWidth: 0.5)
                )
                .environment(\.cardHovered, hovering)
                .contentShape(RoundedRectangle(cornerRadius: 9))
        }
    }
}

private struct CardHoveredKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var cardHovered: Bool {
        get { self[CardHoveredKey.self] }
        set { self[CardHoveredKey.self] = newValue }
    }
}

/// The clickable value in a Custom pill: a faint highlight on hover hints that it's editable.
struct ValueButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Hovering { hovering in
            configuration.label
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.1 : hovering ? 0.06 : 0))
                        .padding(.vertical, 3)
                )
                .contentShape(Rectangle())
        }
    }
}

/// The − / + buttons in a Custom pill.
struct StepButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        Hovering { hovering in
            configuration.label
                .foregroundStyle(isEnabled ? (hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)) : AnyShapeStyle(.quaternary))
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : hovering && isEnabled ? 0.07 : 0))
                        .padding(2)
                )
                .contentShape(Rectangle())
        }
    }
}

/// One option in a `SegmentedPill`.
struct SegmentStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        Hovering { hovering in
            configuration.label
                .foregroundStyle(selected || hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .background(
                    Capsule().fill(selected ? Color.primary.opacity(0.14)
                                   : Color.primary.opacity(hovering ? 0.06 : 0))
                )
                .contentShape(Capsule())
        }
    }
}
