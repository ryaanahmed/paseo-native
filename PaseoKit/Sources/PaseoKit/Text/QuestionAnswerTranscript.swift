import Foundation

/// Display-only interpretation of the daemon's generated question reply. Never changes
/// the original message, which remains available for copying, searching and sending.
public struct QuestionAnswerTranscript: Codable, Equatable, Sendable {
    private static let header = "Answers to your questions:"
    public struct Entry: Codable, Equatable, Sendable {
        public var question: String
        public var answer: String
        public init(question: String, answer: String) { self.question = question; self.answer = answer }
    }

    public var entries: [Entry]
    public init(entries: [Entry]) { self.entries = entries }

    public init?(text: String, role: String) {
        let header = Self.header
        let value = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard role == "user", value.hasPrefix(header + "\n\n") else { return nil }
        let body = String(value.dropFirst(header.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        var entries: [Entry] = []
        // The daemon separates question/answer pairs with a blank line, and puts
        // the answer on the line after the question. Retain continuation paragraphs.
        for block in body.components(separatedBy: "\n\n") where !block.isEmpty {
            let lines = block.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            if lines.count == 2 {
                let question = String(lines[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                let answer = String(lines[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !question.isEmpty, !answer.isEmpty else { return nil }
                entries.append(Entry(question: question, answer: answer))
            } else if !entries.isEmpty {
                entries[entries.count - 1].answer += "\n\n" + block
            } else { return nil }
        }
        guard !entries.isEmpty else { return nil }
        self.entries = entries
    }

    public func formatted(questionLabel: String, answerLabel: String) -> String {
        entries.map { "\(questionLabel)\n\($0.question)\n\n\(answerLabel)\n\($0.answer)" }.joined(separator: "\n\n")
    }
}
