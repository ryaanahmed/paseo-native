import Foundation
import Testing
@testable import PaseoKit
@testable import PaseoUI

/// A discussion's first message carries the text he typed for it, and the draft goes once the session exists.
@MainActor @Suite struct InboxDiscussionTests {
    struct CreateFailed: Error {}

    static let opening = "You are discussing a subject with Ryaan."

    static func plugin() throws -> FakeInboxPlugin {
        FakeInboxPlugin(["discuss_prompt": try JSONValue.parse(
            #"{"title":"Discuss: Latency","prompt":"You are discussing a subject with Ryaan.","cwd":"/w","labels":{"sa.inbox.conversation":""}}"#)])
    }

    /// Starts the discussion with a `create` that records the prompt it was given, or fails.
    static func start(_ source: DiscussSource, in inbox: InboxModel, failing: Bool = false) async throws -> (id: String?, prompt: String?) {
        var sent: String?
        let id = try? await inbox.startDiscussion(source, client: InboxClient(transport: try plugin())) { opening, prompt in
            #expect(opening.cwd == "/w")
            sent = prompt
            if failing { throw CreateFailed() }
            return "discussion-1"
        }
        return (id, sent)
    }

    @Test func theNewMessagesTextFollowsTheOpeningAndTheFormIsCleared() async throws {
        let inbox = InboxModelTests.makeInbox()
        let text = "  Where are we on latency?\n\n- p95 first\n"
        inbox.drafts.setNewMessage(InboxNewMessageDraft(seat: "Engine", subject: "Latency", text: text))
        let started = try await Self.start(.subject("Latency", seat: "Engine", text: text), in: inbox)
        #expect(started.id == "discussion-1")
        // The text exactly as typed, leading spaces and trailing newline included.
        #expect(started.prompt == Self.opening + "\n\nRyaan's message:\n" + text)
        #expect(inbox.drafts.newMessage == InboxNewMessageDraft())
    }

    @Test func theUnsentReplyFollowsTheOpeningAndTheReplyBoxIsCleared() async throws {
        let inbox = InboxModelTests.makeInbox()
        inbox.drafts.setReply("Carry it to next week.", for: "w-7")
        inbox.drafts.setReply("Another conversation's draft", for: "w-8")
        let started = try await Self.start(.conversation(id: "w-7", subject: "Skip week", unsentReply: "Carry it to next week."), in: inbox)
        #expect(started.prompt == Self.opening + "\n\nRyaan's unsent reply:\nCarry it to next week.")
        #expect(inbox.drafts.reply("w-7") == "")
        #expect(inbox.drafts.reply("w-8") == "Another conversation's draft")
    }

    /// Empty or blank text adds nothing, and a draft that went nowhere stays: here the form's subject and seat.
    @Test func emptyOrBlankTextSendsTheOpeningAloneAndKeepsTheForm() async throws {
        for text in ["", "  \n\t "] {
            let inbox = InboxModelTests.makeInbox()
            let form = InboxNewMessageDraft(seat: "Engine", subject: "Latency", text: text)
            inbox.drafts.setNewMessage(form)
            let started = try await Self.start(.subject("Latency", seat: nil, text: text), in: inbox)
            #expect(started.id == "discussion-1")
            #expect(started.prompt == Self.opening)
            #expect(inbox.drafts.newMessage == form)
        }
        let inbox = InboxModelTests.makeInbox()
        inbox.drafts.setReply("   ", for: "w-7")
        let started = try await Self.start(.conversation(id: "w-7", subject: "Skip week", unsentReply: "   "), in: inbox)
        #expect(started.prompt == Self.opening)
        #expect(inbox.drafts.reply("w-7") == "   ")
    }

    @Test func aFailedCreationKeepsTheDraft() async throws {
        let inbox = InboxModelTests.makeInbox()
        let form = InboxNewMessageDraft(seat: "Engine", subject: "Latency", text: "Where are we?")
        inbox.drafts.setNewMessage(form)
        let started = try await Self.start(.subject("Latency", seat: "Engine", text: form.text), in: inbox, failing: true)
        #expect(started.id == nil)
        #expect(started.prompt == Self.opening + "\n\nRyaan's message:\nWhere are we?")
        #expect(inbox.drafts.newMessage == form)

        inbox.drafts.setReply("Carry it.", for: "w-7")
        _ = try await Self.start(.conversation(id: "w-7", subject: "Skip week", unsentReply: "Carry it."), in: inbox, failing: true)
        #expect(inbox.drafts.reply("w-7") == "Carry it.")

        // The plugin failing before any session exists keeps it too.
        let broken = FakeInboxPlugin([:])
        await #expect(throws: (any Error).self) {
            _ = try await inbox.startDiscussion(.conversation(id: "w-7", subject: "s", unsentReply: "Carry it."),
                                                client: InboxClient(transport: broken)) { _, _ in "never" }
        }
        #expect(inbox.drafts.reply("w-7") == "Carry it.")
    }
}
