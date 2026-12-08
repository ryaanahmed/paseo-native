import SwiftUI

/// Plan progress in five segments: on main, at the gate, built, running and yet to start. Built is the on-main
/// green at half strength: finished work that has not reached main, nearer done than running's blue.
struct SeatProgressBarView: View {
    let bar: SeatProgressBar

    var body: some View {
        HStack(spacing: 0) {
            Rectangle().fill(Theme.dotSuccess).frame(width: bar.onMain)
            Rectangle().fill(Theme.dotWarning).frame(width: bar.atGate)
            Rectangle().fill(Theme.dotSuccess.opacity(0.5)).frame(width: bar.built)
            Rectangle().fill(Theme.dotRunning).frame(width: bar.running)
            Rectangle().fill(Theme.borderAccent.opacity(0.5)).frame(width: bar.notStarted)
        }
        .frame(width: SeatsPage.barWidth, height: 4)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}
