// Design tokens. Colours follow the owner's Zed themes: GitHub Light High Contrast (the github-theme
// extension) in light mode and Zed's built-in Gruvbox Dark Soft in dark mode. Sizes follow the official
// app's tokens (vendor/paseo/packages/app/src/styles/theme.ts, docs/ui/01-official-layout.md §6).

import CoreText
import PaseoKit
import SwiftUI

#if os(macOS)
import AppKit
typealias PlatformColor = NSColor
typealias PlatformFont = NSFont
typealias PlatformView = NSView
#else
import UIKit
typealias PlatformColor = UIColor
typealias PlatformFont = UIFont
typealias PlatformView = UIView
#endif

extension Color {
    init(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) {
        func make(_ hex: UInt32, _ alpha: CGFloat) -> PlatformColor {
            PlatformColor(red: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
                          blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
        }
        #if os(macOS)
        self.init(nsColor: NSColor(name: nil) {
            $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? make(dark, darkAlpha) : make(light, lightAlpha)
        })
        #else
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? make(dark, darkAlpha) : make(light, lightAlpha) })
        #endif
    }
}

enum Theme {
    // Each token names the Zed theme key it comes from, light first, then dark.

    // editor.background
    static let surface0 = Color(light: 0xffffff, dark: 0x32302f)
    // surface.background
    static let surface1 = Color(light: 0xeff2f5, dark: 0x3b3735)
    // editor.subheader.background (light), element.hover (dark): code blocks, chips, keycaps
    static let surface2 = Color(light: 0xe6eaef, dark: 0x494340)
    // element.background (light), element.selected (dark)
    static let surface3 = Color(light: 0xe0e6eb, dark: 0x5b524c)
    // panel.background
    static let surfaceSidebar = Color(light: 0xeff2f5, dark: 0x3b3735)
    /// Selected row in the sidebar and in lists: ghost_element.selected.
    static let selection = Color(light: 0xe0e6eb, dark: 0x5b524c)
    /// Selected text: the local player's selection colour.
    static let textSelection = Color(light: 0x006edb, dark: 0x83a598, lightAlpha: 0x66 / 255.0, darkAlpha: 0x3d / 255.0)
    // text
    static let foreground = Color(light: 0x010409, dark: 0xfbf1c7)
    // text.placeholder (light; the high-contrast theme's text.muted equals text), text.muted (dark)
    static let muted = Color(light: 0x454c54, dark: 0xc5b597)
    // text.disabled (light), text.placeholder (dark)
    static let extraMuted = Color(light: 0x59636e, dark: 0x998b78)
    // border
    static let border = Color(light: 0x454c54, dark: 0x5b534d)
    // border.variant
    static let borderAccent = Color(light: 0x454c54, dark: 0x494340)
    /// Prominent buttons and selected controls: border.focused (light), the blue of accents (dark),
    /// which keeps white button text readable.
    static let accent = Color(light: 0x0349b4, dark: 0x458588)
    // text.accent: links and highlighted text
    static let accentBright = Color(light: 0x023b95, dark: 0x83a598)
    // error
    static let destructive = Color(light: 0x86061d, dark: 0xfb4a35)

    // Status dots: the .border variants in light mode, where the plain status colours are near black.
    // success
    static let dotSuccess = Color(light: 0x26a148, dark: 0xb7bb26)
    // error
    static let dotDanger = Color(light: 0xee5a5d, dark: 0xfb4a35)
    // warning
    static let dotWarning = Color(light: 0xb58407, dark: 0xf9bd2f)
    // info
    static let dotRunning = Color(light: 0x368cf9, dark: 0x83a598)

    // created
    static let diffAdd = Color(light: 0x024c1a, dark: 0xb7bb26)
    // deleted
    static let diffRemove = Color(light: 0x86061d, dark: 0xfb4a35)

    /// Font size step from settings (-1 small … +2 largest); views refresh via RootView's `.id`.
    private static var fontStep: CGFloat { CGFloat(AppDefaults.store.integer(forKey: "fontStep")) }
    // Official defaults (app/src/hooks/use-settings/storage.ts): desktop UI 14 / content 15, native 15 / 16.
    #if os(macOS)
    static var base: CGFloat { 14 + fontStep }
    static var content: CGFloat { 15 + fontStep }
    #else
    static var base: CGFloat { 15 + fontStep }
    static var content: CGFloat { 16 + fontStep }
    #endif
    static var code: CGFloat { 12 + fontStep }
    /// Chat column width from settings (0 = full width).
    static var chatMaxWidth: CGFloat {
        let w = AppDefaults.store.integer(forKey: "contentWidth")
        return w == 0 ? (AppDefaults.store.object(forKey: "contentWidth") == nil ? 820 : .infinity) : CGFloat(w)
    }

    /// A line of 72 characters in the regular content face, capped by the chat width setting.
    @MainActor static var inboxColumnWidth: CGFloat {
        let size = content
        if let width = inboxWidths[size] { return min(width, chatMaxWidth) }

        let font = AppFont.platform(size: size) as CTFont
        var character: UniChar = 0x30 // "0"
        var glyph: CGGlyph = 0
        CTFontGetGlyphsForCharacters(font, &character, &glyph, 1)
        let width = 72 * CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, nil, 1)

        // Settings offer four sizes. Bound the cache if defaults supply other values.
        if inboxWidths.count >= 8 { inboxWidths.removeAll(keepingCapacity: true) }
        inboxWidths[size] = width
        return min(width, chatMaxWidth)
    }

    @MainActor private static var inboxWidths: [CGFloat: CGFloat] = [:]
}

/// The interface face: the buffer font the owner uses in Zed, or the system monospaced font where that font
/// is not installed (iPhone, iPad, another Mac). Characters the face lacks, such as CJK, fall back through
/// the system's cascade list.
enum AppFont {
    static let zedBufferFamily = "Consolas"
    static let zedFontInstalled: Bool = PlatformFont(name: zedBufferFamily, size: 12) != nil

    /// AppKit / UIKit text views. A weight the family has no face for renders in the regular face.
    /// Each size and weight is looked up once: matching a descriptor is a CoreText search, and the
    /// composer and reply text ask for the same few fonts on every layout.
    static func platform(size: CGFloat, weight: PlatformFont.Weight = .regular) -> PlatformFont {
        let key = FontKey(size: size, weight: weight.rawValue)
        fontLock.lock()
        defer { fontLock.unlock() }
        if let font = fonts[key] { return font }
        let font: PlatformFont
        if zedFontInstalled {
            font = face(size: size, weight: hasFace(weight: weight.rawValue) ? weight : .regular)
        } else {
            font = PlatformFont.monospacedSystemFont(ofSize: size, weight: weight)
        }
        // Sizes come from a handful of settings; the limit only guards against a caller passing many.
        if fonts.count >= 64 { fonts.removeAll(keepingCapacity: true) }
        fonts[key] = font
        return font
    }

    /// Whether a size and weight has been looked up and kept.
    static func holdsFont(size: CGFloat, weight: PlatformFont.Weight = .regular) -> Bool {
        fontLock.lock()
        defer { fontLock.unlock() }
        return fonts[FontKey(size: size, weight: weight.rawValue)] != nil
    }

    private struct FontKey: Hashable {
        let size: CGFloat
        let weight: CGFloat
    }
    /// Read from the main thread and from reply text built off it, so behind a lock.
    private static let fontLock = NSLock()
    nonisolated(unsafe) private static var fonts: [FontKey: PlatformFont] = [:]

    /// The installed face of the family nearest to a weight.
    private static func face(size: CGFloat, weight: PlatformFont.Weight) -> PlatformFont {
        #if os(macOS)
        let descriptor = NSFontDescriptor(fontAttributes: [.family: zedBufferFamily, .traits: [NSFontDescriptor.TraitKey.weight: weight.rawValue]])
        return NSFont(descriptor: descriptor, size: size) ?? NSFont(name: zedBufferFamily, size: size)!
        #else
        let descriptor = UIFontDescriptor(fontAttributes: [.family: zedBufferFamily, .traits: [UIFontDescriptor.TraitKey.weight: weight.rawValue]])
        return UIFont(descriptor: descriptor, size: size)
        #endif
    }

    /// Whether the family has a face at least as heavy as a weight above regular. With only Consolas Regular
    /// installed every heavier request answers no, so text renders regular rather than in a synthesised bold.
    static func hasFace(weight: CGFloat) -> Bool {
        if weight <= 0 { return true }
        return heaviestFaceWeight >= weight - 0.05
    }

    /// The weight of the family's heaviest installed face, read once.
    private static let heaviestFaceWeight: CGFloat = {
        guard zedFontInstalled else { return 0 }
        let resolved = face(size: 12, weight: .black)
        let traits = CTFontCopyTraits(resolved as CTFont) as NSDictionary
        return CGFloat((traits[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0)
    }()

    /// macOS draws text with font smoothing, which thickens every stroke; Consolas Regular gains about 18% ink.
    /// The stock client turns it off (`-webkit-font-smoothing: antialiased`) and Zed draws without it, so the
    /// app registers it off as its own default. A value the user sets for the app still wins. Call before the
    /// first text is drawn.
    static func registerRenderingDefaults() {
        #if os(macOS)
        UserDefaults.standard.register(defaults: ["AppleFontSmoothing": 0])
        #endif
    }

    /// The platform's size for a text style, so styled text keeps the system's proportions.
    static func size(of style: Font.TextStyle) -> CGFloat {
        #if os(macOS)
        let platformStyle: NSFont.TextStyle
        #else
        let platformStyle: UIFont.TextStyle
        #endif
        switch style {
        case .largeTitle: platformStyle = .largeTitle
        case .title: platformStyle = .title1
        case .title2: platformStyle = .title2
        case .title3: platformStyle = .title3
        case .headline: platformStyle = .headline
        case .subheadline: platformStyle = .subheadline
        case .callout: platformStyle = .callout
        case .footnote: platformStyle = .footnote
        case .caption: platformStyle = .caption1
        case .caption2: platformStyle = .caption2
        default: platformStyle = .body
        }
        return PlatformFont.preferredFont(forTextStyle: platformStyle).pointSize
    }
}

extension Font {
    /// Interface font at a fixed size (in place of `.system(size:weight:)`).
    static func ui(size: CGFloat, weight: Font.Weight = .regular) -> Font {
        guard AppFont.zedFontInstalled else { return .system(size: size, weight: weight, design: .monospaced) }
        let font = Font.custom(AppFont.zedBufferFamily, fixedSize: size)
        return AppFont.hasFace(weight: weight.platformValue) ? font.weight(weight) : font
    }

    /// Interface font for a text style (in place of `.caption`, `.headline` and the like). The stock client
    /// sets body text in its normal weight; `.headline` keeps the system's semibold where a face exists.
    static func ui(_ style: Font.TextStyle) -> Font {
        let weight: Font.Weight = style == .headline ? .semibold : .regular
        guard AppFont.zedFontInstalled else { return .system(style, design: .monospaced).weight(weight) }
        let font = Font.custom(AppFont.zedBufferFamily, size: AppFont.size(of: style), relativeTo: style)
        return AppFont.hasFace(weight: weight.platformValue) ? font.weight(weight) : font
    }
}

extension Font.Weight {
    /// The platform font weight (-1 … 1) for a SwiftUI weight.
    var platformValue: CGFloat {
        switch self {
        case .ultraLight: PlatformFont.Weight.ultraLight.rawValue
        case .thin: PlatformFont.Weight.thin.rawValue
        case .light: PlatformFont.Weight.light.rawValue
        case .medium: PlatformFont.Weight.medium.rawValue
        case .semibold: PlatformFont.Weight.semibold.rawValue
        case .bold: PlatformFont.Weight.bold.rawValue
        case .heavy: PlatformFont.Weight.heavy.rawValue
        case .black: PlatformFont.Weight.black.rawValue
        default: PlatformFont.Weight.regular.rawValue
        }
    }
}

/// The line between the main panes: sidebar, main pane and right panel, and under the title bar and the tab row.
/// One point of Zed's `border` colour, the strong pane border the owner wants in both modes.
struct PaneDivider: View {
    enum Direction { case vertical, horizontal }
    let direction: Direction

    init(_ direction: Direction) { self.direction = direction }

    static let thickness: CGFloat = 1

    var body: some View {
        switch direction {
        case .vertical: Rectangle().fill(Theme.border).frame(width: Self.thickness)
        case .horizontal: Rectangle().fill(Theme.border).frame(height: Self.thickness)
        }
    }
}

/// A vertical pane divider that resizes the column beside it by dragging. `column` is the window side that column
/// is on: the sidebar (leading) widens as the edge moves right, the right panel (trailing) as it moves left.
struct PaneResizeHandle: View {
    enum Side { case leading, trailing }
    @Binding var width: Double
    let range: ClosedRange<Double>
    let column: Side
    let onEnd: () -> Void
    @State private var start: Double?

    var body: some View {
        PaneDivider(.vertical)
            .overlay {
                Color.clear.frame(width: 8).contentShape(Rectangle())
                    #if os(macOS)
                    .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    #endif
                    .gesture(DragGesture(minimumDistance: 1)
                        .onChanged { g in
                            let base = start ?? width
                            start = base
                            let moved = column == .leading ? g.translation.width : -g.translation.width
                            width = min(max(base + moved, range.lowerBound), range.upperBound)
                        }
                        .onEnded { _ in start = nil; onEnd() })
            }
    }
}

/// Light, dark or the system's mode, from settings. The default is light: the owner's Zed is set to its
/// light theme rather than to follow the system.
enum Appearance {
    static let key = "appearance"
    static let defaultValue = "light"
    static func colorScheme(_ value: String) -> ColorScheme? {
        value == "light" ? .light : value == "dark" ? .dark : nil
    }
}

/// Applies the chosen appearance and the interface font to a window's content.
struct AppTheme: ViewModifier {
    @AppStorage(Appearance.key, store: AppDefaults.store) private var appearance = Appearance.defaultValue

    func body(content: Content) -> some View {
        content
            .font(.ui(.body))
            .preferredColorScheme(Appearance.colorScheme(appearance))
    }
}

extension View {
    func appTheme() -> some View { modifier(AppTheme()) }
}

/// Leading status indicator: amber alert for needs_input, red/blue/green dots, nothing when done.
struct StatusDot: View {
    let bucket: StatusBucket

    var body: some View {
        Group {
            switch bucket {
            case .needsInput:
                Circle().fill(Theme.dotWarning).frame(width: 6, height: 6)
            case .failed:
                Circle().fill(Theme.dotDanger).frame(width: 6, height: 6)
            case .running:
                RunningRing()
            case .attention:
                Circle().fill(Theme.dotSuccess).frame(width: 6, height: 6)
            case .done:
                Color.clear.frame(width: 6, height: 6)
            }
        }
        .frame(width: 12, height: 12)
        .accessibilityLabel(accessibilityText)
        .accessibilityHidden(bucket == .done)
    }

    private var accessibilityText: String {
        switch bucket {
        case .needsInput: String(localized: "需要输入", bundle: AppBuild.resources)
        case .failed: String(localized: "失败", bundle: AppBuild.resources)
        case .running: String(localized: "运行中", bundle: AppBuild.resources)
        case .attention: String(localized: "待查看", bundle: AppBuild.resources)
        case .done: String(localized: "已完成", bundle: AppBuild.resources)
        }
    }
}

/// Running: a blue ring with a gap, turning (about one turn a second). Core Animation turns it: a
/// `TimelineView(.animation)` re-ran the window's SwiftUI graph every frame while any session was running,
/// which kept the main thread busy and made the timeline drop frames when scrolled. It turns with Reduce
/// Motion on, as the system's own progress spinners do: a still ring did not read as working.
struct RunningRing: View {
    var size: CGFloat = 10
    @Environment(\.self) private var environment
    #if os(iOS)
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    #endif

    var body: some View {
        SpinningRing(color: Theme.dotRunning.resolve(in: environment).cgColor, animating: animating)
            .frame(width: size, height: size)
            .allowsHitTesting(false)
            #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
                lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
            #endif
    }

    private var animating: Bool {
        #if os(iOS)
        !lowPower && environment.scenePhase == .active
        #else
        true
        #endif
    }
}

#if os(macOS)
private struct SpinningRing: NSViewRepresentable {
    let color: CGColor
    let animating: Bool
    func makeNSView(context: Context) -> SpinningRingView { SpinningRingView() }
    func updateNSView(_ view: SpinningRingView, context: Context) { view.color = color; view.animating = animating }
}
#else
private struct SpinningRing: UIViewRepresentable {
    let color: CGColor
    let animating: Bool
    func makeUIView(context: Context) -> SpinningRingView { SpinningRingView() }
    func updateUIView(_ view: SpinningRingView, context: Context) { view.color = color; view.animating = animating }
}
#endif

final class SpinningRingView: PlatformView {
    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()
    private let lineWidth: CGFloat = 1.6
    var animating = true { didSet { spin() } }
    var color: CGColor = PlatformColor.systemBlue.cgColor {
        didSet {
            track.strokeColor = color.copy(alpha: 0.25)
            arc.strokeColor = color
        }
    }

    init() {
        super.init(frame: .zero)
        #if os(macOS)
        wantsLayer = true
        let host = layer!
        #else
        isUserInteractionEnabled = false
        backgroundColor = .clear
        let host = layer
        #endif
        for l in [track, arc] {
            l.fillColor = nil
            l.lineWidth = lineWidth
            l.lineCap = .round
            host.addSublayer(l)
        }
        arc.strokeEnd = 0.7
        color = PlatformColor.systemBlue.cgColor
    }

    required init?(coder: NSCoder) { fatalError() }

    #if os(macOS)
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func layout() { super.layout(); place() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); spin() }
    #else
    override func layoutSubviews() { super.layoutSubviews(); place() }
    override func didMoveToWindow() { super.didMoveToWindow(); spin() }
    #endif

    private func place() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = CGPath(ellipseIn: bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2), transform: nil)
        for l in [track, arc] {
            l.bounds = bounds
            l.position = CGPoint(x: bounds.midX, y: bounds.midY)
            l.path = path
        }
        CATransaction.commit()
    }

    private func spin() {
        guard window != nil, animating else {
            arc.removeAnimation(forKey: "spin")
            return
        }
        guard arc.animation(forKey: "spin") == nil else { return }
        let a = CABasicAnimation(keyPath: "transform.rotation.z")
        a.fromValue = 0
        // Clockwise on screen; AppKit layers have y pointing up.
        #if os(macOS)
        a.toValue = -2 * Double.pi
        #else
        a.toValue = 2 * Double.pi
        #endif
        a.duration = 1
        a.repeatCount = .infinity
        a.isRemovedOnCompletion = false
        arc.add(a, forKey: "spin")
    }
}

struct HostStatusDot: View {
    let state: ConnectionState

    var body: some View {
        Circle().fill(color).frame(width: 8, height: 8)
            .accessibilityLabel(state.label)
    }

    private var color: Color {
        switch state {
        case .connected: Theme.dotSuccess
        case .connecting, .idle: Theme.dotWarning
        case .waiting, .offline, .failed: Theme.dotDanger
        case .paused: Theme.muted
        }
    }
}

extension ConnectionState {
    var label: String {
        switch self {
        case .idle: String(localized: "未连接", bundle: AppBuild.resources)
        case .connecting(let n): n == 0 ? String(localized: "连接中…", bundle: AppBuild.resources) : String(localized: "重连中（第 \(n + 1) 次）…", bundle: AppBuild.resources)
        case .connected: String(localized: "在线", bundle: AppBuild.resources)
        case .waiting(let m, _): String(localized: "离线：\(m)", bundle: AppBuild.resources)
        case .offline: String(localized: "离线", bundle: AppBuild.resources)
        case .paused: String(localized: "已暂停自动连接", bundle: AppBuild.resources)
        case .failed(let m, let needsPassword): needsPassword ? String(localized: "需要密码", bundle: AppBuild.resources) : String(localized: "连接失败：\(m)", bundle: AppBuild.resources)
        }
    }
}

extension View {
    /// Haptics on iPhone/iPad only (on a Mac it would buzz the trackpad under the cursor).
    @ViewBuilder func phoneFeedback<T: Equatable>(_ feedback: SensoryFeedback, trigger: T) -> some View {
        #if os(iOS)
        sensoryFeedback(feedback, trigger: trigger)
        #else
        self
        #endif
    }

    @ViewBuilder func phoneFeedback<T: Equatable>(trigger: T, _ feedback: @escaping (T, T) -> SensoryFeedback?) -> some View {
        #if os(iOS)
        sensoryFeedback(trigger: trigger, feedback)
        #else
        self
        #endif
    }

    @ViewBuilder func `if`<T: View>(_ condition: Bool, transform: (Self) -> T) -> some View {
        if condition { transform(self) } else { self }
    }

    /// Sizes meant for a Mac window or popover. On iPhone / iPad the sheet decides the size; a fixed
    /// 640-wide frame there gets laid out wider than the screen and cut off on both sides.
    @ViewBuilder func macOnly<T: View>(_ transform: (Self) -> T) -> some View {
        #if os(macOS)
        transform(self)
        #else
        self
        #endif
    }

    /// A Mac popover with a search list: on iPhone it becomes a sheet anyway, so make it a proper
    /// half-height one (Mac size only on the Mac).
    func pickerSheet(width: CGFloat, height: CGFloat) -> some View {
        macOnly { $0.frame(width: width, height: height) }
            .presentationDetents([.medium, .large])
    }

    /// Small info popovers stay popovers on iPhone instead of a mostly empty full-height sheet.
    func compactPopover() -> some View {
        presentationCompactAdaptation(.popover)
    }
}

/// Workspace label colors (packages/protocol/src/workspace-labels.ts names).
func labelColor(_ name: String) -> Color {
    switch name {
    case "violet": .purple
    case "sky": .cyan
    case "emerald": .green
    case "orange": .orange
    case "pink": .pink
    case "indigo": .indigo
    case "teal": .teal
    case "red": .red
    case "amber": .yellow
    default: .blue
    }
}


/// Bottom-docked bars (composer, sidebar footer). iOS: sit like the system tab bar — reaching into the
/// home-indicator inset, ~20pt above the screen edge — rather than above the whole inset plus a margin, which
/// left ~45pt of empty space under them. With the keyboard up, a small gap above the keyboard instead.
/// Mac: `macGap` above the window edge.
struct BottomBarPlacement: ViewModifier {
    var macGap: CGFloat = 14
    #if os(iOS)
    @State private var keyboardUp = false
    /// Home-indicator inset of the window (0 on Touch ID iPhones and with no window yet).
    private var homeInset: CGFloat {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        return (windows.first { $0.isKeyWindow } ?? windows.first)?.safeAreaInsets.bottom ?? 0
    }
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            // The parent already stops at the inset, and ignoresSafeArea on a bar inside it does not reach past
            // that; a negative padding of (20 − inset) does.
            .padding(.bottom, keyboardUp ? 6 : (homeInset > 0 ? 20 - homeInset : 8))
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboardUp = true }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboardUp = false }
        #else
        content.padding(.bottom, macGap)
        #endif
    }
}

extension View {
    func bottomBarPlacement(macGap: CGFloat = 14) -> some View { modifier(BottomBarPlacement(macGap: macGap)) }
}


extension HostStore {
    /// "23 ms" (round trip to the daemon), nil while not connected or not measured yet.
    var latencyText: String? { latencyMs.map { "\($0) ms" } }
}

/// Latency after a machine's name: green under 100 ms, orange under 300, red above.
struct LatencyBadge: View {
    let host: HostStore
    var size: CGFloat = 11

    var body: some View {
        if let ms = host.latencyMs {
            Text("\(ms) ms")
                .font(.ui(size: size).monospacedDigit())
                .foregroundStyle(ms < 100 ? Theme.dotSuccess : ms < 300 ? Theme.dotWarning : Theme.destructive)
                .help("到这台机器的往返延迟")
        }
    }
}
