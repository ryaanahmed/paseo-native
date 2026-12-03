// Plugin timeline rows and the read-only plugin list a daemon reports. See docs/protocol/05-plugins.md §2.
// This client never installs, removes, enables, disables, reloads or configures plugins.

import PaseoKit
import SwiftUI

struct PluginRowView: View {
    let rowId: String
    let pluginId: String
    let kind: String
    let data: JSONValue

    var body: some View {
        UnknownPluginRow(pluginId: pluginId, kind: kind, data: data)
    }
}

/// Plugin rows without a native renderer: a compact card with the data's text, if any.
private struct UnknownPluginRow: View {
    let pluginId: String
    let kind: String
    let data: JSONValue

    var body: some View {
        let text = data["text"]?.stringValue ?? data["message"]?.stringValue ?? data["summary"]?.stringValue
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "puzzlepiece.extension").foregroundStyle(Theme.muted)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(pluginId) · \(kind)").font(.ui(size: 11)).foregroundStyle(Theme.extraMuted)
                if let text { Text(text).font(.ui(size: Theme.base)).textSelection(.enabled) }
            }
        }
        .padding(.vertical, 2)
        .help("插件条目（原生客户端还没有这个插件的专门界面）")
    }
}

// MARK: Plugin list

/// Settings → machine → 插件: what the daemon has installed and whether each one runs.
struct PluginsSection: View {
    let host: HostStore

    var body: some View {
        Section("插件") {
            if host.daemonConfig != nil && !host.pluginsGloballyEnabled {
                Label("这台机器的插件总开关没开，所有插件都不会运行", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.dotWarning)
            }
            if host.plugins.isEmpty { Text("没有安装插件").foregroundStyle(Theme.muted) }
            ForEach(host.plugins) { p in
                HStack {
                    Circle().fill(p.isRunning ? Theme.dotSuccess : p.status == "failed" ? Theme.destructive : Theme.extraMuted).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.name)
                        if let e = p.error { Text(e).font(.ui(.caption)).foregroundStyle(Theme.destructive).lineLimit(2) }
                    }
                    Spacer()
                    Text(p.isRunning ? "运行中" : p.status == "failed" ? "加载失败" : "已停用").font(.ui(.caption)).foregroundStyle(Theme.muted)
                }
            }
        }
    }
}
