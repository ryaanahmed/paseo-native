import PaseoKit
import CoreImage
import SwiftUI

struct AddHostView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var scanning = false
    @State private var label = ""
    @State private var password = ""
    @State private var error: String?
    /// "link" (pairing link through the relay) or "direct" (address).
    @State private var method = "link"
    @State private var address = ""
    @State private var useTls = false
    @State private var connecting = false

    var body: some View {
        NavigationStack {
            Form {
                Picker("方式", selection: $method) {
                    // 分段控件不会截断文字，每段等宽取最长那段；标签太长（英文版尤其）会把整个表单撑出窗口，
                    // 两侧被裁掉。中继/加密说明放在下面的 footer 里。
                    Text("配对链接").tag("link")
                    Text("直连地址").tag("direct")
                }
                .pickerStyle(.segmented).labelsHidden()
                if method == "direct" {
                    Section {
                        TextField("地址", text: $address, prompt: Text(verbatim: "192.168.1.10:6767 或 localhost"))
                            .font(.ui(.body)).autocorrectionDisabled()
                        Toggle("使用 TLS（wss）", isOn: $useTls)
                    } footer: {
                        Text("直连不经过中继，也没有端到端加密，只适合本机或可信的局域网。daemon 默认只监听 127.0.0.1:6767，别的设备要连需要它监听局域网地址；用域名连还要在 daemon 里允许该主机名。")
                    }
                } else {
                Section {
                    TextField("配对链接", text: $link, prompt: Text(verbatim: "https://app.paseo.sh/#offer=… 或 relay://…"), axis: .vertical)
                        .lineLimit(3...6)
                        .font(.ui(.body))
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    #if os(iOS)
                    Button("扫描二维码", systemImage: "qrcode.viewfinder") { scanning = true }
                        .sheet(isPresented: $scanning) { QRScannerSheet { link = $0 } }
                    Button("从剪贴板粘贴", systemImage: "doc.on.clipboard") {
                        link = UIPasteboard.general.string ?? ""
                    }
                    #endif
                } footer: {
                    Text("经中继连接，端到端加密。在电脑上运行 paseo daemon pair，扫它显示的二维码或复制链接。链接等同于这台机器的钥匙，只保存在本机钥匙串里。")
                }
                }
                Section {
                    // iOS forms show only the prompt, so it carries the label there.
                    #if os(iOS)
                    TextField("名字", text: $label, prompt: Text("名字（留空用机器自己的名字）"))
                    SecureField("daemon 密码", text: $password, prompt: Text("daemon 密码（没设可留空）"))
                    #else
                    TextField("名字", text: $label, prompt: Text("留空用机器自己的名字"))
                    SecureField("daemon 密码", text: $password, prompt: Text("没设可留空"))
                    #endif
                }
                if let error {
                    Text(error).foregroundStyle(Theme.destructive)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("添加机器")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if connecting { ProgressView().controlSize(.small) }
                    else {
                        Button(method == "direct" ? "连接并添加" : "添加") { add() }
                            .disabled((method == "direct" ? address : link).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 400)
        #endif
    }

    private func add() {
        error = nil
        connecting = true
        let addingLink = method == "link"
        Task {
            defer { connecting = false }
            do {
                if addingLink {
                    try await model.addHost(link: link, label: label, password: password)
                } else {
                    _ = try await model.addDirectHost(address: address, useTls: useTls, label: label, password: password)
                }
                dismiss()
            } catch {
                self.error = addingLink
                    ? String(localized: "链接无效：\(error)", bundle: AppBuild.resources)
                    : String(localized: "连不上：\(error)", bundle: AppBuild.resources)
            }
        }
    }
}

struct HostsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Binding var showAddHost: Bool
    var tabPicker: Binding<Int>? = nil

    var body: some View {
        NavigationStack {
            Form {
                Section("已添加的机器") {
                    ForEach(model.hosts) { host in
                        NavigationLink {
                            HostDetailView(host: host)
                        } label: {
                            HStack(spacing: 10) {
                                HostStatusDot(state: host.state)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) { Text(host.label); LatencyBadge(host: host, size: 12) }
                                    Text([host.serverInfo?.hostname, host.serverInfo?.version.map { "paseo \($0)" }, host.state.label]
                                        .compactMap { $0 }.joined(separator: " · "))
                                        .font(.ui(.caption)).foregroundStyle(Theme.muted).lineLimit(1)
                                }
                            }
                        }
                    }
                    Button("添加机器", systemImage: "plus") {
                        dismiss()
                        showAddHost = true
                    }
                }
            }
            .formStyle(.grouped)
            .toolbar {
                #if os(iOS)
                if let tabPicker {
                    ToolbarItem(placement: .principal) { SettingsTabPicker(tab: tabPicker) }
                        .compatibleSharedBackgroundHidden()
                }
                #endif
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 360)
        #endif
    }
}

/// Long text with copy (diagnostics).
struct TextReportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let text: String

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.ui(.headline)).lineLimit(1)
                Spacer()
                Button { Pasteboard.copy(text) } label: { Text("复制").mobileTouchTarget() }
                Button { dismiss() } label: { Text("完成").mobileTouchTarget() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            ScrollView { Text(text).font(.ui(size: 11)).textSelection(.enabled).padding(12)
                .frame(maxWidth: .infinity, alignment: .leading) }
        }
        .macOnly { $0.frame(minWidth: 640, minHeight: 480) }
    }
}

/// Machine identity colours (official host badges).
enum HostColor {
    static let all: [(name: String, label: String, color: SwiftUI.Color)] = [
        ("blue", String(localized: "蓝", bundle: AppBuild.resources), .blue), ("green", String(localized: "绿", bundle: AppBuild.resources), .green), ("orange", String(localized: "橙", bundle: AppBuild.resources), .orange), ("purple", String(localized: "紫", bundle: AppBuild.resources), .purple),
        ("pink", String(localized: "粉", bundle: AppBuild.resources), .pink), ("teal", String(localized: "青", bundle: AppBuild.resources), .teal), ("red", String(localized: "红", bundle: AppBuild.resources), .red), ("yellow", String(localized: "黄", bundle: AppBuild.resources), .yellow),
    ]
    static func color(for serverId: String) -> SwiftUI.Color? {
        let name = AppDefaults.store.string(forKey: "hostColor." + serverId) ?? ""
        return all.first { $0.name == name }?.color
    }
}

enum QRCode {
    static func image(_ text: String) -> Image? {
        let f = CIFilter(name: "CIQRCodeGenerator")
        f?.setValue(Data(text.utf8), forKey: "inputMessage")
        f?.setValue("M", forKey: "inputCorrectionLevel")
        guard let out = f?.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return Image(decorative: cg, scale: 1)
    }
}

struct HostDetailView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let host: HostStore
    @State private var label = ""
    @State private var password = ""
    @State private var confirmRemove = false
    @State private var pairing: String?
    @State private var status: HostStore.DaemonStatus?
    @State private var busy: String?
    @State private var result: String?
    @State private var report: String?
    @AppStorage private var color: String

    init(host: HostStore) {
        self.host = host
        _color = AppStorage(wrappedValue: "", "hostColor." + host.id, store: AppDefaults.store)
    }

    var body: some View {
        Form {
            Section("状态") {
                LabeledContent("连接", value: host.state.label)
                if let t = host.latencyText { LabeledContent("延迟", value: t) }
                if let info = host.serverInfo {
                    LabeledContent("主机名", value: info.hostname ?? "—")
                    LabeledContent("版本", value: info.version ?? "—")
                }
                if host.isLocalConnection {
                    LabeledContent("本机连接", value: "127.0.0.1")
                } else {
                    LabeledContent(host.offer.isDirect ? "直连" : "中继", value: host.offer.directEndpoint ?? host.offer.relayEndpoint)
                }
                LabeledContent("会话 / 工作区", value: "\(host.agents.count) / \(host.workspaces.count)")
                if host.automaticConnectionPaused {
                    Button("恢复自动连接") { model.setAutomaticConnectionPaused(host: host, false) }
                    if host.automaticConnectionExpired {
                        Text("每 30 分钟重连已持续 24 小时，仍未连上，已自动暂停。")
                            .font(.ui(.caption)).foregroundStyle(Theme.muted)
                    }
                    Text("仅暂停这台设备连接该机器；不会关闭远端服务，也不会删除配对信息。")
                        .font(.ui(.caption)).foregroundStyle(Theme.muted)
                } else {
                    HStack {
                        Button("立即重连") { host.reconnectNow() }.disabled(host.state == .connected)
                        Button("暂停自动连接") { model.setAutomaticConnectionPaused(host: host, true) }
                    }
                    if case .offline(let message, _) = host.state {
                        Text("先按原有节奏重试，最长间隔 30 秒；离线满 15 分钟后改为每 30 分钟检查，再持续 24 小时仍无法连接就自动暂停。")
                            .font(.ui(.caption)).foregroundStyle(Theme.muted).help(message)
                    }
                }
            }
            Section("这台机器") {
                NavigationLink("daemon 设置") { DaemonSettingsView(host: host) }
                if let s = status {
                    LabeledContent("daemon", value: [s.version.map { "v" + $0 }, s.pid.map { "pid \($0)" },
                                                     s.startedAt.map { String(localized: "启动于 \(formatTimestamp($0))", bundle: AppBuild.resources) }].compactMap { $0 }.joined(separator: " · "))
                }
                HStack {
                    Button("诊断报告") { run(String(localized: "生成诊断中", bundle: AppBuild.resources)) { report = try await host.diagnostics() } }
                    Spacer()
                    if let busy { ProgressView().controlSize(.small); Text(busy).foregroundStyle(Theme.muted) }
                }
                .disabled(busy != nil || host.state != .connected)
                if let result { Text(result).font(.ui(size: 12)).foregroundStyle(Theme.muted) }
            }
            Section {
                if let pairing {
                    HStack(alignment: .top, spacing: 16) {
                        if let qr = QRCode.image(pairing) { qr.interpolation(.none).resizable().frame(width: 160, height: 160) }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("在另一台设备的 Paseo 里扫码或粘贴链接，就能连上这台机器。").font(.ui(size: 12))
                            Text("配对链接等同这台机器的钥匙，不要发到聊天或公开的地方。").font(.ui(size: 12)).foregroundStyle(Theme.dotWarning)
                            HStack {
                                Button("复制链接") { Pasteboard.copy(pairing) }
                                Button("隐藏") { self.pairing = nil }
                            }
                        }
                    }
                } else {
                    Button("显示配对二维码和链接") { run(String(localized: "获取中", bundle: AppBuild.resources)) { pairing = try await host.pairingLink() } }
                        .disabled(host.state != .connected)
                }
            } header: { Text("添加到其他设备") }
            Section("外观") {
                Picker("颜色", selection: $color) {
                    Text("无").tag("")
                    ForEach(HostColor.all, id: \.name) { c in
                        Label { Text(c.label) } icon: { Image(systemName: "circle.fill").foregroundStyle(c.color) }.tag(c.name)
                    }
                }
                Text("在侧栏和会话标题里用来区分机器").font(.ui(size: 11)).foregroundStyle(Theme.muted)
            }
            LabelsManager(host: host)
            PluginsSection(host: host)
            Section("名字") {
                TextField("名字", text: $label)
                    .onSubmit { model.rename(host: host.id, to: label) }
            }
            Section {
                SecureField("新密码", text: $password)
                Button("保存密码") { model.setPassword(host: host.id, password.isEmpty ? nil : password); password = "" }
            } header: {
                Text("daemon 密码")
            } footer: {
                Text(host.offer.password == nil ? "未设置" : "已保存在钥匙串")
            }
            Section {
                Button("移除这台机器", role: .destructive) { confirmRemove = true }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(host.label)
        .onAppear { label = host.label }
        .task(id: host.state == .connected) { status = try? await host.daemonStatus() }
        .onDisappear {
            pairing = nil
            if label != host.label, !label.isEmpty { model.rename(host: host.id, to: label) }
        }
        .sheet(isPresented: Binding(get: { report != nil }, set: { if !$0 { report = nil } })) {
            TextReportSheet(title: "诊断报告", text: report ?? "")
        }
        .confirmationDialog("移除「\(host.label)」？", isPresented: $confirmRemove) {
            Button("移除", role: .destructive) { model.removeHost(host.id); dismiss() }
        } message: {
            Text("只删除本机保存的配对信息，不影响那台机器。")
        }
    }

    private func run(_ label: String, _ work: @escaping () async throws -> Void) {
        busy = label
        result = nil
        Task {
            do { try await work() } catch { result = String(localized: "失败：\(error)", bundle: AppBuild.resources) }
            busy = nil
        }
    }
}
