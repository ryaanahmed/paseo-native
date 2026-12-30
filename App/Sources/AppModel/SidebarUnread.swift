import PaseoKit

@MainActor extension AppModel {
    func sidebarUnreadIndex() -> [String: [AgentRef]] { makeSidebar().unread }

    /// A Karkhana row owns one chat. Sessions counts every unread child of the workspace once.
    static func sidebarUnread(groups: [SessionGroup], sessions: [String: [Agent]]) -> [String: [AgentRef]] {
        var result: [String: [AgentRef]] = [:]
        for group in groups {
            for row in group.rows {
                let agents = row.agent.workspaceId.flatMap { sessions[row.serverId + "|" + $0] } ?? [row.agent]
                for agent in agents where agent.bucket == .attention {
                    result[group.rowKey(row), default: []].append(AgentRef(serverId: row.serverId, agentId: agent.id))
                }
            }
        }
        for key in result.keys { result[key]!.sort { $0.agentId < $1.agentId } }
        return result
    }

    static func unread(in group: SessionGroup, index: [String: [AgentRef]]) -> [AgentRef] {
        group.rows.flatMap { index[group.rowKey($0)] ?? [] }
    }
}
