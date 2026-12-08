import PaseoKit
import SwiftUI

/// Requests to open a tool or reasoning row's details, for the presenter that shows them. Made once per presenter,
/// so the environment value carrying it keeps its identity: a tool group reading it does not run again on every
/// pass of the session view.
@Observable @MainActor final class ToolDetailsAction {
    private(set) var requestedID: String?
    private(set) var requests = 0

    func open(_ id: String) {
        requestedID = id
        requests += 1
    }
}

extension EnvironmentValues {
    @Entry var toolDetailsAction: ToolDetailsAction? = nil
}

/// 用稳定的消息 id 跟踪选中块；流式替换内容不会丢失选择。
enum ToolDetailsSelection {
    /// A row the panel shows details for: a tool call or reasoning.
    static func isDetail(_ row: TimelineRow) -> Bool {
        switch row.item { case .toolCall, .reasoning: true; default: false }
    }
    static func text(_ row: TimelineRow) -> String {
        switch row.item {
        case .reasoning(let text): return text
        case .toolCall(_, _, _, let detail, let error, _):
            let body: String
            switch detail {
            case .shell(let command, let cwd, let output, let exit):
                body = [cwd, "$ " + command, output, exit.map { "[exit \($0)]" }].compactMap { $0 }.joined(separator: "\n")
            case .read(let path, let content), .write(let path, let content): body = path + "\n" + (content ?? "")
            case .edit(let path, let old, let new, let diff): body = path + "\n" + (diff ?? DiffView.fallback(old: old ?? "", new: new ?? ""))
            case .search(let query, let content, let files): body = query + "\n" + (content ?? files.joined(separator: "\n"))
            case .fetch(let url, let result): body = url + "\n" + (result ?? "")
            case .subAgent(let description, let log): body = [description, log].compactMap { $0 }.joined(separator: "\n")
            case .plainText(let label, let text, _): body = [label, text].compactMap { $0 }.joined(separator: "\n")
            case .plan(let text): body = text
            case .unknown(let value): body = value.description
            }
            return body + (error == nil || error == .null ? "" : "\n" + error!.description)
        default: return row.item.toolSummary
        }
    }
}

/// Finds the selected row and the detail rows before and after it in the session's rows. It remembers
/// where it last found the selection, so after a stream batch it finds it again with one comparison and
/// reads only the rows between it and its neighbours. The rows are searched from the end only when the
/// selection changed or older rows moved it.
@MainActor final class ToolDetailsLookup {
    struct Found {
        let row: TimelineRow
        let previous: String?
        let next: String?
    }

    private var last: (id: String, index: Int)?

    func find(_ id: String?, in rows: [TimelineRow]) -> Found? {
        guard let id else { return nil }
        var read = 1
        let index: Int
        if let last, last.id == id, last.index < rows.count, rows[last.index].id == id {
            index = last.index
        } else if let found = rows.lastIndex(where: { $0.id == id }) {
            index = found
            read = rows.count - found
        } else {
            countRead(rows.count)
            return nil
        }
        guard ToolDetailsSelection.isDetail(rows[index]) else {
            countRead(read)
            return nil
        }
        last = (id, index)

        // The nearest detail rows on each side.
        var previous: String?, next: String?
        var before = index - 1
        while before >= 0 {
            read += 1
            if ToolDetailsSelection.isDetail(rows[before]) { previous = rows[before].id; break }
            before -= 1
        }
        var after = index + 1
        while after < rows.count {
            read += 1
            if ToolDetailsSelection.isDetail(rows[after]) { next = rows[after].id; break }
            after += 1
        }
        countRead(read)
        return Found(row: rows[index], previous: previous, next: next)
    }

    private func countRead(_ rows: Int) {
        #if DEBUG
        TimelineScrollMetrics.active?.count("toolDetailRows", rows)
        #endif
    }
}

struct ToolDetailsPresenter: ViewModifier {
    let rows: [TimelineRow]
    @Binding var selectedID: String?
    @State private var width: CGFloat = 0
    @State private var action = ToolDetailsAction()
    private var wide: Bool { width >= 900 }
    private var panelWidth: CGFloat { min(440, width * 0.42) }
    private var panelOpen: Bool { wide && selectedID != nil }
    private var sheet: Binding<Bool> {
        Binding(get: { selectedID != nil && !wide }, set: { if !$0 && !wide { selectedID = nil } })
    }
    func body(content: Content) -> some View {
        content
            .environment(\.toolDetailsAction, action)
            // A row asked for its details: select it.
            .onChange(of: action.requests) { _, _ in selectedID = action.requestedID }
            // The panel takes a fixed width at the trailing edge and the session view gives up that
            // width. Padding and an overlay size the session view once, at its own proposal. A
            // trailing safe-area inset asks the whole session view, composer included, for its
            // minimum size on every layout, open or closed.
            .padding(.trailing, panelOpen ? panelWidth + 1 : 0)
            .overlay(alignment: .trailing) {
                if panelOpen {
                    HStack(spacing: 0) {
                        Divider()
                        ToolDetailsPanel(rows: rows, selectedID: $selectedID).frame(width: panelWidth)
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .sheet(isPresented: sheet) {
                ToolDetailsPanel(rows: rows, selectedID: $selectedID)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .macOnly { $0.frame(minWidth: 460, minHeight: 480) }
            }
    }
}

struct ToolDetailsPanel: View {
    let rows: [TimelineRow]
    @Binding var selectedID: String?
    @State private var follow = true
    @State private var lookup = ToolDetailsLookup()

    private func isStreaming(_ row: TimelineRow) -> Bool {
        if case .toolCall(_, _, let status, _, _, _) = row.item { return status == "running" }
        return row.isStreaming
    }

    var body: some View {
        #if DEBUG
        let _ = TimelineScrollMetrics.active?.count("toolDetailsBody")
        #endif
        let found = lookup.find(selectedID, in: rows)
        let streaming = found.map { isStreaming($0.row) } ?? false
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("工具详情").font(.ui(.headline))
                Spacer()
                Button { if let previous = found?.previous { selectedID = previous } } label: {
                    Image(systemName: "chevron.left").mobileTouchTarget()
                }
                .disabled(found?.previous == nil).accessibilityLabel("上一条")
                Button { if let next = found?.next { selectedID = next } } label: {
                    Image(systemName: "chevron.right").mobileTouchTarget()
                }
                .disabled(found?.next == nil).accessibilityLabel("下一条")
                Button { selectedID = nil } label: { Image(systemName: "xmark").mobileTouchTarget() }.accessibilityLabel("关闭")
            }.buttonStyle(.borderless).padding(14)
            Divider()
            if let row = found?.row {
                HStack {
                    Text(row.item.toolSummary).font(.ui(.caption)).lineLimit(2)
                    Spacer()
                    Button { Pasteboard.copy(ToolDetailsSelection.text(row)) } label: { Image(systemName: "doc.on.doc").mobileTouchTarget() }
                        .accessibilityLabel("复制详情")
                }.padding(12)
                ScrollView {
                    ToolDetailView(row: row, showHeader: false, fullContent: true)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }
                .id(row.id)
                .defaultScrollAnchor(follow && streaming ? .bottom : .top, for: .sizeChanges)
                if streaming {
                    Toggle("跟随实时输出", isOn: $follow).font(.ui(.caption)).padding(12)
                }
            } else {
                ContentUnavailableView("详情暂不可用", systemImage: "doc.text", description: Text("该消息不在当前历史窗口中，请重新打开。"))
            }
        }
        .background(Theme.surface0)
    }
}
