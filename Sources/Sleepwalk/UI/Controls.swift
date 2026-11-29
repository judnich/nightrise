import SwiftUI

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
    }
}

/// Round status icon in the panel header. Both glyphs stay in the view and crossfade (with a
/// slight scale) over separate circle backgrounds, instead of swapping the symbol name, which
/// made SwiftUI morph between unrelated glyphs and jitter.
struct StatusBadge: View {
    let active: Bool

    var body: some View {
        ZStack {
            Circle().fill(Color.primary.opacity(0.08))
            Circle().fill(Color.accentColor).opacity(active ? 1 : 0)
            Image(systemName: "moon.zzz.fill")
                .foregroundStyle(Color.secondary)
                .opacity(active ? 0 : 1)
                .scaleEffect(active ? 0.7 : 1)
            Image(systemName: "cup.and.saucer.fill")
                .foregroundStyle(Color.white)
                .opacity(active ? 1 : 0)
                .scaleEffect(active ? 1 : 0.7)
        }
        .font(.system(size: 16, weight: .semibold))
        .frame(width: 38, height: 38)
        .drawingGroup()
        .animation(.easeInOut(duration: 0.25), value: active)
    }
}

/// Compact segmented toggle styled like the chips (e.g. Presets | Custom).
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
