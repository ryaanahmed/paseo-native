import SwiftUI

struct TimelineFollowGeometry: Equatable {
    var offset: CGFloat
    var height: CGFloat
    /// The container's height. SwiftUI already leaves the composer's bottom inset out of it: at the bottom,
    /// `height - offset == viewport` whatever the inset.
    var viewport: CGFloat

    var nearBottom: Bool { height - offset - viewport < 32 }

    func following(after old: Self, wasFollowing: Bool, userDriven: Bool) -> Bool {
        // 内容增高不是离开底部的用户意图；只有实际向上移动才取消跟随。
        guard userDriven else { return wasFollowing }
        if nearBottom { return true }
        if offset < old.offset { return false }
        return wasFollowing
    }

    init(offset: CGFloat, height: CGFloat, viewport: CGFloat) {
        self.offset = offset; self.height = height; self.viewport = viewport
    }

    init(_ geometry: ScrollGeometry) {
        self.init(offset: geometry.contentOffset.y, height: geometry.contentSize.height,
                  viewport: geometry.containerSize.height)
    }
}

/// 跟随意图独立于瞬时底部距离，避免内容重排抢先关闭 sizeChanges 的底部锚点。
struct TimelineBottomFollow: ViewModifier {
    @Binding var following: Bool
    @Binding var position: ScrollPosition
    var enabled: Bool
    var bottomID: String? = nil
    @State private var phase: ScrollPhase = .idle
    @State private var selectingText = false

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(ReplySelectionPreference.self) { selected in
                selectingText = selected
                if selected { following = false }
            }
            .defaultScrollAnchor(following && enabled && !selectingText ? .bottom : .top, for: .sizeChanges)
            .onScrollGeometryChange(for: TimelineFollowGeometry.self) { TimelineFollowGeometry($0) } action: { old, new in
                guard enabled, !selectingText else { return }
                // isPositionedByUser 兼容没有连续滚动 phase 的滚轮/键盘移动。
                let userDriven = phase == .interacting || phase == .decelerating ||
                    (position.isPositionedByUser && old.height == new.height && old.viewport == new.viewport)
                let next = new.following(after: old, wasFollowing: following, userDriven: userDriven)
                if next != following { following = next }
                // No scroll from here: this runs inside the update pass. Over the lazy timeline a scroll to the
                // bottom marker makes rows measure, the content height changes, this runs again, and the pass never
                // ends (the hang of 4 December). The `.sizeChanges` anchor above keeps a following view at the bottom.
            }
            .onScrollPhaseChange { _, next, context in
                phase = next
                if enabled, !selectingText, following, next == .idle, !TimelineFollowGeometry(context.geometry).nearBottom {
                    scrollToBottom()
                }
            }
    }

    private func scrollToBottom() {
        if let bottomID { position.scrollTo(id: bottomID, anchor: .bottom) }
        else { position.scrollTo(edge: .bottom) }
    }
}
