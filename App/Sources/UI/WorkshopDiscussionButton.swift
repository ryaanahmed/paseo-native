import PaseoKit
import SwiftUI

struct WorkshopDiscussionButton: View {
    @Environment(AppModel.self) private var app
    var target: SeatRecord? = nil
    var source: WorkshopInventory.Item? = nil
    var onOpen: (() -> Void)? = nil
    @State private var showing = false

    var body: some View {
        if let chat = app.seats.workshop.openingSession(for: target) {
            Button {
                app.openSeatSession(chat)
                onOpen?()
            } label: {
                Label("Starting Karigar…", systemImage: "bubble.left.and.bubble.right")
            }
        } else {
            Button {
                showing = true
            } label: {
                if source != nil { Label("Discuss", systemImage: "bubble.left.and.bubble.right") }
                else if target == nil { Label("New discussion", systemImage: "bubble.left.and.bubble.right") }
                else if target?.assignmentState == "paused" { Label("Start Karigar", systemImage: "play.fill") }
                else { Label("Change model", systemImage: "slider.horizontal.3") }
            }
            .sheet(isPresented: $showing) {
                NewDiscussionSheet(app: app, discussion: WorkshopDiscussionModel(target: target, source: source), onOpen: onOpen)
            }
        }
    }
}

private struct NewDiscussionSheet: View {
    let app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var discussion: WorkshopDiscussionModel

    let onOpen: (() -> Void)?

    init(app: AppModel, discussion: WorkshopDiscussionModel, onOpen: (() -> Void)?) {
        self.onOpen = onOpen
        self.app = app
        _discussion = State(initialValue: discussion)
    }
    @State private var reload = 0
    @State private var opening: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                if let source = discussion.source {
                    Text(source.title).font(.headline)
                    Text("Start a planning discussion. Implementation stays on hold.")
                } else if let target = discussion.target {
                    Text(target.seat).font(.headline)
                    if discussion.start != nil {
                        Toggle("Resume implementation", isOn: $discussion.resumeImplementation)
                            .disabled(discussion.creating || discussion.deliveryUncertain)
                        if discussion.resumeImplementation {
                            Text("Continue approved work. Keep existing holds and ask about open design decisions.")
                        } else {
                            Text("Start a planning discussion. Implementation stays on hold.")
                        }
                    } else if discussion.submitted {
                        Text("Request sent. The current model stays active until handover.")
                    } else {
                        Text("The current Karigar will receive this request in the Inbox.")
                    }
                } else {
                    TextField("Subject", text: $discussion.subject)
                        .disabled(discussion.creating)
                }
                if discussion.loading {
                    ProgressView()
                } else if let host = discussion.host, let workspace = discussion.workspace {
                    WorkshopModelPicker(host: host, cwd: workspace.directory, providers: discussion.providers,
                                        providerName: discussion.providerName, choice: discussion.choice,
                                        missing: discussion.missing, select: discussion.select)
                        .disabled(discussion.creating || discussion.submitted || discussion.deliveryUncertain)
                        .onChange(of: host.providers) { discussion.updateCatalog() }
                }
                if let error = discussion.error {
                    Text(error).foregroundStyle(Theme.destructive).textSelection(.enabled)
                }
                if !discussion.loading && !discussion.creating && !discussion.submitted && !discussion.deliveryUncertain {
                    Button("Reload models") { reload += 1 }
                }
                if discussion.creating { ProgressView() }
            }
            .formStyle(.grouped)
            .navigationTitle(discussion.start != nil ? Text("Start Karigar") :
                             discussion.target == nil ? Text("New discussion") : Text("Change model"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if discussion.submitted { Button("Done") { dismiss() } }
                    else { Button("Cancel") { dismiss() }.disabled(discussion.creating) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        guard opening == nil else { return }
                        opening = Task {
                            if await discussion.open(app) {
                                dismiss()
                                onOpen?()
                            }
                            opening = nil
                        }
                    } label: {
                        if discussion.start != nil { Text("Start Karigar") }
                        else if discussion.target == nil { Text("Open discussion") }
                        else { Text("Send request") }
                    }
                    .disabled(!discussion.canOpen)
                }
            }
        }
        #if os(macOS)
        .frame(width: 490, height: discussion.target == nil && discussion.source == nil ? 410 : 460)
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

/// Read the selected source once, independently of the refresh loop for the directory.
struct ParkedPlanSummary: View {
    let plan: SeatPlan
    @Environment(AppModel.self) private var app
    @State private var preview: ParkedPlanPreview?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let preview, !preview.purpose.isEmpty || !preview.status.isEmpty {
                if !preview.purpose.isEmpty {
                    Text(verbatim: preview.purpose).font(.body)
                }
                if !preview.status.isEmpty && preview.status != preview.purpose {
                    Text("Current work").font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: preview.status).font(.callout)
                }
            } else if loading {
                ProgressView()
            } else {
                Text("No preview available. Open the plan to read it.").foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .task {
            let value = await ParkedPlanPreview.load(plan, app: app)
            guard !Task.isCancelled else { return }
            preview = value
            loading = false
        }
    }
}
