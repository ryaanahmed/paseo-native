// Local notifications for agent attention (finished / needs permission / error), and on iOS for the inbox.
// daemon 的 shouldNotify 统一选择接收端，客户端不绕过跨设备通知决策。

import Foundation
import PaseoKit
import UserNotifications

/// What a notification is about, carried in its `userInfo` under `kind`.
enum NotificationKind: String {
    /// A session finished, needs approval or failed.
    case session
    /// A new message or card for him in the inbox.
    case inbox
    /// Something done from a notification's button went wrong.
    case actionFailure
    /// The Settings button that shows what a notification looks like.
    case test
}

/// Which notifications the app shows. iOS shows only the inbox's; the Mac shows every kind.
enum NotificationFilter {
    static func shows(_ kind: NotificationKind, onIOS: Bool) -> Bool {
        !onIOS || kind == .inbox
    }

    static func shows(_ kind: NotificationKind) -> Bool {
        #if os(iOS)
        shows(kind, onIOS: true)
        #else
        shows(kind, onIOS: false)
        #endif
    }

    /// A delivered notification's kind. One without a kind is a session's, as every notification was before kinds.
    static func kind(of userInfo: [AnyHashable: Any]) -> NotificationKind {
        (userInfo["kind"] as? String).flatMap(NotificationKind.init(rawValue:)) ?? .session
    }
}

@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()
    var onOpen: ((AgentRef) -> Void)?
    /// A tap on an inbox notification, with the conversation's id.
    var onOpenInbox: ((String) -> Void)?
    /// A button or the reply field of a notification; the app may be in the background.
    /// 做完（或失败）才返回：App 可能是被通知按钮从后台唤醒的，要等批准真正发到机器再让系统挂起。
    var onAction: ((AgentRef, NotificationAction) async -> Void)?

    /// allow / deny 带通知对应的待批准请求 id：只批准用户在通知上看到的那个请求，
    /// 它已处理过就不批（不能退而批准当时正好在等的别的请求）。
    enum NotificationAction { case reply(String), allow(requestId: String?), deny(requestId: String?) }

    private enum Category {
        static let finished = "paseo.finished", permission = "paseo.permission"
        static let reply = "paseo.reply", allow = "paseo.allow", deny = "paseo.deny"
    }

    func setUp() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // 回复会给会话发消息（可能让它去执行命令），和「允许」一样要先解锁。
        let reply = UNTextInputNotificationAction(identifier: Category.reply, title: String(localized: "回复", bundle: AppBuild.resources), options: [.authenticationRequired],
                                                  textInputButtonTitle: String(localized: "发送", bundle: AppBuild.resources), textInputPlaceholder: String(localized: "回复这个会话…", bundle: AppBuild.resources))
        let allow = UNNotificationAction(identifier: Category.allow, title: String(localized: "允许", bundle: AppBuild.resources), options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: Category.deny, title: String(localized: "拒绝", bundle: AppBuild.resources), options: [.destructive])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Category.finished, actions: [reply], intentIdentifiers: []),
            UNNotificationCategory(identifier: Category.permission, actions: [allow, deny], intentIdentifiers: []),
        ])
        #if DEBUG
        // PASEO_NO_NOTIFY=1: no permission prompt (simulator screenshots, where nobody can tap it).
        if ProcessInfo.processInfo.environment["PASEO_NO_NOTIFY"] == "1" { return }
        #endif
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    /// requestId：permission 时这条通知对应的待批准请求（只有一个时才有），按钮只处理它。
    /// 主标题用侧栏的行名（workspaceTitle：工作区标题，没有就是会话标题）；不要副标题；正文是 daemon 给的摘要
    /// （完成时是会话最后一条回复，需要批准时是请求内容，同官方 App）。
    func post(_ e: AttentionEvent, hostLabel: String, workspaceTitle: String, agentTitle: String, requestId: String? = nil) {
        guard AppDefaults.store.object(forKey: "notifications") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        switch e.reason {
        case "permission": content.title = String(localized: "需要你批准 · \(workspaceTitle)", bundle: AppBuild.resources)
        case "error": content.title = String(localized: "出错了 · \(workspaceTitle)", bundle: AppBuild.resources)
        default: content.title = String(localized: "完成 · \(workspaceTitle)", bundle: AppBuild.resources)
        }
        content.body = e.body
        content.sound = AppDefaults.store.object(forKey: "notifications.sound") as? Bool ?? true ? .default : nil
        content.categoryIdentifier = e.reason == "permission" ? Category.permission : Category.finished
        content.threadIdentifier = e.serverId + ":" + e.agentId
        var info: [String: Any] = ["serverId": e.serverId, "agentId": e.agentId]
        if let requestId { info["requestId"] = requestId }
        content.userInfo = info
        deliver(content, kind: .session)
    }

    /// A new message or card for him. A later one in the same conversation replaces it.
    func postInbox(_ conversation: InboxConversation) {
        let content = UNMutableNotificationContent()
        content.title = conversation.seat.isEmpty ? conversation.subject : conversation.seat + " · " + conversation.subject
        content.body = conversation.snippet
        content.sound = AppDefaults.store.object(forKey: "notifications.sound") as? Bool ?? true ? .default : nil
        content.threadIdentifier = "inbox"
        content.userInfo = ["inboxConversation": conversation.id]
        deliver(content, kind: .inbox, identifier: "inbox:" + conversation.id)
    }

    /// Something done from a notification went wrong; say so instead of failing silently.
    func postFailure(_ title: String, body: String, ref: AgentRef) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.threadIdentifier = ref.serverId + ":" + ref.agentId
        content.userInfo = ["serverId": ref.serverId, "agentId": ref.agentId]
        deliver(content, kind: .actionFailure)
    }

    func test() {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "测试通知", bundle: AppBuild.resources)
        content.body = String(localized: "会话完成、需要批准或出错时会这样提醒你。", bundle: AppBuild.resources)
        content.sound = AppDefaults.store.object(forKey: "notifications.sound") as? Bool ?? true ? .default : nil
        deliver(content, kind: .test)
    }

    /// Every notification the app posts goes through here, so the filter decides each one.
    private func deliver(_ content: UNMutableNotificationContent, kind: NotificationKind, identifier: String = UUID().uuidString) {
        guard NotificationFilter.shows(kind) else { return }
        content.userInfo["kind"] = kind.rawValue
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    func permissionLabel() async -> String {
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: String(localized: "已允许", bundle: AppBuild.resources)
        case .denied: String(localized: "已拒绝（到系统设置里打开）", bundle: AppBuild.resources)
        default: String(localized: "未决定", bundle: AppBuild.resources)
        }
    }

    // 用完成回调的写法并在主线程回调：async 写法的完成回调落在后台线程，iOS 的 UIKit 会断言失败直接闪退
    // （点通知打开 App 时崩在 _updateSnapshotAndStateRestorationWithAction）。macOS 不检查，所以以前没发现。
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        let info = response.notification.request.content.userInfo
        let s = info["serverId"] as? String, a = info["agentId"] as? String
        let inboxConversation = info["inboxConversation"] as? String
        let requestId = info["requestId"] as? String
        let text = (response as? UNTextInputNotificationResponse)?.userText.trimmingCharacters(in: .whitespacesAndNewlines)
        let action = response.actionIdentifier
        Task { @MainActor in
            if action == UNNotificationDismissActionIdentifier {
                completionHandler()
                return
            }
            if let inboxConversation {
                self.onOpenInbox?(inboxConversation)
                completionHandler()
                return
            }
            if let s, let a {
                let ref = AgentRef(serverId: s, agentId: a)
                switch action {
                case Category.reply: if let text, !text.isEmpty { await self.onAction?(ref, .reply(text)) }
                case Category.allow: await self.onAction?(ref, .allow(requestId: requestId))
                case Category.deny: await self.onAction?(ref, .deny(requestId: requestId))
                default: self.onOpen?(ref)
                }
            }
            // 主线程上回调（见上面的说明）。
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        // The app posts only what the filter allows; this also keeps anything delivered from elsewhere off an iPhone
        // screen while the app is in front.
        let shows = NotificationFilter.shows(NotificationFilter.kind(of: notification.request.content.userInfo))
        completionHandler(shows ? [.banner, .sound] : [])
    }
}
