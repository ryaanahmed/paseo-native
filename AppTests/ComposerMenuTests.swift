import Testing
@testable import PaseoUI

/// The composer keeps model, thinking and permission mode in its row; everything else is in its one menu.
@Suite struct ComposerMenuTests {
    static let ultracode = ComposerMenuOptions.Feature(
        id: "ultracode", label: "Ultracode", description: "Let Claude plan workflows for substantive tasks",
        isToggle: true, isOn: false, choices: [], selectedId: nil)

    @Test func runningSessionMenuHoldsAttachmentsFeaturesAndProfiles() {
        let options = ComposerMenuOptions(features: [Self.ultracode], profiles: [.init(id: "0", label: "Review")])
        let sections = ComposerMenuItem.sections(options: options, forge: true, phone: false)
        #expect(sections == [
            [.addFiles, .addIssueOrPR],
            [.pasteTable, .fullScreen],
            [.feature(Self.ultracode), .applyProfile([.init(id: "0", label: "Review")])],
        ])
    }

    @Test func newChatMenuHoldsTheProvider() {
        let picker = ComposerMenuOptions.ProviderPicker(selectedId: "claude", choices: [.init(id: "claude", label: "Claude"), .init(id: "codex", label: "Codex")])
        let sections = ComposerMenuItem.sections(options: ComposerMenuOptions(provider: picker), forge: false, phone: false)
        #expect(sections == [[.addFiles], [.pasteTable, .fullScreen], [.provider(picker)]])
        #expect(ComposerMenuItem.provider(picker).title.contains("Claude"))
    }

    @Test func phoneMenuKeepsCameraAtTheBottom() {
        let sections = ComposerMenuItem.sections(options: ComposerMenuOptions(features: [Self.ultracode]), forge: false, phone: true)
        #expect(sections.first == [.feature(Self.ultracode)])
        #expect(sections.last?.last == .takePhoto)
    }

    /// A toggle's label says what it does, in the provider's words; a feature with nothing to show is left out.
    @Test func labelsSayWhatTheItemDoes() {
        let title = ComposerMenuItem.feature(Self.ultracode).title
        #expect(title.contains("Ultracode"))
        #expect(title.contains("Let Claude plan workflows for substantive tasks"))
        let empty = ComposerMenuOptions.Feature(id: "x", label: "X", description: nil, isToggle: false, isOn: false, choices: [], selectedId: nil)
        #expect(ComposerMenuItem.sections(options: ComposerMenuOptions(features: [empty]), forge: false, phone: false).count == 2)
    }

    @Test func activeFeatureShowsOnTheMenuButton() {
        let on = ComposerMenuOptions.Feature(id: "ultracode", label: "Ultracode", description: nil, isToggle: true, isOn: true, choices: [], selectedId: nil)
        #expect(ComposerMenuOptions(features: [on]).anyFeatureOn)
        #expect(!ComposerMenuOptions(features: [Self.ultracode]).anyFeatureOn)
    }
}
