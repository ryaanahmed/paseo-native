import Foundation

/// A link that opens one session, from a notification, a copied link or `open` in a terminal: paseonative://agent/<serverId>/<agentId>
enum SessionLink {
    static let scheme = "paseonative"

    static func url(serverId: String, agentId: String) -> URL? {
        var c = URLComponents()
        c.scheme = scheme
        c.host = "agent"
        c.path = "/" + serverId + "/" + agentId
        return c.url
    }

    static func parse(_ url: URL) -> (serverId: String, agentId: String)? {
        guard url.scheme == scheme, url.host == "agent" else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return nil }
        return (parts[0], parts[1])
    }
}
