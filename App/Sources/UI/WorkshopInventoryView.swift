import PaseoKit
import SwiftUI

struct WorkshopInventoryButton: View {
    @State private var showing = false

    var body: some View {
        Button("Plans and issues", systemImage: "list.bullet.rectangle") { showing = true }
            .sheet(isPresented: $showing) { WorkshopInventoryView() }
    }
}

private struct WorkshopInventoryView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var inventory = WorkshopInventoryModel()
    @State private var revision = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("Inventory", selection: $inventory.section) {
                    Text("Plans").tag(WorkshopInventoryModel.Section.plans)
                    Text("Issues").tag(WorkshopInventoryModel.Section.issues)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                TextField("Search plans and issues", text: $inventory.search).textFieldStyle(.roundedBorder)
                if inventory.loading {
                    ProgressView()
                    Spacer()
                } else if let error = inventory.error {
                    Text(error).foregroundStyle(Theme.destructive).textSelection(.enabled)
                    Spacer()
                } else if inventory.rows.isEmpty {
                    Text("No matches").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    List(inventory.rows) { item in
                        WorkshopInventoryRow(item: item, record: item.assignmentId.flatMap { app.seats.workshop.assignments[$0] })
                            .padding(.vertical, 6)
                    }
                    .listStyle(.plain)
                }
            }
            .padding()
            .navigationTitle("Plans and issues")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { revision += 1 }.disabled(inventory.loading)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 530, idealWidth: 640, minHeight: 450, idealHeight: 610)
        #endif
        .task(id: revision) { await inventory.load(app.inboxClient()) }
    }
}

private struct WorkshopInventoryRow: View {
    let item: WorkshopInventory.Item
    let record: SeatRecord?
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title).font(.headline)
            if !item.status.isEmpty && item.status != "unknown" && item.status != item.detail {
                Text(item.status).font(.subheadline).foregroundStyle(Theme.accent)
            }
            if !item.detail.isEmpty {
                Text(item.detail).lineLimit(3).foregroundStyle(.secondary)
            }
            HStack {
                if let record, record.assignmentState == "active", let id = record.agentId {
                    Button("Open Karigar") {
                        guard let host = app.inboxHost else { return }
                        app.openSeatSession(AgentRef(serverId: host.id, agentId: id))
                        dismiss()
                    }
                } else if let record, WorkshopStart(record) != nil {
                    WorkshopDiscussionButton(target: record, onOpen: { dismiss() })
                } else if item.assignmentId == nil {
                    WorkshopDiscussionButton(source: item, onOpen: { dismiss() })
                } else {
                    Text("Check assignment in Workshop").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open file") {
                    guard let host = app.inboxHost, let workspace = app.discussionWorkspace(on: host) else { return }
                    app.openSeatFile(workspace.directory + "/" + item.path, seatAgentId: nil)
                    dismiss()
                }
            }
            .buttonStyle(.borderless)
        }
    }
}
