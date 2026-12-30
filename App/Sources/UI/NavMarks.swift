// What the single-key navigation draws: a quiet outline on the highlighted row of the list in the pane that takes
// the keys, which is also the only mark of which pane that is, and the scroll that keeps that row in view.
// Each is a small view of its own that reads the keyboard store, so a key press redraws these marks and not the
// rows or the lists around them. On iPhone and iPad they draw nothing.

import PaseoKit
import SwiftUI

extension View {
    /// Marks a row that j and k can highlight in `list`, and gives it the id its list scrolls to.
    func navRow(_ list: NavList, id: String, cornerRadius: CGFloat = 8, inset: CGFloat = 4) -> some View {
        modifier(NavRowMark(list: list, id: id, cornerRadius: cornerRadius, inset: inset))
    }
}

struct NavRowMark: ViewModifier {
    let list: NavList
    let id: String
    let cornerRadius: CGFloat
    let inset: CGFloat

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .overlay { NavRowOutline(list: list, id: id, cornerRadius: cornerRadius, inset: inset) }
            .id(KeyboardNavigation.scrollID(list, id))
        #else
        if list == .sidebar { content.id(KeyboardNavigation.scrollID(list, id)) }
        else { content }
        #endif
    }
}

#if os(macOS)
/// The outline itself: one comparison per key press while the row is mounted.
private struct NavRowOutline: View {
    let list: NavList
    let id: String
    let cornerRadius: CGFloat
    let inset: CGFloat
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.keyboard.highlighted(list, page: model.navMainPage) == id {
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(Theme.accent, lineWidth: 1.5)
                .padding(.horizontal, inset)
                .allowsHitTesting(false)
        }
    }
}
#endif

/// Keeps a list's highlighted row in view: one scroll per change of the highlight, which only a key press makes.
struct NavListFollower: View {
    let list: NavList
    let proxy: ScrollViewProxy
    /// Where the row lands; nil scrolls it just into view.
    var anchor: UnitPoint? = nil
    @Environment(AppModel.self) private var model

    var body: some View {
        #if os(macOS)
        Color.clear
            .onChange(of: model.keyboard.highlighted(list, page: model.navMainPage)) { _, id in
                guard let id else { return }
                proxy.scrollTo(KeyboardNavigation.scrollID(list, id), anchor: anchor)
            }
        #else
        Color.clear
        #endif
    }
}

/// The sidebar's follower: a highlighted row past its group's first eight shows the rest of the group first, as
/// "Show the other N" does, then the row is scrolled into view.
struct NavSidebarFollower: View {
    let proxy: ScrollViewProxy
    /// The groups showing all their rows, the sidebar's own.
    @Binding var expandedAll: Set<String>
    let rowsPerGroup: Int
    @Environment(AppModel.self) private var model

    var body: some View {
        Color.clear
            #if os(macOS)
            .task(id: model.keyboard.highlighted(.sidebar, page: model.navMainPage)) {
                if model.keyboard.pane == .sidebar { await reveal(model.keyboard.sidebarRow) }
            }
            #endif
            .task(id: model.sidebarReveal) {
                guard let row = model.sidebarReveal else { return }
                await reveal(row)
                if !Task.isCancelled, model.sidebarReveal == row { model.sidebarReveal = nil }
            }
    }

    private func reveal(_ row: NavSidebarRow?) async {
        guard let row else { return }
        if row.indexInGroup >= rowsPerGroup, !expandedAll.contains(row.groupId) {
            expandedAll.insert(row.groupId)
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        }
        proxy.scrollTo(KeyboardNavigation.scrollID(.sidebar, row.id))
    }
}
