import Foundation
import PaseoKit

// Read-only directory and one ordinary tail request. Keep payloads in memory
// and emit aggregate counts and timings only.
@MainActor func measureDailyUse(endpoint: String) async throws {
    let offer = PairingOffer.direct(serverId: "", endpoint: endpoint, useTls: false, password: nil)
    let hello = HelloOptions(clientId: "cid_probe" + UUID().uuidString, capabilities: HostStore.capabilities)
    let start = ContinuousClock.now
    let connection = try await DaemonConnection.connect(offer: offer, hello: hello)
    let connected = ContinuousClock.now
    do {
        let workspaces = try await directory("fetch_workspaces_request", sort: "activity_at", on: connection)
        let agents = try await directory("fetch_agents_request", sort: "updated_at", on: connection)
        let directoryElapsed = connected.duration(to: .now)
        print("DAILY live connectMS=\(milliseconds(start.duration(to: connected))) helloToDirectoryMS=\(milliseconds(directoryElapsed)) workspacePages=\(workspaces.pages) workspaces=\(workspaces.entries.count) agentPages=\(agents.pages) agents=\(agents.entries.count)")
        if let id = agents.entries.lazy.compactMap({ ($0["agent"] ?? $0)["id"]?.stringValue }).first {
            let tailStart = ContinuousClock.now
            var params: [String: JSONValue] = ["agentId": .string(id), "direction": "tail", "limit": 40, "projection": "projected"]
            if await connection.serverInfo?.hasFeature("wholeTurnTimeline") == true { params["wholeTurns"] = true }
            let response = try await connection.request("fetch_agent_timeline_request", params, timeout: .seconds(15))
            let payload = try checkedPayload(response)
            let elapsed = tailStart.duration(to: .now)
            print("DAILY live tailMS=\(milliseconds(elapsed)) entries=\(payload["entries"]?.arrayValue?.count ?? 0)")
        }
    } catch {
        await connection.close()
        throw error
    }
    await connection.close()
}

private func directory(_ request: String, sort: String, on connection: DaemonConnection) async throws
    -> (entries: [JSONValue], pages: Int)
{
    var filter: [String: JSONValue] = ["includeBackground": false]
    if request == "fetch_agents_request" { filter["includeArchived"] = false }
    var params: [String: JSONValue] = ["filter": .object(filter),
        "sort": [["key": .string(sort), "direction": "desc"]], "page": ["limit": 200]]
    if request == "fetch_agents_request" { params["scope"] = "active" }
    var entries: [JSONValue] = []
    var cursors: Set<String> = []
    var pages = 0
    while true {
        let response = try await connection.request(request, params, timeout: .seconds(15))
        let payload = try checkedPayload(response)
        entries.append(contentsOf: payload["entries"]?.arrayValue ?? [])
        pages += 1
        let info = payload["pageInfo"]
        guard info?["hasMore"]?.boolValue == true else { return (entries, pages) }
        guard let cursor = info?["nextCursor"]?.stringValue, !cursor.isEmpty, cursors.insert(cursor).inserted else {
            throw DailyUseProbeError.invalidResponse
        }
        params["page"] = ["limit": 200, "cursor": .string(cursor)]
    }
}

private func checkedPayload(_ response: JSONValue) throws -> JSONValue {
    guard let payload = response["payload"], payload["error"] == nil || payload["error"] == .null else {
        throw DailyUseProbeError.invalidResponse
    }
    return payload
}

private func milliseconds(_ duration: Duration) -> String {
    let value = Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    return String(format: "%.2f", value)
}

private enum DailyUseProbeError: Error { case invalidResponse }
