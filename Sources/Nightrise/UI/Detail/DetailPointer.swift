import SwiftUI

/// Where the pointer is. Kept apart from `DetailModel` so that moving the pointer redraws only
/// the crosshair and the readouts, leaving the plots alone.
@MainActor
final class DetailPointer: ObservableObject {
    let readout = DetailReadout()
    /// How far across the plots the pointer is, from 0 at the left edge to 1 at the right.
    /// The moment under it comes from the view (`DetailModel.time(at:)`), so a still pointer
    /// stays under the crosshair while the view follows the present.
    @Published var hover: Double? {
        didSet {
            if hover == nil { readout.fraction = nil; return }
            guard !readoutPending, !settle.isPending else { return }
            readoutPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30) { [weak self] in
                guard let self else { return }
                self.readoutPending = false
                if self.readout.fraction != self.hover { self.readout.fraction = self.hover }
            }
        }
    }
    /// A stretch being dragged out, to zoom into.
    @Published var selection: (from: Double, to: Double)?

    private var readoutPending = false
    private let settle = Debounce()

    /// The view moved under the pointer, which is at `fraction`. The crosshair follows at
    /// once; the readouts wait until the scrolling stops.
    func scrolled(to fraction: Double?) {
        settle.schedule { [weak self] in
            guard let self else { return }
            // Assigned even when the pointer hasn't moved: the moment under it has.
            self.readout.fraction = self.hover
        }
        hover = fraction
    }
}

/// The place the readouts show: the pointer's, followed 30 times a second at most.
final class DetailReadout: ObservableObject {
    @Published var fraction: Double?
}
