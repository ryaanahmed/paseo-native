import Testing
@testable import PaseoUI

/// The files tree shows the stock tree's row: a folder is its caret and name, a file its type icon and name.
@Suite struct FileTreeRowTests {
    @Test func folderRowIsCaretAndName() {
        let closed = FileTreeRowContent(name: "Sources", isDirectory: true, expanded: false, loading: false)
        #expect(closed.leading == .caret(expanded: false))
        #expect(closed.name == "Sources")
        #expect(FileTreeRowContent(name: "Sources", isDirectory: true, expanded: true, loading: false).leading == .caret(expanded: true))
        #expect(FileTreeRowContent(name: "Sources", isDirectory: true, expanded: true, loading: true).leading == .loading)
    }

    @Test func fileRowIsTypeIconAndName() {
        let row = FileTreeRowContent(name: "main.swift", isDirectory: false, expanded: false, loading: false)
        #expect(row.leading == .fileIcon("chevron.left.forwardslash.chevron.right"))
        #expect(row.name == "main.swift")
        #expect(!row.muted)
        #expect(FileTreeRowContent(name: "README", isDirectory: false, expanded: false, loading: false).leading == .fileIcon("doc"))
        #expect(FileTreeRowContent(name: ".env", isDirectory: false, expanded: false, loading: false).muted)
    }
}
