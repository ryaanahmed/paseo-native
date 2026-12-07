import SwiftUI

/// Plan progress in four segments: on main, at the gate, running and yet to start.
struct SeatProgressBarView: View {
    let bar: SeatProgressBar

    var body: some View {
        HStack(spacing: 0) {
            Rectangle().fill(Theme.dotSuccess).frame(width: bar.onMain)
            Rectangle().fill(Theme.dotWarning).frame(width: bar.atGate)
            Rectangle().fill(Theme.dotRunning).frame(width: bar.running)
            Rectangle().fill(Theme.borderAccent.opacity(0.5)).frame(width: bar.notStarted)
        }
        .frame(width: SeatsPage.barWidth, height: 4)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}
