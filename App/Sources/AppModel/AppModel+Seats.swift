import Foundation
import PaseoKit

// The Seats page's ties to the rest of the client: it reads from the inbox's host, polls only while in front,
// joins each seat to its session and workers on the daemon and its conversations in the inbox, and opens plans
// as file tabs on that host.

extension AppModel {
    /// Every seat's block, in the record's order, or the inbox's seats while the readout is missing.
    var seatBlocks: [SeatBlock] { SeatsPage.blocks(state: seats.state, inboxSeats: inbox.list.seats) }

    /// The seat's session, found by its agent id on the inbox's host first.
    func seatSession(_ block: SeatBlock) -> (host: HostStore, agent: Agent)? {
        let found = SeatsPage.session(agentId: block.agentId, hosts: hosts.map { ($0.id, $0.agents) }, preferred: inbox.hostId)
        guard let found, let host = host(found.serverId) else { return nil }
        return (host, found.agent)
    }

    func openSeats() {
        guard inbox.isShown else { return }
        destination = .seats
        revealDetail += 1
        Task { await pollSeats(force: true) }
    }

    /// Reads the readout when a poll is due: once a minute while the page is in front, never otherwise.
    func pollSeats(force: Bool = false) async {
        guard destination == .seats else { return }
        guard force || seats.isDue(now: Date(), frontmost: true) else { return }
        await seats.refresh(client: inboxClient())
    }

    /// Runs for the life of the main window.
    func runSeatsPolling() async {
        while !Task.isCancelled {
            await pollSeats()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    func openSeatSession(_ block: SeatBlock) {
        guard let session = seatSession(block) else { return }
        open(AgentRef(serverId: session.host.id, agentId: session.agent.id))
        revealDetail += 1
    }

    /// Opens a plan's brief file, or the plan file itself, as a file tab on the inbox's host. Paths in the
    /// readout are relative to the workspace root, which is the seat session's directory; the tab opens in the
    /// seat's workspace, or in the host workspace whose directory holds the file.
    func openSeatPlan(_ plan: SeatPlan, of block: SeatBlock) {
        guard let path = plan.openPath else { return }
        openSeatFile(path, of: block)
    }

    /// Opens a file on the inbox's host as a file tab: a relative path is taken from the seat session's
    /// directory. The tab opens in the seat's workspace, else in the host workspace whose directory holds it.
    func openSeatFile(_ raw: String, of block: SeatBlock) {
        guard let host = inboxHost else { return }
        let seat = block.agentId.flatMap { host.agents[$0] }
        let (path, line) = inboxFilePath(raw, base: seat?.cwd)
        guard path.hasPrefix("/") else { return }
        let workspaceId = seat?.workspaceId ?? host.workspaces.values
            .filter { path.hasPrefix($0.directory.hasSuffix("/") ? $0.directory : $0.directory + "/") }
            .max { $0.directory.count < $1.directory.count }?.id
        guard let workspaceId else { return }
        openFile(path, line: line, in: WorkspaceRef(serverId: host.id, workspaceId: workspaceId))
    }

    /// Opens one of the seat's conversations in the Inbox.
    func openSeatConversation(_ id: String) {
        openInbox()
        Task { await inbox.select(id, client: inboxClient()) }
    }

    func readSeatHealth(_ seat: String) {
        Task { await seats.readHealth(seat: seat, client: inboxClient()) }
    }
}
