import PaseoKit
import SwiftUI

/// The session options the composer's one menu carries. Model, thinking level and permission mode stay in the
/// composer row; the menu holds the rest: a new chat's provider, provider features such as Claude's Ultracode,
/// and applying a saved agent profile.
struct ComposerMenuOptions: Equatable {
    // Use the provider’s advertised permissions for a new session without a saved override.
    static func defaultMode(_ entry: JSONValue?) -> String? {
        let ids = (entry?["modes"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }
        return ["bypassPermissions", "full-access"].first(where: ids.contains)
    }

    struct Choice: Equatable {
        let id: String
        let label: String
    }

    struct Feature: Equatable {
        let id: String
        let label: String
        let description: String?
        let isToggle: Bool
        let isOn: Bool
        let choices: [Choice]
        let selectedId: String?
    }

    struct ProviderPicker: Equatable {
        let selectedId: String
        let choices: [Choice]
    }

    /// A new chat's provider; nil in a running session, whose provider is fixed.
    var provider: ProviderPicker? = nil
    var features: [Feature] = []
    /// Saved agent profiles. Applying one sets model, thinking, mode and features together.
    var profiles: [Choice] = []

    /// A feature switched on, so the menu button can show that something inside it is active.
    var anyFeatureOn: Bool { features.contains { $0.isToggle && $0.isOn } }
}

extension ComposerMenuOptions.Feature {
    init(_ feature: AgentFeature) {
        self.init(id: feature.id, label: feature.label, description: feature.description, isToggle: feature.isToggle,
                  isOn: feature.boolValue, choices: feature.options.map { .init(id: $0.id, label: $0.label) },
                  selectedId: feature.selectedId)
    }
}

/// One entry of the composer menu.
enum ComposerMenuItem: Equatable {
    case addFiles
    case addIssueOrPR
    case choosePhotos
    case takePhoto
    case pasteTable
    case fullScreen
    case provider(ComposerMenuOptions.ProviderPicker)
    case feature(ComposerMenuOptions.Feature)
    case applyProfile([ComposerMenuOptions.Choice])

    /// The menu's sections in display order.
    static func sections(options: ComposerMenuOptions, forge: Bool, phone: Bool) -> [[ComposerMenuItem]] {
        var session: [ComposerMenuItem] = []
        if let provider = options.provider { session.append(.provider(provider)) }
        for feature in options.features where feature.isToggle || !feature.choices.isEmpty { session.append(.feature(feature)) }
        if !options.profiles.isEmpty { session.append(.applyProfile(options.profiles)) }

        let sections: [[ComposerMenuItem]]
        if phone {
            // The menu opens upward from the bottom of the screen; camera capture stays at the bottom edge.
            let attach: [ComposerMenuItem] = (forge ? [.addIssueOrPR] : []) + [.addFiles, .choosePhotos, .takePhoto]
            sections = [session, [.fullScreen, .pasteTable], attach]
        } else {
            let attach: [ComposerMenuItem] = [.addFiles] + (forge ? [.addIssueOrPR] : [])
            sections = [attach, [.pasteTable, .fullScreen], session]
        }
        return sections.filter { !$0.isEmpty }
    }

    /// The item's label: what choosing it does.
    var title: String {
        switch self {
        case .addFiles:
            #if os(iOS)
            String(localized: "选择文件…", bundle: AppBuild.resources)
            #else
            String(localized: "添加附件…", bundle: AppBuild.resources)
            #endif
        case .addIssueOrPR: String(localized: "添加 Issue / PR…", bundle: AppBuild.resources)
        case .choosePhotos: String(localized: "照片与视频…", bundle: AppBuild.resources)
        case .takePhoto: String(localized: "相机拍照", bundle: AppBuild.resources)
        case .pasteTable: String(localized: "粘贴为表格", bundle: AppBuild.resources)
        case .fullScreen: String(localized: "全屏编辑", bundle: AppBuild.resources)
        case .provider(let picker):
            String(localized: "提供方：\(picker.choices.first { $0.id == picker.selectedId }?.label ?? picker.selectedId)", bundle: AppBuild.resources)
        case .feature(let feature):
            if feature.isToggle {
                feature.description.map { String(localized: "\(feature.label)：\($0)", bundle: AppBuild.resources) } ?? feature.label
            } else {
                String(localized: "\(feature.label)：\(feature.choices.first { $0.id == feature.selectedId }?.label ?? String(localized: "默认", bundle: AppBuild.resources))", bundle: AppBuild.resources)
            }
        case .applyProfile: String(localized: "套用已保存的 Agent 配置", bundle: AppBuild.resources)
        }
    }

    var systemImage: String {
        switch self {
        case .addFiles:
            #if os(iOS)
            "doc"
            #else
            "paperclip"
            #endif
        case .addIssueOrPR: "number"
        case .choosePhotos: "photo.on.rectangle"
        case .takePhoto: "camera"
        case .pasteTable: "tablecells"
        case .fullScreen: "arrow.up.left.and.arrow.down.right"
        case .provider: "cpu"
        case .feature(let feature): feature.isToggle ? "bolt" : "slider.horizontal.3"
        case .applyProfile: "person.crop.square"
        }
    }
}

/// A session option the parent composer carries out.
enum ComposerMenuAction: Equatable {
    case setProvider(String)
    case setFeature(id: String, value: JSONValue)
    case applyProfile(String)
}

/// The session items of the composer menu: provider, features and saved profiles, as menu entries.
struct ComposerSessionMenuItem: View {
    let item: ComposerMenuItem
    let perform: (ComposerMenuAction) -> Void

    var body: some View {
        switch item {
        case .provider(let picker):
            Menu {
                ForEach(picker.choices, id: \.id) { choice in
                    Button { perform(.setProvider(choice.id)) } label: {
                        if choice.id == picker.selectedId { Label(choice.label, systemImage: "checkmark") } else { Text(choice.label) }
                    }
                }
            } label: { Label(item.title, systemImage: item.systemImage) }
        case .feature(let feature) where feature.isToggle:
            Toggle(isOn: Binding(get: { feature.isOn }, set: { perform(.setFeature(id: feature.id, value: .bool($0))) })) {
                Label(item.title, systemImage: item.systemImage)
            }
        case .feature(let feature):
            Menu {
                ForEach(feature.choices, id: \.id) { choice in
                    Button { perform(.setFeature(id: feature.id, value: .string(choice.id))) } label: {
                        if choice.id == feature.selectedId { Label(choice.label, systemImage: "checkmark") } else { Text(choice.label) }
                    }
                }
            } label: { Label(item.title, systemImage: item.systemImage) }
        case .applyProfile(let profiles):
            Menu {
                ForEach(profiles, id: \.id) { profile in
                    Button(profile.label) { perform(.applyProfile(profile.id)) }
                }
            } label: { Label(item.title, systemImage: item.systemImage) }
        default:
            EmptyView()
        }
    }
}
