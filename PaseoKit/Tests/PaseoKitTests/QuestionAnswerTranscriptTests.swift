import Foundation
import Testing
@testable import PaseoKit

@Test func generatedReplySeparatesQuestionAndAnswerWithoutEnglishHeading() throws {
    let input = "Answers to your questions:\n\n请打开弹窗，完成后回复我。\n已切换并打开弹窗"
    let transcript = try #require(QuestionAnswerTranscript(text: input, role: "user"))
    #expect(transcript.entries == [.init(question: "请打开弹窗，完成后回复我。", answer: "已切换并打开弹窗")])
    #expect(transcript.formatted(questionLabel: "提问", answerLabel: "回答") == "提问\n请打开弹窗，完成后回复我。\n\n回答\n已切换并打开弹窗")
}

@Test func generatedReplyPreservesMultipleQuestionsAndAnswerLines() throws {
    let input = "Answers to your questions:\r\n\r\n设备已解锁吗？\r\n已解锁\r\n\r\n结果如何？\r\n锁屏时失败\r\n解锁后恢复\r\n\r\n补充：现在正常。"
    let transcript = try #require(QuestionAnswerTranscript(text: input, role: "user"))
    #expect(transcript.entries == [
        .init(question: "设备已解锁吗？", answer: "已解锁"),
        .init(question: "结果如何？", answer: "锁屏时失败\n解锁后恢复\n\n补充：现在正常。")
    ])
}

@Test func ordinaryQuotedAndIncompleteMessagesAreNotReinterpreted() {
    #expect(QuestionAnswerTranscript(text: "问题\n回答", role: "user") == nil)
    #expect(QuestionAnswerTranscript(text: "Answers to your questions:\n\n问题\n回答", role: "assistant") == nil)
    #expect(QuestionAnswerTranscript(text: "引用：Answers to your questions:\n\n问题\n回答", role: "user") == nil)
    #expect(QuestionAnswerTranscript(text: "Answers to your questions:\n\n未完成的问题", role: "user") == nil)
}
