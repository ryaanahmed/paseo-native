import PaseoKit
import SwiftUI

struct WorkshopDiscussionButton: View {
    @Environment(AppModel.self) private var app
    @State private var showing = false

    var body: some View {
        Button {
            showing = true
        } label: {
            Label("New discussion", systemImage: "bubble.left.and.bubble.right")
        }
        .sheet(isPresented: $showing) {
            NewDiscussionSheet(app: app)
        }
    }
}

private struct NewDiscussionSheet: View {
    let app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var discussion = WorkshopDiscussionModel()
    @State private var reload = 0
    @State private var opening: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                if discussion.loading {
                    ProgressView()
                } else if let host = discussion.host, let workspace = discussion.workspace {
                    WorkshopModelPicker(host: host, cwd: workspace.directory, providers: discussion.providers,
                                        providerName: discussion.providerName, choice: discussion.choice,
                                        missing: discussion.missing, select: discussion.select)
                        .disabled(discussion.creating)
                        .onChange(of: host.providers) { discussion.updateCatalog() }
                }
                if let error = discussion.error {
                    Text(error).foregroundStyle(Theme.destructive).textSelection(.enabled)
                }
                if !discussion.loading && !discussion.creating {
                    Button("Reload models") { reload += 1 }
                }
                if discussion.creating { ProgressView() }
            }
            .formStyle(.grouped)
            .navigationTitle("New discussion")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(discussion.creating)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Open discussion") {
                        guard opening == nil else { return }
                        opening = Task {
                            if await discussion.open(app) { dismiss() }
                            opening = nil
                        }
                    }
                    .disabled(!discussion.canOpen)
                }
            }
        }
        #if os(macOS)
        .frame(width: 490, height: 350)
        #endif
        .interactiveDismissDisabled(discussion.creating)
        .task(id: reload) { await discussion.load(app) }
        .onDisappear { opening?.cancel() }
    }
}

/// The composer menus read the same host as the provider picker. The caller owns the proposed choice.
struct WorkshopModelPicker: View {
    let host: HostStore
    let cwd: String
    let providers: [ComposerMenuOptions.Choice]
    let providerName: String
    let choice: WorkshopModelChoice
    let missing: WorkshopModelChoice.Requirement?
    let select: (WorkshopModelChoice) -> Void

    var body: some View {
        Section {
            Menu {
                ForEach(providers, id: \.id) { provider in
                    Button {
                        var next = choice
                        next.selectProvider(provider.id)
                        select(next)
                    } label: {
                        if choice.provider == provider.id {
                            Label(provider.label, systemImage: "checkmark")
                        } else {
                            Text(provider.label)
                        }
                    }
                }
            } label: {
                ControlLabel(systemImage: "server.rack", title: providerName,
                             rowTitle: String(localized: "Provider", bundle: AppBuild.resources))
            }
            .controlMenuStyle()
            .disabled(providers.isEmpty)

            if missing != .provider {
                ModelMenu(host: host, provider: choice.provider, cwd: cwd,
                          selection: choice.model.isEmpty ? String(localized: "Choose a model", bundle: AppBuild.resources) : choice.model) { id in
                    guard let id else { return }
                    var next = choice
                    next.selectModel(id, entries: host.providers)
                    select(next)
                }
            }
            if missing == nil || missing == .thinking {
                ThinkingMenu(host: host, provider: choice.provider, model: choice.model, selection: choice.thinking) { id in
                    var next = choice
                    next.thinking = id
                    select(next)
                }
            }
        } footer: {
            switch missing {
            case .provider: Text("This provider is unavailable. Choose another provider or reload the models.")
            case .model: Text("Choose an available model to continue.")
            case .thinking: Text("Choose an available reasoning level to continue.")
            case .noReasoning: Text("This model has no reasoning setting. Select it again to continue without one.")
            case nil: EmptyView()
            }
        }
        .environment(\.controlsInSheet, true)
    }
}
