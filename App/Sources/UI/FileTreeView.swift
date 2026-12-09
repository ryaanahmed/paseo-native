// A file tree drawn from a `FileTree` store: the inbox panel's Files and Docs tabs and the explorer's Docs tab.

import PaseoKit
import SwiftUI

/// One row of a files tree: its caret or file icon, its name, and a checkout's branch after the name.
struct FileTreeRowView: View {
    let content: FileTreeRowContent
    let depth: Int
    var branch: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            Group {
                switch content.leading {
                case .loading:
                    ProgressView().controlSize(.mini)
                case .caret(let isExpanded):
                    Image(systemName: "chevron.right").rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .font(.ui(size: 9, weight: .semibold)).foregroundStyle(Theme.extraMuted)
                case .fileIcon(let symbol):
                    Image(systemName: symbol).foregroundStyle(Theme.muted)
                }
            }
            .frame(width: 16)
            Text(content.name).lineLimit(1).foregroundStyle(content.muted ? Theme.muted : Theme.foreground)
            if let branch {
                Text(verbatim: "(" + branch + ")").lineLimit(1).foregroundStyle(Theme.muted)
            }
            Spacer()
        }
        .font(.ui(size: 13))
        .padding(.leading, CGFloat(depth) * 14)
    }
}

/// A tree store's rows under a header with its directory, collapse and refresh. A click on a folder opens or
/// closes it; a click on a file, or Return on it, hands its absolute path to `open`. The arrow keys move the
/// highlight only.
struct FileTreeList: View {
    let tree: FileTree
    /// What the tree shows while it has no directory; nil shows it loading.
    let noDirectory: String?
    let open: (String) -> Void
    let refresh: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(verbatim: tree.directory ?? "")
                .font(.ui(size: 12)).foregroundStyle(Theme.muted)
                .lineLimit(1).truncationMode(.head)
            Spacer()
            Button { tree.collapseAll() } label: { Image(systemName: "arrow.down.right.and.arrow.up.left").mobileTouchTarget() }
                .buttonStyle(.plain)
                .help("全部折叠").disabled(tree.expanded.isEmpty)
            Button { refresh() } label: { Image(systemName: "arrow.clockwise").mobileTouchTarget() }
                .buttonStyle(.plain).help("刷新")
        }
        .padding(.horizontal, 14).frame(minHeight: 40)
    }

    @ViewBuilder private var content: some View {
        if tree.directory == nil {
            if let noDirectory { note(noDirectory) } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        } else {
            switch tree.top {
            case .unread, .reading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let error):
                Text(verbatim: error).font(.ui(size: 12)).foregroundStyle(Theme.destructive)
                    .padding().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            case .read:
                if tree.kind == .docs && tree.checkouts.isEmpty {
                    note(String(localized: "No checkout here holds a docs directory", bundle: AppBuild.resources))
                } else {
                    list
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.ui(size: 12)).foregroundStyle(Theme.muted)
            .padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var list: some View {
        List(tree.rows, selection: Binding(get: { tree.highlighted }, set: { id in
            if let path = tree.choose(id, byKeyboard: Self.selectionMovedByKeyboard) { open(path) }
        })) { row in
            FileTreeRowView(content: row.content, depth: row.depth, branch: row.branch)
                .tag(row.id)
                .contextMenu {
                    if let path = tree.absolutePath(of: row.id) {
                        Button("复制完整路径", systemImage: "link") { Pasteboard.copy(path) }
                    }
                }
        }
        #if os(macOS)
        .onKeyPress(.return) {
            guard tree.highlighted != nil else { return .ignored }
            if let path = tree.openHighlighted() { open(path) }
            return .handled
        }
        #endif
    }

    /// Arrow keys move the highlight without opening a tab for every file passed on the way.
    private static var selectionMovedByKeyboard: Bool {
        #if os(macOS)
        NSApp.currentEvent?.type == .keyDown
        #else
        false
        #endif
    }
}
