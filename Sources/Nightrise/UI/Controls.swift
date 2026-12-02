import SwiftUI
import AppKit

/// Small uppercase section header, e.g. "KEEP AWAKE FOR".
struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.5)
            .foregroundStyle(.secondary)
    }
}

/// One Custom row: label, a − value + pill (hold to repeat), and a Start chip.
struct CustomRow: View {
    @EnvironmentObject var controller: AwakeController
    @FocusState private var focused: Bool
    let label: String
    let value: String
    let placeholder: String
    let isEditing: Bool
    let onBeginEdit: () -> Void
    let canDecrement: Bool
    let canIncrement: Bool
    let onStep: (Bool) -> Void
    let onStart: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .leading)
            HStack(spacing: 0) {
                stepButton(symbol: "minus", up: false, enabled: canDecrement && !isEditing)
                Group {
                    if isEditing {
                        TextField(placeholder, text: $controller.editText)
                            .textFieldStyle(.plain)
                            .multilineTextAlignment(.center)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .focused($focused)
                            .onSubmit { controller.commitEditing() }
                            .onExitCommand { controller.cancelEditing() }
                            .onAppear { DispatchQueue.main.async { focused = true } }
                            .onChange(of: focused) { isFocused in
                                if !isFocused && isEditing { controller.commitEditing() }
                            }
                    } else {
                        Button(action: onBeginEdit) {
                            Text(value)
                                .font(.system(size: 13, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
                        }
                        .buttonStyle(ValueButtonStyle())
                    }
                }
                .frame(maxWidth: .infinity)
                stepButton(symbol: "plus", up: true, enabled: canIncrement && !isEditing)
            }
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.07)))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(Color.accentColor.opacity(isEditing ? 0.8 : 0), lineWidth: 1.5)
            )
            Button {
                if isEditing { controller.commitEditing() }
                onStart()
            } label: { Text("Start") }
                .buttonStyle(ChipStyle())
                .frame(width: 60)
        }
    }

    @ViewBuilder
    private func stepButton(symbol: String, up: Bool, enabled: Bool) -> some View {
        let button = Button { onStep(up) } label: {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .frame(width: 28, height: 28)
        }
        .buttonStyle(StepButtonStyle())
        .disabled(!enabled)
        if #available(macOS 14.0, *) {
            button.buttonRepeatBehavior(.enabled)
        } else {
            button
        }
    }
}

/// Minimal slider: thin track, accent fill, round knob, snaps to `step`. The far left means "off".
struct SnapSlider: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let step: Int
    /// What VoiceOver calls the slider, and how it reads the current value.
    let label: String
    let valueText: String

    private let knob: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            let usable = max(geo.size.width - knob, 1)
            let fraction = CGFloat(value - range.lowerBound) / CGFloat(range.upperBound - range.lowerBound)
            let x = fraction * usable
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1)).frame(height: 4)
                    .padding(.horizontal, knob / 2)
                Capsule().fill(Color.accentColor.opacity(value == range.lowerBound ? 0 : 1))
                    .frame(width: x, height: 4)
                    .padding(.leading, knob / 2)
                // Tick marks at each step.
                HStack(spacing: 0) {
                    ForEach(0...((range.upperBound - range.lowerBound) / step), id: \.self) { i in
                        if i > 0 { Spacer(minLength: 0) }
                        Circle().fill(Color.primary.opacity(0.18)).frame(width: 2, height: 2)
                    }
                }
                .padding(.horizontal, knob / 2 - 1)
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 0.5)
                    .frame(width: knob, height: knob)
                    .offset(x: x)
            }
            .frame(height: knob)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                let f = min(max((g.location.x - knob / 2) / usable, 0), 1)
                let raw = Double(range.lowerBound) + Double(f) * Double(range.upperBound - range.lowerBound)
                let snapped = Int((raw / Double(step)).rounded()) * step
                if snapped != value { value = snapped }
            })
        }
        .frame(height: knob)
        // The slider is drawn and dragged by hand, so it is described to VoiceOver here as one
        // adjustable element that moves a step at a time.
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(valueText)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: value = min(value + step, range.upperBound)
            case .decrement: value = max(value - step, range.lowerBound)
            @unknown default: break
            }
        }
    }
}

/// The color of a timed session as its end approaches.
///
/// Normally everything keeps its usual color. Over the last half hour it shifts continuously:
/// yellow by fifteen minutes left, orange by ten, and fully red from five minutes on. The menu
/// bar item and the popup's Stay Awake section both use this, so they change together.
enum DeadlineColor {
    /// How long before the end the shift begins.
    static let window: TimeInterval = 30 * 60

    /// The time left at which the shift reaches orange.
    static let orangeAt: TimeInterval = 10 * 60

    private static let red = NSColor(srgbRed: 0.93, green: 0.22, blue: 0.18, alpha: 1)
    private static let stops: [(remaining: TimeInterval, color: NSColor?)] = [
        (30 * 60, nil),                                                         // still the usual color
        (15 * 60, NSColor(srgbRed: 0.99, green: 0.82, blue: 0.25, alpha: 1)),   // yellow
        (orangeAt, NSColor(srgbRed: 1.00, green: 0.50, blue: 0.06, alpha: 1)),   // orange
        (5 * 60, red),                                                          // fully red
        (0, red),                                                               // and red to the end
    ]

    /// The color to use with `remaining` seconds left, starting from `base` (what the element
    /// normally is). Nil when there is no deadline or it is more than half an hour away.
    static func tint(remaining: TimeInterval?, from base: NSColor) -> NSColor? {
        guard let remaining, remaining < window else { return nil }
        let r = max(0, remaining)
        for (upper, lower) in zip(stops, stops.dropFirst()) where r <= upper.remaining && r >= lower.remaining {
            let t = CGFloat((upper.remaining - r) / (upper.remaining - lower.remaining))
            return blend(upper.color ?? base, lower.color ?? base, t)
        }
        return stops.last?.color
    }

    /// The progress bar's color for the ordinary part of a session. (The menu bar item and the
    /// text stay in their plain color there instead, so they don't draw the eye.)
    static let sessionBlue = NSColor(srgbRed: 0.25, green: 0.56, blue: 0.98, alpha: 1)

    /// The same shift laid along a session `total` seconds long, for the progress bar: blue
    /// until half an hour from the end, then yellow, orange and red at exactly the moments the
    /// menu bar item and the text reach them. In a long session the warm part is a short stretch
    /// at the right-hand end; in one shorter than half an hour it is the whole bar.
    static func gradient(total: TimeInterval) -> Gradient {
        guard total > 0 else { return Gradient(colors: [Color(nsColor: sessionBlue)]) }
        func color(_ remaining: TimeInterval) -> Color { Color(nsColor: tint(remaining: remaining, from: sessionBlue) ?? sessionBlue) }
        var out = [Gradient.Stop(color: color(total), location: 0)]
        for stop in stops where stop.remaining < total {
            out.append(Gradient.Stop(color: color(stop.remaining), location: CGFloat(1 - stop.remaining / total)))
        }
        return Gradient(stops: out)
    }

    private static func blend(_ a: NSColor, _ b: NSColor, _ t: CGFloat) -> NSColor {
        guard let a = a.usingColorSpace(.sRGB), let b = b.usingColorSpace(.sRGB) else { return b }
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * t }
        return NSColor(srgbRed: mix(a.redComponent, b.redComponent), green: mix(a.greenComponent, b.greenComponent),
                       blue: mix(a.blueComponent, b.blueComponent), alpha: mix(a.alphaComponent, b.alphaComponent))
    }
}

/// The Stay Awake icon in the popup: a plain cup when off, a steaming cup when on.
struct StatusBadge: View {
    let active: Bool
    /// The cup's color while on: the usual text color, or the deadline color near the end.
    var activeColor: Color = .primary

    var body: some View {
        // No backing circle: the cup stands on its own, gray when off and in the text color,
        // steaming, when on. One cup throughout: its color shifts and the steam fades in, so
        // nothing dims in between as it would if two icons cross-faded.
        CupIconView(steaming: active)
            .foregroundColor(active ? activeColor : Color.secondary)
            .frame(width: 34, height: 34)
            .drawingGroup()
            .animation(.easeInOut(duration: 0.25), value: active)
    }
}

struct SegmentedPill: View {
    let options: [String]
    @Binding var selection: Int

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { i in
                Button { selection = i } label: {
                    Text(options[i])
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 9)
                        .frame(height: 20)
                }
                .buttonStyle(SegmentStyle(selected: selection == i))
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
    }
}
