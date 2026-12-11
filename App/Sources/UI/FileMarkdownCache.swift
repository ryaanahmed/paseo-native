#if os(macOS)
import SwiftUI

/// Prepared blocks and native text for the one displayed revision.
@MainActor final class FileMarkdownCache {
    struct Prepared: Sendable {
        struct Section: Sendable {
            let section: ReplyTextSection
            let document: ReplyDocument?
        }

        let blocks: [MarkdownBlock]
        let sections: [Section]
        let shaped: [TableCellText.Key: TableCellText.Shaped]
        let geometries: [Int: TableGeometry]

        nonisolated init(_ text: String, palette: ReplyPalette) {
            blocks = MarkdownBlock.parse(text)
            var shaped: [TableCellText.Key: TableCellText.Shaped] = [:]
            var geometries: [Int: TableGeometry] = [:]
            for (index, block) in blocks.enumerated() {
                guard case .table(let rows, _) = block else { continue }
                geometries[index] = TableGeometry.build(rows: rows, width: nil, fontSize: TableCellText.fontSize, shaped: &shaped)
            }
            self.shaped = shaped
            self.geometries = geometries
            sections = ReplyTextSection.split(blocks).map { section in
                let document = section.isText
                    ? ReplyDocumentBuilder.prepared(section.blocks, palette: palette, section: section.id, geometries: geometries)
                    : nil
                return Section(section: section, document: document)
            }
        }
    }

    let markdown = MarkdownRenderCache()
    private(set) var sections: [ReplyTextSection] = []
    private var documents: [Int: ReplyDocumentCache] = [:]

    func install(_ prepared: Prepared, text: String, palette: ReplyPalette) {
        markdown.install(text, blocks: prepared.blocks)
        markdown.install(tables: (prepared.shaped, prepared.geometries), width: nil)
        sections = prepared.sections.map(\.section)
        var documents: [Int: ReplyDocumentCache] = [:]
        for section in prepared.sections {
            guard let document = section.document else { continue }
            let cache = ReplyDocumentCache()
            cache.install(document, blocks: section.section.blocks, palette: palette)
            documents[section.section.id] = cache
        }
        self.documents = documents
    }

    func document(for section: Int) -> ReplyDocumentCache? { documents[section] }
}

extension EnvironmentValues {
    @Entry var fileMarkdown: FileMarkdownCache? = nil
}
#endif
