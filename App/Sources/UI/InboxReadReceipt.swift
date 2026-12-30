import SwiftUI

/// Only the marked message observes visibility. Long replies can exceed the reader height.
struct InboxReadReceipt: View {
    let thread: String
    let message: String
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var phase
    @State private var visible = false
    #if os(macOS)
    @State private var keyWindow = false
    #else
    private let keyWindow = true
    #endif

    var body: some View {
        let reading = visible && keyWindow && phase == .active && model.appActive && !model.inbox.needsDetail
        Color.clear
            #if os(macOS)
            .background { FileViewerWindowFocus { keyWindow = $0 } }
            #endif
            .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
            .task(id: reading) {
                guard reading else { return }
                await model.inboxMessageVisible(thread, messageId: message, foreground: true)
            }
    }
}
