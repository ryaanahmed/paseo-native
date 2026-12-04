import Foundation
import Observation

// What he has typed in the inbox and not sent, kept on this Mac in the client's preferences (the store the composer's
// session drafts use) across switching conversations, leaving the inbox and relaunching. The plugin never sees a
// draft. The delivery choice and "Close after sending" are not part of one.

/// The new message form's fields.
struct InboxNewMessageDraft: Equatable {
    var seat = ""
    var subject = ""
    var text = ""

    var isEmpty: Bool { seat.isEmpty && subject.isEmpty && text.isEmpty }
}

@MainActor @Observable
final class InboxDrafts {
    static let repliesKey = "inboxReplyDrafts"
    static let newMessageKey = "inboxNewMessageDraft"

    /// The reply box per conversation id: a reply, or the note that goes with a card answer.
    private(set) var replies: [String: String]
    /// The conversations whose reply box holds more than blank space, for the list's mark. It changes only when a
    /// draft starts or ends, so typing redraws the open conversation and not the list.
    private(set) var conversationsWithDrafts: Set<String>
    private(set) var newMessage: InboxNewMessageDraft

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = AppDefaults.store) {
        self.defaults = defaults
        let replies = defaults.dictionary(forKey: Self.repliesKey) as? [String: String] ?? [:]
        self.replies = replies
        conversationsWithDrafts = Set(replies.filter { !Self.isBlank($0.value) }.keys)
        let fields = defaults.dictionary(forKey: Self.newMessageKey) as? [String: String] ?? [:]
        newMessage = InboxNewMessageDraft(seat: fields["seat"] ?? "", subject: fields["subject"] ?? "", text: fields["text"] ?? "")
    }

    func reply(_ conversationId: String) -> String { replies[conversationId] ?? "" }

    /// Keeps the reply box's text; an emptied box drops the draft.
    func setReply(_ text: String, for conversationId: String) {
        let kept: String? = text.isEmpty ? nil : text
        guard replies[conversationId] != kept else { return }
        replies[conversationId] = kept

        let marked = kept.map { !Self.isBlank($0) } ?? false
        if conversationsWithDrafts.contains(conversationId) != marked {
            if marked { conversationsWithDrafts.insert(conversationId) } else { conversationsWithDrafts.remove(conversationId) }
        }
        defaults.set(replies, forKey: Self.repliesKey)
    }

    /// Keeps the new message form; a form with every field empty drops the draft.
    func setNewMessage(_ draft: InboxNewMessageDraft) {
        guard draft != newMessage else { return }
        newMessage = draft
        if draft.isEmpty {
            defaults.removeObject(forKey: Self.newMessageKey)
        } else {
            defaults.set(["seat": draft.seat, "subject": draft.subject, "text": draft.text], forKey: Self.newMessageKey)
        }
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
