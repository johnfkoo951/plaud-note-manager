import AppKit
import AVKit
import SwiftUI

private enum ContentViewMode: String, CaseIterable, Identifiable {
    case raw
    case rendered

    var id: String { rawValue }
    var title: String { self == .raw ? "Raw" : "Rendered" }
}

private enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case dark
    case light

    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: return "System"
        case .dark: return "Dark"
        case .light: return "Light"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .dark: return .dark
        case .light: return .light
        }
    }
}

enum AppUI {
    static let radius: CGFloat = 12          // Updated for 2026 rounded modern look
    static let tightRadius: CGFloat = 8
    static let panelPadding: CGFloat = 12

    // Spacing scale — use these instead of scattered literals so padding
    // stays consistent across the app.
    static let spacingXS: CGFloat = 4
    static let spacingS: CGFloat = 6
    static let spacingM: CGFloat = 12
    static let spacingL: CGFloat = 16
    static let spacingXL: CGFloat = 20

    static let sectionFont = Font.system(size: 13, weight: .semibold)
    static let rowTitleFont = Font.system(size: 14, weight: .semibold)
    static let bodyFont = Font.system(size: 13)
    static let metaFont = Font.system(size: 11.5, weight: .medium)
    static let controlFont = Font.system(size: 12.5, weight: .semibold)

    static let brandGreen = Color(red: 0.075, green: 0.271, blue: 0.220)
    static let accentPink = Color(red: 0.847, green: 0.365, blue: 0.525)

    // Legacy fills (kept for compatibility)
    static let subtleFill = Color(NSColor.controlBackgroundColor).opacity(0.58)
    static let selectedFill = Color(NSColor.controlBackgroundColor).opacity(0.95)
    static let cardFill = Color(NSColor.controlBackgroundColor).opacity(0.44)
    static let cardStroke = Color(NSColor.separatorColor).opacity(0.42)

    // 2026 Liquid Glass / modern Apple design (WWDC25+)
    // Use .regularMaterial for floating controls, glass for nav/toolbars
    // .glassEffect() for interactive floating elements (macOS Tahoe+)
    static let glassRadius: CGFloat = 12
    static let glassStroke = Color.white.opacity(0.25)  // subtle highlight for glass
}

private func formatRecordingDurationMs(_ ms: Double?) -> String {
    guard let ms, ms > 0 else { return "—" }
    let s = Int(ms / 1000.0)
    if s >= 3600 { return "\(s/3600)h \((s%3600)/60)m" }
    if s >= 60 { return "\(s/60)m \(s%60)s" }
    return "\(s)s"
}

/// Full Plaud-Web-parity duration WITH seconds: "1h 28m 48s", "8m 55s", "14s".
private func formatRecordingDurationFull(_ ms: Double?) -> String {
    guard let ms, ms > 0 else { return "—" }
    let s = Int(ms / 1000.0)
    if s >= 3600 { return "\(s/3600)h \((s%3600)/60)m \(s%60)s" }
    if s >= 60 { return "\(s/60)m \(s%60)s" }
    return "\(s)s"
}

/// Full "2026-06-12 11:58:16" timestamp for `.help(...)` tooltips.
private func formatRecordingTimestampFull(_ date: Date?) -> String {
    guard let date else { return "Recording start time unknown" }
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f.string(from: date)
}

/// App version info from Info.plist (set by the package build script), with
/// `swift run` fallbacks. The build script sets CFBundleShortVersionString,
/// CFBundleVersion (git commit count), and a custom "PlaudGitSHA" key.
enum AppVersion {
    private static func info(_ key: String) -> String? {
        let v = Bundle.main.infoDictionary?[key] as? String
        let trimmed = v?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty ?? true) ? nil : trimmed
    }
    static var shortVersion: String { info("CFBundleShortVersionString") ?? "dev" }
    static var build: String { info("CFBundleVersion") ?? "0" }
    static var sha: String { info("PlaudGitSHA") ?? "local" }

    /// "Plaud Note Manager v0.3.0 (build 142 · a1b2c3d)" for the settings footer.
    static var longLine: String {
        "Plaud Note Manager v\(shortVersion) (build \(build) · \(sha))"
    }
    /// "v0.3.0 (142)" for the tiny sidebar footer.
    static var shortLine: String {
        "v\(shortVersion) (\(build))"
    }
}

/// Recording start as a compact, locale-aware "Jun 14 · 12:20" for tiles.
private func formatRecordingStart(_ date: Date?) -> String {
    guard let date else { return "—" }
    let day = date.formatted(.dateTime.month(.abbreviated).day())
    let time = date.formatted(.dateTime.hour().minute())
    return "\(day) · \(time)"
}

/// Human-friendly relative age, e.g. "오늘", "어제", "3일 전", "2주 전".
private func relativeAge(_ date: Date?, now: Date = Date()) -> String? {
    guard let date else { return nil }
    let cal = Calendar.current
    if cal.isDateInToday(date) { return "오늘" }
    if cal.isDateInYesterday(date) { return "어제" }
    let days = cal.dateComponents([.day], from: cal.startOfDay(for: date),
                                  to: cal.startOfDay(for: now)).day ?? 0
    if days < 0 { return nil }
    if days < 7 { return "\(days)일 전" }
    if days < 30 { return "\(days / 7)주 전" }
    if days < 365 { return "\(days / 30)개월 전" }
    return "\(days / 365)년 전"
}

/// Full, readable recording start for the header caption — weekday included.
private func formatRecordingStartLong(_ date: Date?) -> String? {
    guard let date else { return nil }
    let base = date.formatted(
        .dateTime.year().month(.abbreviated).day().weekday(.abbreviated).hour().minute()
    )
    if let age = relativeAge(date) { return "\(base) · \(age)" }
    return base
}

@MainActor
func promptForFilename(current: String) -> String? {
    let alert = NSAlert()
    alert.messageText = "Rename session"
    alert.informativeText = "Enter a new name for this Plaud recording."
    alert.alertStyle = .informational
    alert.addButton(withTitle: "Rename")
    alert.addButton(withTitle: "Cancel")
    let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
    input.stringValue = current
    input.placeholderString = "Session name"
    alert.accessoryView = input
    alert.window.initialFirstResponder = input
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let next = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    return (next.isEmpty || next == current) ? nil : next
}

private struct ToolbarIconLabel: View {
    let systemName: String
    var active: Bool = false

    var body: some View {
        Image(systemName: systemName)
            .symbolRenderingMode(.hierarchical)
            .font(.system(size: 17, weight: .semibold))
            .imageScale(.medium)
            .foregroundStyle(active ? .primary : .secondary)
            .frame(width: 32, height: 32)
            .background(
                active ? AppUI.selectedFill : AppUI.subtleFill,
                in: RoundedRectangle(cornerRadius: 8)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

private struct ToolbarProgressLabel: View {
    let text: String?

    var body: some View {
        HStack(spacing: 5) {
            ProgressView()
                .controlSize(.small)
                .frame(width: 14, height: 14)
            if let text {
                Text(text)
                    .font(AppUI.metaFont)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: text == nil ? 32 : 58, minHeight: 32)
        .padding(.horizontal, text == nil ? 0 : 6)
        .background(AppUI.subtleFill, in: RoundedRectangle(cornerRadius: AppUI.radius))
    }
}

// MARK: - Auth Status Indicator

/// Visual mapping for a Plaud auth `state` string. Centralizes color, SF Symbol,
/// and a human label so the toolbar dot, popover header, and tooltip stay
/// consistent.
private enum AuthStateStyle {
    case valid, expiring, expired, unconfigured, unknown

    init(_ state: String?) {
        switch state {
        case "valid": self = .valid
        case "expiring": self = .expiring
        case "expired": self = .expired
        // Server refused the token even though its JWT still claims time —
        // same user-visible severity as an outright expiry.
        case "rejected": self = .expired
        case "unconfigured": self = .unconfigured
        default: self = .unknown
        }
    }

    var color: Color {
        switch self {
        case .valid: return .green
        case .expiring: return .orange
        case .expired, .unconfigured: return .red
        case .unknown: return .gray
        }
    }

    var symbolName: String {
        switch self {
        case .valid: return "checkmark.shield.fill"
        case .expiring: return "exclamationmark.shield.fill"
        case .expired, .unconfigured: return "xmark.shield.fill"
        case .unknown: return "questionmark.circle.fill"
        }
    }

    var label: String {
        switch self {
        case .valid: return "Valid"
        case .expiring: return "Expiring soon"
        case .expired: return "Expired"
        case .unconfigured: return "Not configured"
        case .unknown: return "Unknown"
        }
    }

    /// States that warrant the re-authenticate hint.
    var needsReauth: Bool {
        switch self {
        case .expired, .expiring, .unconfigured: return true
        case .valid, .unknown: return false
        }
    }
}

/// Format an epoch-second timestamp as a compact local date+time, or "—".
private func formatAuthEpoch(_ epoch: Int?) -> String {
    guard let epoch else { return "—" }
    let date = Date(timeIntervalSince1970: TimeInterval(epoch))
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: date)
}

/// Toolbar dot + compact remaining-time label, opening a detail popover on tap.
private struct AuthStatusIndicator: View {
    @ObservedObject var store: FileStore
    @State private var showPopover = false
    @State private var showAuthSheet = false
    @State private var verifying = false

    private var style: AuthStateStyle { AuthStateStyle(store.auth?.state) }
    private var presentation: AuthIndicatorStatus {
        AuthIndicatorStatus(accessState: store.auth?.state,
                            autoRefresh: store.auth?.autoRefresh,
                            liveState: store.auth?.liveState, liveOK: store.auth?.liveOK,
                            accountSessionState: store.auth?.accountSessionState,
                            accountDaysLeft: AuthRecoveryPolicy.accountSessionDaysLeft(store.auth),
                            reauthRecommended: store.auth?.reauthRecommended == true)
    }
    private var indicatorColor: Color { presentation.hasWarning ? .orange : style.color }

    /// Compact trailing text: remaining time for valid/expiring, else "auth".
    private var compactText: String {
        guard let auth = store.auth else { return "auth" }
        switch AuthStateStyle(auth.state) {
        case .valid, .expiring:
            if let human = auth.remainingHuman, !human.isEmpty {
                // "21h 36m" -> "21h" keeps the toolbar tight.
                let remaining = human.split(separator: " ").first.map(String.init) ?? human
                return [remaining, presentation.compactSuffix].compactMap { $0 }.joined(separator: " · ")
            }
            return presentation.compactSuffix ?? "auth"
        default:
            return "auth"
        }
    }

    private var tooltip: String {
        guard let auth = store.auth else { return "Plaud 인증 상태 확인 중…" }
        var parts = ["Plaud 로그인: \(presentation.accessLabel)"]
        if let human = auth.remainingHuman, !human.isEmpty { parts.append("\(human) 남음") }
        if auth.expiresAt != nil { parts.append("만료 \(formatAuthEpoch(auth.expiresAt))") }
        if let warning = presentation.renewalWarning {
            parts.append("\(warning) — 현재 로그인은 사용할 수 있지만 만료 후 유지되지 않을 수 있습니다")
        }
        if presentation.networkUnavailable { parts.append("네트워크 연결 불가 — 인증 거부가 아닙니다") }
        if let reauth = presentation.reauthLabel { parts.append("\(reauth) — 앱에서 다시 로그인하면 자동 갱신이 이어집니다") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(indicatorColor)
                    .frame(width: 9, height: 9)
                Text(compactText)
                    .font(AppUI.metaFont)
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 48, minHeight: 32)
            .padding(.horizontal, 6)
            .background(AppUI.subtleFill, in: RoundedRectangle(cornerRadius: AppUI.radius))
            .contentShape(RoundedRectangle(cornerRadius: AppUI.radius))
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            popoverContent
        }
        .sheet(isPresented: $showAuthSheet) {
            PlaudAuthSheet(store: store) {
                showAuthSheet = false
                showPopover = false
            }
        }
        .onChange(of: store.authRecoveryPhase) { _, phase in
            guard phase == .needsInteractive else { return }
            showPopover = false
            showAuthSheet = true
            Task { @MainActor in store.markInteractiveAuthPresented() }
        }
    }

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: AppUI.spacingM) {
            HStack(spacing: 8) {
                Image(systemName: presentation.hasWarning ? "exclamationmark.shield.fill" : style.symbolName)
                    .font(.system(size: 16, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(indicatorColor)
                Text("Plaud 인증 — \(presentation.accessLabel)")
                    .font(.headline)
                Spacer(minLength: 12)
            }

            if let auth = store.auth {
                VStack(alignment: .leading, spacing: 6) {
                    if let warning = presentation.renewalWarning {
                        Text("\(warning). 현재 로그인은 사용 가능합니다. 만료 후에도 연결을 유지하려면 Plaud 로그인에서 자동 갱신을 연결해주세요.")
                            .font(AppUI.metaFont)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if presentation.reauthLabel != nil {
                        Text("앱의 Plaud 로그인은 30일마다 끝납니다. 끝나기 전에 다시 로그인하면 자동 갱신이 끊기지 않습니다.")
                            .font(AppUI.metaFont)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if presentation.networkUnavailable {
                        Text("네트워크 응답을 받지 못했습니다. 연결을 복구한 뒤 다시 확인해주세요.")
                            .font(AppUI.metaFont)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let detail = auth.detail.isEmpty ? nil : auth.detail {
                        Text(detail)
                            .font(AppUI.metaFont)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    detailRow("Workspace", auth.workspaceID ?? "—")
                    detailRow("Member", auth.memberID ?? "—")
                    detailRow("Role", auth.role ?? "—")
                    detailRow("Issued", formatAuthEpoch(auth.issuedAt))
                    detailRow("Expires", formatAuthEpoch(auth.expiresAt))
                    if let human = auth.remainingHuman, !human.isEmpty {
                        detailRow("Remaining", human)
                    }
                    if let live = presentation.liveLabel {
                        detailRow("연결 확인", live)
                    }
                    if auth.autoRefresh != nil {
                        detailRow("Auto-refresh", autoRefreshText(auth))
                    }
                    if auth.refreshExpiresAt != nil {
                        detailRow("갱신 계열 만료", formatAuthEpoch(auth.refreshExpiresAt))
                    }
                    if auth.accountSessionState != nil {
                        detailRow("앱 로그인", presentation.accountSessionLabel)
                    }
                    if let end = auth.accountSessionExpiresAt {
                        detailRow("앱 로그인 만료", formatAuthEpoch(end))
                    }
                }
            } else {
                Text("Loading auth status…")
                    .font(AppUI.metaFont)
                    .foregroundStyle(.secondary)
            }

            Divider()
            if store.auth?.autoRefreshReady == true {
                VStack(alignment: .leading, spacing: 6) {
                    Text(style.needsReauth ? "Renew token" : "Headless refresh")
                        .font(AppUI.controlFont)
                    Text("Tokens renew automatically in the background — no browser needed. Re-authenticate only if refresh stops working.")
                        .font(AppUI.metaFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button {
                            Task { await store.refreshWorkspaceToken() }
                        } label: {
                            HStack(spacing: 6) {
                                if store.refreshingWorkspaceToken {
                                    ProgressView().controlSize(.small)
                                }
                                Label("Refresh Token Now", systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.refreshingWorkspaceToken || store.refreshingAuth)
                        .help("Mint a fresh 24h token from the stored workspace refresh token")

                        Button {
                            showAuthSheet = true
                        } label: {
                            Label("Re-authenticate…", systemImage: "key.viewfinder")
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(presentation.usable ? "자동 갱신 연결" : "Plaud 로그인")
                        .font(AppUI.controlFont)
                    Text("cURL은 현재 읽기·쓰기 접속을 연결합니다. 앱 로그인으로 계정 세션도 연결하면 토큰 만료 전에 자동 갱신을 시도합니다.")
                        .font(AppUI.metaFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        showAuthSheet = true
                    } label: {
                        Label(
                            presentation.usable ? "자동 갱신 연결하기" : "Plaud에 로그인",
                            systemImage: "key.viewfinder"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Divider()
            HStack(spacing: 8) {
                Button {
                    NSWorkspace.shared.open(URL(string: "https://web.plaud.ai/")!)
                } label: {
                    Label("Open Plaud", systemImage: "safari")
                }
                .help("Open web.plaud.ai in your browser")

                Button {
                    verifying = true
                    Task {
                        await store.refreshAuth(live: true)
                        verifying = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        if verifying {
                            ProgressView().controlSize(.small)
                        }
                        Text("Verify now")
                    }
                }
                .disabled(verifying || store.refreshingAuth)
                .help("Ping the Plaud API to confirm the token still works")
            }
        }
        .padding(AppUI.spacingL)
        .frame(width: 360)
    }

    /// Human copy for the popover's Auto-refresh row.
    private func autoRefreshText(_ auth: AuthStatus) -> String {
        switch auth.autoRefresh {
        case "ready":
            if let epoch = auth.refreshExpiresAt {
                return "on — armed until \(formatAuthEpoch(epoch))"
            }
            return "on (headless)"
        case "expiring":
            return "on — refresh token expiring soon, re-login recommended"
        case "expired":
            return "off — refresh token expired, re-login needed"
        case "not_bootstrapped":
            return "off — sign in once via Plaud Web Login to enable"
        case "disabled":
            return "off — disabled by PLAUD_AUTO_REFRESH"
        case "store_unavailable":
            return "unavailable — unlock macOS Keychain"
        default:
            return auth.autoRefresh ?? "—"
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(AppUI.metaFont)
                .foregroundStyle(.secondary)
                .frame(width: 78, alignment: .leading)
            Text(value)
                .font(AppUI.metaFont)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Resolve the provider + configured API model id used for global AI actions
/// (metadata generation, meeting-note). Reads `data/config.json` via
/// `loadAppConfig()`. Defaults to the `claude` provider — the CLI's own
/// default — and that provider's configured model id (empty if unset, in which
/// case the CLI falls back to its built-in default).
@MainActor
func defaultAIModelChoice(provider: String = "claude") -> (provider: String, modelID: String) {
    let config = Database.shared.loadAppConfig()
    let modelID = (config.models[provider] ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return (provider, modelID)
}

struct ContentView: View {
    @StateObject private var store = FileStore()
    @State private var showSettings: Bool = false
    @State private var showCommandPalette: Bool = false
    @AppStorage(WorkspaceLayout.sidebarKey) private var sidebarWidth: Double = Double(WorkspaceLayout.sidebarDefault)
    @AppStorage(WorkspaceLayout.libraryKey) private var libraryWidth: Double = Double(WorkspaceLayout.libraryDefault)
    @AppStorage("appearanceMode") private var appearanceModeRaw: String =
        AppearanceMode.system.rawValue

    var body: some View {
        ZStack {
            mainSplitView

            if store.authRecoveryPhase == .webSession {
                PlaudSilentRecoveryView(store: store)
            }

            // ⌘K command palette, floating above the whole split view.
            if showCommandPalette {
                CommandPaletteOverlay(store: store, isPresented: $showCommandPalette)
            }
        }
        .preferredColorScheme(
            (AppearanceMode(rawValue: appearanceModeRaw) ?? .system).colorScheme
        )
        .onReceive(
            NotificationCenter.default.publisher(for: .togglePlaudCommandPalette)
        ) { _ in
            showCommandPalette.toggle()
        }
        // plaudnote:// links from Hookmark, Obsidian, a browser… This window
        // takes them instead of SwiftUI opening a fresh window per link.
        .onOpenURL { url in store.handleDeepLink(url) }
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onReceive(
            NotificationCenter.default.publisher(for: .copyPlaudRecordingLink)
        ) { _ in
            if let id = store.selectedID { store.copyMarkdownLink(id) }
        }
        .alert(
            "링크를 열 수 없음",
            isPresented: Binding(
                get: { store.deepLinkNotice != nil },
                set: { if !$0 { store.deepLinkNotice = nil } }
            )
        ) {
            Button("OK") { store.deepLinkNotice = nil }
        } message: {
            Text(store.deepLinkNotice ?? "")
        }
    }

    /// Overwrite is the destructive answer of the duplicate dialog.
    private static func buttonRole(for choice: VaultDuplicatePrompt.Choice) -> ButtonRole? {
        switch choice {
        case .overwrite: return .destructive
        case .cancel: return .cancel
        case .openExisting, .createNew: return nil
        }
    }

    /// The original split view with its toolbar/sheets/alerts attached, kept
    /// on the NavigationSplitView itself so toolbar placement is unchanged by
    /// the palette's ZStack wrapper.
    private var mainSplitView: some View {
        // Wider-detail default layout: comfortable sidebar + file list, the
        // detail pane takes the rest so the source tab row never wraps.
        NavigationSplitView {
            SidebarView(store: store)
                .navigationSplitViewColumnWidth(
                    min: WorkspaceLayout.sidebarRange.lowerBound,
                    ideal: WorkspaceLayout.clamped(CGFloat(sidebarWidth), to: WorkspaceLayout.sidebarRange,
                                                   fallback: WorkspaceLayout.sidebarDefault),
                    max: WorkspaceLayout.sidebarRange.upperBound
                )
                .background(WorkspaceSplitWidths(role: .navigation))
                // 2026 Liquid Glass: .backgroundExtensionEffect() on macOS 26+ for floating sidebar
        } content: {
            FileListView(store: store)
                .navigationSplitViewColumnWidth(
                    min: WorkspaceLayout.libraryRange.lowerBound,
                    ideal: WorkspaceLayout.clamped(CGFloat(libraryWidth), to: WorkspaceLayout.libraryRange,
                                                   fallback: WorkspaceLayout.libraryDefault),
                    max: WorkspaceLayout.libraryRange.upperBound
                )
        } detail: {
            DetailView(store: store)
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar {
            ToolbarItemGroup {
                Button { showSettings = true } label: {
                    ToolbarIconLabel(systemName: "gearshape")
                }
                .keyboardShortcut(".", modifiers: .command)
                .help("Settings (Command + , or Command + .)")
                Button {
                    Task { await store.deepSync() }
                } label: {
                    if store.deepSyncRunning {
                        ToolbarProgressLabel(
                            text: "\(store.cacheStatus.cached)/\(store.cacheStatus.total)"
                        )
                    } else {
                        ToolbarIconLabel(systemName: "square.and.arrow.down")
                    }
                }
                .help(store.cacheSyncNotice ?? "Pre-cache transcripts + summaries for every file so clicks are instant.")

                Button {
                    Task { await store.classifyPreview() }
                } label: {
                    if store.classifyRunning {
                        ToolbarProgressLabel(text: nil)
                    } else {
                        ToolbarIconLabel(systemName: "wand.and.stars")
                    }
                }
                .disabled(store.classifyRunning)
                .help("Auto-classify recordings into folders — preview before applying (App-only capability).")

                Button {
                    Task { await store.sync() }
                } label: {
                    if store.isSyncing {
                        ToolbarProgressLabel(text: nil)
                    } else {
                        ToolbarIconLabel(systemName: "arrow.clockwise")
                    }
                }
                .disabled(store.isSyncing)

                AuthStatusIndicator(store: store)
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(store: store) { showSettings = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openPlaudSettings)) { _ in
            showSettings = true
        }
        .alert(
            "Plaud command failed",
            isPresented: Binding(
                get: { store.lastCommandError != nil },
                set: { if !$0 { store.lastCommandError = nil } }
            )
        ) {
            Button("OK") { store.lastCommandError = nil }
        } message: {
            Text(store.lastCommandError ?? "")
        }
        .alert(
            "Auto-classify",
            isPresented: Binding(
                get: { store.classifyResult != nil },
                set: { if !$0 { store.classifyResult = nil } }
            )
        ) {
            Button("OK") { store.classifyResult = nil }
        } message: {
            Text(store.classifyResult ?? "")
        }
        .sheet(isPresented: Binding(
            get: { store.classifyPlans != nil },
            set: { if !$0 { store.classifyPlans = nil } }
        )) {
            if let plans = store.classifyPlans {
                ClassifyPreviewSheet(store: store, plans: plans) {
                    store.classifyPlans = nil
                }
            }
        }
        .sheet(item: $store.composeRequest) { request in
            VaultComposeSheet(store: store, request: request) {
                store.composeRequest = nil
            }
        }
        .confirmationDialog(
            store.pendingVaultDuplicate?.title ?? "",
            isPresented: Binding(
                get: { store.pendingVaultDuplicate != nil },
                set: { if !$0 { store.pendingVaultDuplicate = nil } }
            ),
            titleVisibility: .visible,
            presenting: store.pendingVaultDuplicate
        ) { prompt in
            ForEach(prompt.choices) { choice in
                Button(prompt.label(for: choice), role: Self.buttonRole(for: choice)) {
                    store.resolveVaultDuplicate(prompt, choice: choice)
                }
            }
        } message: { prompt in
            Text(prompt.message)
        }
    }
}

// MARK: - Classify Preview Sheet

/// Preview-before-apply for auto-classification. Lists the dry-run plans
/// sorted by confidence, pre-checks confident matches (>= 0.5), and applies
/// only the rows the user keeps checked.
private struct ClassifyPreviewSheet: View {
    @ObservedObject var store: FileStore
    let plans: [FileStore.ClassifyPlan]
    let dismiss: () -> Void

    /// File ids the user has selected to apply. Seeded from confidence >= 0.5.
    @State private var checked: Set<String> = []
    /// fileID → folder the user picked instead of the proposal (runner-up menu).
    @State private var overrides: [String: String] = [:]

    private var lowConfidenceCount: Int {
        plans.filter { $0.confidence < 0.5 }.count
    }
    private var targetFolderCount: Int {
        Set(plans.filter { checked.contains($0.fileID) }.map { $0.folderName }).count
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("자동 분류 미리보기").font(.title3.bold())
                    Text(headerLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let notice = store.classifyLLMNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(notice)
                    }
                }
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, AppUI.spacingXL)
            .padding(.vertical, AppUI.spacingL)

            Divider()

            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(plans) { plan in
                        planRow(plan)
                    }
                }
                .padding(AppUI.spacingS)
            }

            Divider()

            HStack {
                Button("취소") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("적용 (\(checked.count)개)") {
                    let ids = Array(checked)
                    let chosen = overrides.filter { ids.contains($0.key) }
                    dismiss()
                    Task { await store.applyClassify(fileIDs: ids, overrides: chosen) }
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
                .disabled(checked.isEmpty || store.classifyRunning)
            }
            .padding(.horizontal, AppUI.spacingXL)
            .padding(.vertical, 14)
        }
        .frame(width: 640, height: 560)
        .onAppear {
            checked = Set(plans.filter { $0.confidence >= 0.5 }.map { $0.fileID })
        }
    }

    private var headerLine: String {
        "\(targetFolderCount)개 폴더로 이동 예정 · \(lowConfidenceCount)개는 신뢰도 낮아 제외"
    }

    private func planRow(_ plan: FileStore.ClassifyPlan) -> some View {
        let isChecked = checked.contains(plan.fileID)
        return Button {
            if isChecked { checked.remove(plan.fileID) }
            else { checked.insert(plan.fileID) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(plan.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.tertiary)
                        if plan.alternatives.isEmpty {
                            Label(plan.folderName, systemImage: "folder.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Menu {
                                Button(plan.folderName) { overrides[plan.fileID] = nil }
                                Divider()
                                ForEach(plan.alternatives, id: \.self) { alt in
                                    Button(alt) { overrides[plan.fileID] = alt }
                                }
                            } label: {
                                Label(overrides[plan.fileID] ?? plan.folderName, systemImage: "folder.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(overrides[plan.fileID] == nil ? Color.secondary : Color.accentColor)
                                    .lineLimit(1)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .help("차점 폴더로 바꾸기")
                        }
                        if !plan.cmds.isEmpty || !plan.index.isEmpty {
                            Text("· \([plan.cmds, plan.index].filter { !$0.isEmpty }.joined(separator: " · "))")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 8)
                if plan.isLLM {
                    Text("LLM")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.purple.opacity(0.15), in: Capsule())
                        .foregroundStyle(.purple)
                        .help("규칙 신뢰도가 낮아 모델이 중재한 결과")
                }
                if plan.llmFailed {
                    Text("LLM✕")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                        .foregroundStyle(.orange)
                        .help(plan.llmError.isEmpty
                              ? "LLM 보조를 쓰지 못해 규칙 결과만 표시"
                              : FailureText.oneLine(plan.llmError))
                }
                confidencePill(plan.confidence)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(RoundedRectangle(cornerRadius: AppUI.tightRadius))
            .help(plan.reason.isEmpty ? plan.folderName : plan.reason)
        }
        .buttonStyle(.plain)
    }

    private func confidencePill(_ value: Double) -> some View {
        let pct = Int((value * 100).rounded())
        let color: Color = value >= 0.7 ? AnuPalette.green
            : (value >= 0.5 ? AnuPalette.yellow : Color.gray)
        return Text("\(pct)%")
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
    }
}

// MARK: - Settings Sheet

private struct SettingsSheet: View {
    @ObservedObject var store: FileStore
    let dismiss: () -> Void

    @State private var config: Database.AppConfig = Database.shared.loadAppConfig()
    @State private var presets: [ModelPresetVM] = []
    /// Glossary/roster note locations as the CLI resolves them.
    @State private var glossary: GlossaryInfo?
    @State private var glossaryDraft = ""
    @State private var contextDraft = ""
    @AppStorage("defaultContentViewMode") private var defaultViewModeRaw: String =
        ContentViewMode.rendered.rawValue
    @AppStorage("appearanceMode") private var appearanceModeRaw: String =
        AppearanceMode.system.rawValue

    private let models = ["claude", "codex", "gemini", "grok"]
    private let backends = ["cli", "api"]
    private let envHints: [String: String] = [
        "claude": "ANTHROPIC_API_KEY",
        "codex":  "OPENAI_API_KEY",
        "gemini": "GEMINI_API_KEY",
        "grok": "XAI_API_KEY",
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Settings")
                    .font(.title3.bold())
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Close settings")
            }
            .padding(.horizontal, AppUI.spacingXL)
            .padding(.vertical, AppUI.spacingL)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    section("View") {
                        settingsRow("Default view") {
                            Picker("", selection: $defaultViewModeRaw) {
                                ForEach(ContentViewMode.allCases) { mode in
                                    Text(mode.title).tag(mode.rawValue)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 220)
                        }

                        settingsRow("Appearance") {
                            Picker("", selection: $appearanceModeRaw) {
                                ForEach(AppearanceMode.allCases) { mode in
                                    Text(mode.title).tag(mode.rawValue)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 260)
                        }

                        Text("Command + , (or Command + .) opens this panel. Rendered view "
                             + "uses chat bubbles for transcripts and AnuPpuccin-flavored "
                             + "Markdown for notes.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    section("Model backends") {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(models, id: \.self) { m in
                                backendRow(m)
                            }
                        }
                        Text("CLI mode uses `claude` / `codex` / `gemini` / `grok` shell "
                             + "commands with each vendor's OAuth / subscription login "
                             + "(Claude Max · ChatGPT · Google · SuperGrok — no API cost; "
                             + "the matching API-key env var is hidden from the CLI). "
                             + "API mode uses the env key shown next to each row. "
                             + "The model id applies to both (the CLI gets --model / -m; empty = "
                             + "the CLI's default). Presets are read from the CMDS API Information "
                             + "folder; /api-model-sync updates these ids when a newer one is verified.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    section("LLM OAuth login") {
                        VStack(alignment: .leading, spacing: 6) {
                            if store.llmAuth.isEmpty {
                                Text(store.llmAuthLoading ? "checking…" : "not checked yet")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(store.llmAuth) { row in
                                HStack(spacing: 8) {
                                    Image(systemName: row.ready ? "checkmark.circle.fill" : "xmark.circle")
                                        .foregroundStyle(row.ready ? Color.green : Color.red)
                                    Text(row.label).font(.system(size: 12, weight: .medium))
                                        .frame(width: 70, alignment: .leading)
                                    Text(row.backend).font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    Text(llmAuthDetail(row))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    if !row.ready {
                                        Text(row.cliInstalled ? row.loginCommand : "install \(row.provider) CLI")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.orange)
                                            .help(row.note)
                                    }
                                }
                            }
                            HStack {
                                Button("Refresh") { Task { await store.refreshLLMAuth() } }
                                    .disabled(store.llmAuthLoading)
                                Text("Log in from a terminal with the command shown; the app never handles provider passwords.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }

                    section("Auto-classify") {
                        settingsRow("Classify model") {
                            Picker("", selection: Binding(
                                get: { config.classifyModel },
                                set: { newVal in
                                    config.classifyModel = newVal
                                    Task { await store.setClassifyModel(newVal) }
                                }
                            )) {
                                ForEach(models, id: \.self) { Text($0).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 280)
                        }
                        Text(classifyModelCaption)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    section("최종본 (Plaud × CMDS)") {
                        settingsRow("최종본 모델") {
                            Picker("", selection: Binding(
                                get: { config.dualModel.isEmpty
                                       ? config.metadataModel : config.dualModel },
                                set: { newVal in
                                    config.dualModel = newVal
                                    Task { await store.setDualModel(newVal) }
                                }
                            )) {
                                ForEach(models, id: \.self) { Text($0).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 280)
                        }
                        Text(dualModelCaption)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    section("용어집") {
                        noteRow("용어집 노트", draft: $glossaryDraft,
                                placeholder: glossary?.glossaryDefault ?? "",
                                resolved: glossary?.glossaryResolved,
                                exists: glossary?.glossaryExists) { value in
                            await store.setGlossary(path: value)
                        }
                        noteRow("실명 로스터", draft: $contextDraft,
                                placeholder: glossary?.contextDefault ?? "",
                                resolved: glossary?.contextResolved,
                                exists: glossary?.contextExists) { value in
                            await store.setGlossary(context: value)
                        }
                        settingsRow("자동 갱신") {
                            Toggle("", isOn: Binding(
                                get: { glossary?.autoUpdate ?? true },
                                set: { newVal in
                                    glossary?.autoUpdate = newVal
                                    Task {
                                        if let info = await store.setGlossary(autoUpdate: newVal) {
                                            glossary = info
                                        }
                                    }
                                }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                        }
                        Text("최종본을 만들 때와 화자 이름을 추천할 때 두 노트를 프롬프트에 넣습니다. "
                             + "자동 갱신을 켜면 최종본이 나온 뒤 새 이름·용어 후보를 용어집의 "
                             + "「검토 대기」 섹션에 덧붙입니다(녹음당 한 번, Metadata 모델). "
                             + "경로는 볼트 기준 상대 경로, 또는 / · ~/ 로 시작하는 절대 경로. 비우면 기본값.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .task {
                        if let info = await store.glossaryInfo() {
                            glossary = info
                            glossaryDraft = info.glossaryPath
                            contextDraft = info.contextPath
                        }
                    }

                    section("Plaud 전사 사전 (Hotwords)") {
                        PlaudHotwordsSettings(store: store)
                    }

                    section("Metadata") {
                        settingsRow("Metadata model") {
                            Picker("", selection: Binding(
                                get: { config.metadataModel },
                                set: { newVal in
                                    config.metadataModel = newVal
                                    Task { await store.setMetadataModel(newVal) }
                                }
                            )) {
                                ForEach(models, id: \.self) { Text($0).tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .frame(width: 280)
                        }
                        settingsRow("Auto-generate") {
                            Toggle("", isOn: Binding(
                                get: { config.autoMetadata },
                                set: { newVal in
                                    config.autoMetadata = newVal
                                    Task { await store.setAutoMetadata(newVal) }
                                }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                        }
                        Text(metadataModelCaption)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    section("Output folders") {
                        pathRow("Transcripts", kind: "transcripts",
                                defaultText: "data/transcripts/")
                        pathRow("Summaries", kind: "summaries",
                                defaultText: "data/summaries/")
                        pathRow("Integrated", kind: "integrated",
                                defaultText: "data/integrated/")
                        Text("Empty = use the project default. "
                             + "Paths starting with `~/` are expanded.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    section("Templates") {
                        TemplateViewer(reloadToken: store.templatesRevision)
                        settingsRow("Folder") {
                            Button("Open templates folder") {
                                store.openProjectFolder("templates")
                            }
                            Button("Reload") { store.templatesMayHaveChanged() }
                        }
                        Text("Read-only. To change a template, edit its `.md` file in "
                             + "`templates/`, then Reload.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(AppUI.spacingXL)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            HStack {
                Text(AppVersion.longLine)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            }
            .padding(.horizontal, AppUI.spacingXL)
            .padding(.vertical, 14)
        }
        .frame(width: 760, height: 640)
        .task {
            let loaded = await Task.detached(priority: .userInitiated) {
                Database.shared.loadModelPresets()
            }.value
            guard !Task.isCancelled else { return }
            presets = loaded
        }
        // Templates may have been edited while Settings was open.
        .onDisappear { store.templatesMayHaveChanged() }
        .task { await store.refreshLLMAuth() }
    }

    /// Which subscription/API the configured classify model will bill,
    /// resolved from the backends map — e.g. "via claude CLI (구독)" or
    /// "via xAI API ($XAI_API_KEY)".
    private var classifyModelCaption: String {
        let model = config.classifyModel
        let providerLabels = [
            "claude": "Anthropic", "codex": "OpenAI",
            "gemini": "Google", "grok": "xAI",
        ]
        let route: String
        if (config.backends[model] ?? "cli") == "api" {
            route = "via \(providerLabels[model] ?? model) API "
                + "($\(envHints[model] ?? ""))"
        } else {
            route = "via \(model) CLI (구독)"
        }
        return "Auto-classify runs \(route). "
            + "Used whenever no explicit model override is given."
    }

    /// Billing route for the metadata model (mirrors classifyModelCaption).
    private var dualModelCaption: String {
        let model = config.dualModel.isEmpty ? config.metadataModel : config.dualModel
        let route = (config.backends[model] ?? "cli") == "api" ? "API" : "CLI (구독)"
        let inherited = config.dualModel.isEmpty ? " — metadata 설정을 따름" : ""
        return "최종본 만들기(ElevenLabs 전사 → Plaud 전사와 비교)를 \(model) \(route)로 실행합니다\(inherited). "
            + "전사본 두 벌을 한 프롬프트에 담으므로 컨텍스트 여유가 있는 모델이 유리합니다. "
            + "AI 작업 탭의 슬롯은 각자의 모델을 씁니다."
    }

    private var metadataModelCaption: String {
        let model = config.metadataModel
        let providerLabels = [
            "claude": "Anthropic", "codex": "OpenAI",
            "gemini": "Google", "grok": "xAI",
        ]
        let route: String
        if (config.backends[model] ?? "cli") == "api" {
            route = "via \(providerLabels[model] ?? model) API "
                + "($\(envHints[model] ?? ""))"
        } else {
            route = "via \(model) CLI (구독)"
        }
        return "Metadata generation runs \(route). With Auto-generate on, "
            + "freshly synced recordings get metadata without a manual click "
            + "(folder placement stays suggestion-only)."
    }

    private func section<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(AppUI.sectionFont)
            content()
        }
        .padding(AppUI.spacingM)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppUI.subtleFill)
        .cornerRadius(AppUI.radius)
    }

    private func settingsRow<Content: View>(
        _ label: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .frame(width: 120, alignment: .leading)
                .foregroundStyle(.secondary)
            content()
            Spacer(minLength: 0)
        }
        .font(AppUI.bodyFont)
    }

    private func llmAuthDetail(_ row: FileStore.LLMAuthRow) -> String {
        if row.backend == "api" {
            return row.apiKeySet ? "\(row.apiKeyEnv) set" : "\(row.apiKeyEnv) unset"
        }
        if !row.cliInstalled { return "CLI missing" }
        switch row.oauthLoggedIn {
        case .some(true): return row.account.isEmpty ? "logged in" : row.account
        case .some(false): return "not logged in"
        case .none: return "unknown"
        }
    }

    private func backendRow(_ model: String) -> some View {
        HStack(spacing: 10) {
            Text(model)
                .frame(width: 72, alignment: .leading)
                .font(.body.monospaced())
            Picker("", selection: Binding(
                get: { config.backends[model] ?? "cli" },
                set: { newVal in
                    config.backends[model] = newVal
                    Task { await store.setBackend(model, newVal) }
                }
            )) {
                ForEach(backends, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 118)
            TextField("model id", text: Binding(
                get: { config.models[model] ?? "" },
                set: { config.models[model] = $0 }
            ), onCommit: {
                Task { await store.setModelId(model, config.models[model] ?? "") }
            })
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 240)
            Menu {
                ForEach(presets.filter { $0.provider == model }) { preset in
                    Button(preset.apiName) {
                        config.models[model] = preset.apiName
                        Task { await store.setModelId(model, preset.apiName) }
                    }
                }
            } label: {
                Image(systemName: "list.bullet.rectangle")
                    .frame(width: 28, height: 24)
            }
            .menuStyle(.borderlessButton)
            .help("Pick from CMDS API Information presets")
            Text(config.backends[model] == "api" ? "via $\(envHints[model] ?? "")" : "")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(width: 118, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A vault note location: typed (Enter saves), picked, or opened. Shows
    /// where it resolves and whether the note is there.
    private func noteRow(
        _ label: String,
        draft: Binding<String>,
        placeholder: String,
        resolved: String?,
        exists: Bool?,
        save: @escaping (String) async -> GlossaryInfo?
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                Text(label)
                    .frame(width: 110, alignment: .leading)
                    .foregroundStyle(.secondary)
                TextField(placeholder, text: draft, onCommit: {
                    let value = draft.wrappedValue
                    Task { if let info = await save(value) { glossary = info } }
                })
                .textFieldStyle(.roundedBorder)
                Button {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = true
                    panel.canChooseDirectories = false
                    panel.allowedContentTypes = [.init(filenameExtension: "md")].compactMap { $0 }
                    if let resolved, !resolved.isEmpty {
                        panel.directoryURL = URL(fileURLWithPath: resolved).deletingLastPathComponent()
                    }
                    if panel.runModal() == .OK, let url = panel.url {
                        draft.wrappedValue = url.path
                        Task { if let info = await save(url.path) { glossary = info } }
                    }
                } label: {
                    Image(systemName: "doc.badge.plus")
                }
                .buttonStyle(.borderless)
                .help("노트 고르기")
                Button {
                    if let resolved, !resolved.isEmpty { store.openPath(resolved) }
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .buttonStyle(.borderless)
                .disabled(exists != true)
                .help("노트 열기")
            }
            if let resolved {
                HStack(spacing: 4) {
                    Image(systemName: exists == true ? "checkmark.circle.fill" : "xmark.circle")
                        .foregroundStyle(exists == true ? Color.green : Color.orange)
                    Text(resolved.isEmpty ? "볼트가 설정되지 않았습니다" : resolved)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .textSelection(.enabled)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 120)
            }
        }
    }

    private func pathRow(_ label: String, kind: String,
                         defaultText: String) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .frame(width: 110, alignment: .leading)
                .foregroundStyle(.secondary)
            TextField(defaultText, text: Binding(
                get: { config.paths[kind] ?? "" },
                set: { config.paths[kind] = $0 }
            ), onCommit: {
                Task { await store.setPath(kind, config.paths[kind] ?? "") }
            })
            .textFieldStyle(.roundedBorder)
            Button {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.canCreateDirectories = true
                if panel.runModal() == .OK, let url = panel.url {
                    let p = url.path
                    config.paths[kind] = p
                    Task { await store.setPath(kind, p) }
                }
            } label: {
                Image(systemName: "folder.badge.plus")
            }
            .buttonStyle(.borderless)
            .help("Pick a folder")
        }
    }
}

// MARK: - Sidebar

/// File-list row density. Compact keeps every recording on two tight lines;
/// comfortable spreads it over three with a larger title for easier scanning.
enum RowDensity: String, CaseIterable, Identifiable {
    case compact
    case comfortable
    var id: String { rawValue }
    var title: String { self == .compact ? "조밀" : "여유" }
    var symbol: String {
        self == .compact ? "list.dash" : "list.bullet.below.rectangle"
    }
}

/// Plaud's folder palette (matches the web app's Edit folder swatches).
let PLAUD_COLORS: [String] = [
    "#4f4f4f", "#4c8eff", "#5dc967", "#f5a93c",
    "#4fcfd0", "#ee6e72", "#b566f5",
]

/// How the sidebar Tags section is ordered.
private enum TagSortMode: String, CaseIterable {
    case frequency  // count desc
    case alphabetical  // A–Z, COLLATE NOCASE

    var next: TagSortMode { self == .frequency ? .alphabetical : .frequency }
    var symbolName: String {
        self == .frequency ? "arrow.down.right.circle" : "textformat"
    }
    var help: String {
        self == .frequency ? "정렬: 빈도순 (탭하여 가나다순으로)"
                           : "정렬: 가나다순 (탭하여 빈도순으로)"
    }
}

private struct SidebarView: View {
    @ObservedObject var store: FileStore
    @State private var editing: FolderVM?
    @State private var creating: Bool = false
    @State private var createName: String = ""
    /// Folder id currently hovered by a file drag (nil = none). Drives the
    /// subtle drop highlight on the targeted folder row.
    @State private var dropTargetID: String?
    @State private var unfiledTargeted: Bool = false
    @State private var archiveTargeted: Bool = false
    @AppStorage("tagSortMode") private var tagSortModeRaw: String =
        TagSortMode.frequency.rawValue
    @AppStorage("tagNestedView") private var tagNestedView: Bool = false
    @AppStorage("showDateTags") private var showDateTags = false
    /// A bounded flat row list keeps macOS outline diffing responsive for large
    /// libraries. Parent groups start closed; search can reach every tag.
    @State private var expandedTagParents: Set<String> = []
    @State private var tagQuery = ""
    @State private var tagRows: [SidebarTags.Row] = []
    @State private var tagRowLimit = 80

    private var tagRequest: SidebarTags.Request {
        SidebarTags.Request(
            entries: store.tagCounts.map { SidebarTags.Entry(tag: $0.tag, count: $0.count) },
            pinned: store.pinnedTags, alphabetical: tagSortMode == .alphabetical,
            nested: tagNestedView, expanded: expandedTagParents, query: tagQuery,
            showDateTags: showDateTags
        )
    }

    private var tagSortMode: TagSortMode {
        TagSortMode(rawValue: tagSortModeRaw) ?? .frequency
    }

    var body: some View {
        List(selection: Binding(
            get: { store.sidebar },
            set: { if let v = $0 { store.sidebar = v } }
        )) {
            // Library status card (counts, cache progress, ElevenLabs
            // credit) — scrolls away with the sidebar, never selectable.
            Section {
                LibraryOverview(store: store)
                    .listRowInsets(EdgeInsets(top: 2, leading: 6, bottom: 6, trailing: 6))
                    .listRowBackground(Color.clear)
                    .selectionDisabled()
            }
            Section {
                row(.allFiles, "tray.full", "All files", store.categoryCounts.all)
                // Dropping a file on Unfiled clears its folder assignment.
                row(.unfiled, "tray", "Unfiled", store.categoryCounts.unfiled)
                    .background(
                        unfiledTargeted ? Color.accentColor.opacity(0.18) : Color.clear,
                        in: RoundedRectangle(cornerRadius: AppUI.tightRadius)
                    )
                    .dropDestination(for: String.self) { items, _ in
                        guard let fileID = items.first, !fileID.isEmpty else { return false }
                        store.assignFolder(fileID, folderID: nil)
                        return true
                    } isTargeted: { unfiledTargeted = $0 }
                row(.starred, "star.fill", "Starred", store.categoryCounts.starred,
                    tint: FileRow.starGold)
                // Archived (사용 완료) recordings live only here. Dropping a
                // recording on the row archives it.
                row(.archive, "archivebox", "Archive", store.categoryCounts.archive)
                    .background(
                        archiveTargeted ? Color.accentColor.opacity(0.18) : Color.clear,
                        in: RoundedRectangle(cornerRadius: AppUI.tightRadius)
                    )
                    .dropDestination(for: String.self) { items, _ in
                        guard let fileID = items.first, !fileID.isEmpty else { return false }
                        Task { await store.archive(fileID) }
                        return true
                    } isTargeted: { archiveTargeted = $0 }
                    .help("사용 완료·중요도 낮은 녹음 — 다른 목록에서는 숨겨짐. 녹음을 끌어다 놓으면 아카이브")
                row(.trash, "trash", "Trash", store.categoryCounts.trash)
            }
            Section {
                ForEach(store.folders) { folder in
                    HStack {
                        Image(systemName: folder.sfSymbol)
                            .foregroundStyle(folder.color.flatMap { Color(hex: $0) } ?? .secondary)
                            .frame(width: 18)
                        Text(folder.name)
                            .font(AppUI.rowTitleFont)
                            .lineLimit(1)
                        Spacer()
                        Text("\(folder.count)")
                            .font(AppUI.metaFont)
                            .foregroundStyle(.tertiary)
                            .frame(width: 34, alignment: .trailing)
                    }
                    .padding(.vertical, 2)
                    .background(
                        dropTargetID == folder.id
                            ? Color.accentColor.opacity(0.18)
                            : Color.clear,
                        in: RoundedRectangle(cornerRadius: AppUI.tightRadius)
                    )
                    .tag(SidebarItem.folder(folder.id))
                    .contextMenu {
                        Button("Edit folder") { editing = folder }
                        Button("Delete", role: .destructive) {
                            Task { await store.deleteFolder(folder.id) }
                        }
                    }
                    // Drop a dragged file row here to re-file it (single-folder
                    // replace semantics, same as the radio menus).
                    .dropDestination(for: String.self) { items, _ in
                        guard let fileID = items.first, !fileID.isEmpty else { return false }
                        store.assignFolder(fileID, folderID: folder.id)
                        return true
                    } isTargeted: { targeted in
                        if targeted {
                            dropTargetID = folder.id
                        } else if dropTargetID == folder.id {
                            dropTargetID = nil
                        }
                    }
                }
            } header: {
                HStack {
                    Text("Folders")
                        .font(AppUI.sectionFont)
                    Spacer()
                    Button {
                        createName = ""
                        creating = true
                    } label: {
                        Image(systemName: "plus").font(AppUI.sectionFont)
                    }
                    .buttonStyle(.borderless)
                    .help("New folder")
                }
                .padding(.vertical, 2)
            }

            if !store.tagCounts.isEmpty {
                Section {
                    TextField("태그 검색", text: $tagQuery)
                        .textFieldStyle(.roundedBorder)
                        .help("전체 태그에서 검색")
                    Toggle("날짜·숫자 태그 포함", isOn: $showDateTags)
                        .font(AppUI.metaFont)
                        .help("기본은 키워드 우선. 검색하거나 고정한 날짜 태그는 항상 표시합니다.")
                    // Exactly one row per stable id. The old nested ForEach
                    // returned a variable number of rows per parent and made
                    // NSOutlineView recursively walk the entire tag tree.
                    ForEach(Array(tagRows.prefix(tagRowLimit))) { entry in
                        sidebarTagRow(entry)
                    }
                    if tagRows.count > tagRowLimit {
                        Button("더 보기 (\(tagRows.count - tagRowLimit)개 남음)") {
                            tagRowLimit += 80
                        }
                        .buttonStyle(.borderless)
                        .font(AppUI.metaFont)
                    }
                } header: {
                    HStack(spacing: 6) {
                        Text("Tags")
                            .font(AppUI.sectionFont)
                        Spacer()
                        Button {
                            tagSortModeRaw = tagSortMode.next.rawValue
                        } label: {
                            Image(systemName: tagSortMode.symbolName)
                                .font(AppUI.sectionFont)
                        }
                        .buttonStyle(.borderless)
                        .help(tagSortMode.help)
                        Button {
                            tagNestedView.toggle()
                        } label: {
                            Image(systemName: tagNestedView
                                  ? "list.bullet.indent" : "list.bullet")
                                .font(AppUI.sectionFont)
                        }
                        .buttonStyle(.borderless)
                        .help(tagNestedView
                              ? "중첩 보기 켜짐 (탭하여 평면 목록으로)"
                              : "중첩 보기 꺼짐 (탭하여 parent/child 트리로)")
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .listStyle(.sidebar)
        .task(id: tagRequest) {
            let request = tagRequest
            let rows = await Task.detached(priority: .userInitiated) {
                SidebarTags.rows(for: request)
            }.value
            guard !Task.isCancelled, tagRequest == request else { return }
            if tagRows != rows { tagRows = rows }
        }
        .onChange(of: tagQuery) { _, _ in tagRowLimit = 80 }
        .onChange(of: showDateTags) { _, _ in tagRowLimit = 80 }
        .onChange(of: tagNestedView) { _, _ in tagRowLimit = 80 }
        .onChange(of: tagSortModeRaw) { _, _ in tagRowLimit = 80 }

        .safeAreaInset(edge: .bottom) {
            HStack {
                Text(AppVersion.shortLine)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
        }
        .sheet(item: $editing) { folder in
            EditFolderSheet(folder: folder, store: store) { editing = nil }
        }
        .sheet(isPresented: $creating) {
            createSheet()
        }
    }

    private func createSheet() -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New folder").font(.headline)
            TextField("Name", text: $createName)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 280)
            HStack {
                Spacer()
                Button("Cancel") { creating = false }
                Button("Create") {
                    Task {
                        await store.createFolder(name: createName)
                        creating = false
                    }
                }.keyboardShortcut(.defaultAction).disabled(createName.isEmpty)
            }
        }.padding(AppUI.spacingXL)
    }

    @ViewBuilder
    private func row(_ item: SidebarItem, _ symbol: String,
                     _ title: String, _ count: Int,
                     tint: Color? = nil) -> some View {
        HStack {
            if let tint {
                Label {
                    Text(title)
                } icon: {
                    Image(systemName: symbol).foregroundStyle(tint)
                }
                .font(AppUI.rowTitleFont)
            } else {
                Label(title, systemImage: symbol)
                    .font(AppUI.rowTitleFont)
            }
            Spacer()
            Text("\(count)")
                .font(AppUI.metaFont)
                .foregroundStyle(.tertiary)
                .frame(width: 34, alignment: .trailing)
        }
        .padding(.vertical, 2)
        .tag(item)
    }

    private func sidebarTagRow(_ entry: SidebarTags.Row) -> some View {
        HStack(spacing: 4) {
            if entry.indent {
                Spacer().frame(width: 28)
            }
            if entry.isParent {
                Button {
                    if expandedTagParents.contains(entry.tag) {
                        expandedTagParents.remove(entry.tag)
                    } else {
                        expandedTagParents.insert(entry.tag)
                    }
                } label: {
                    Image(systemName: entry.expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 12)
                }
                .buttonStyle(.plain)
                .help(entry.expanded ? "태그 그룹 접기" : "태그 그룹 펼치기")
            }
            Image(systemName: entry.pinned ? "pin.fill" : "tag")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(entry.pinned ? FileRow.starGold : Color.secondary)
                .frame(width: 18)
            Text("#\(entry.title)")
                .font(AppUI.rowTitleFont)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            Text("\(entry.count)")
                .font(AppUI.metaFont)
                .foregroundStyle(.tertiary)
                .frame(width: 34, alignment: .trailing)
        }
        .padding(.vertical, 2)
        .tag(entry.isParent ? SidebarItem.tagPrefix(entry.tag) : SidebarItem.tag(entry.tag))
        .contextMenu {
            if !entry.isParent {
                Button {
                    Task {
                        if entry.pinned { await store.unpinTag(entry.tag) }
                        else { await store.pinTag(entry.tag) }
                    }
                } label: {
                    Label(entry.pinned ? "고정 해제" : "고정",
                          systemImage: entry.pinned ? "pin.slash" : "pin")
                }
            }
        }
    }

}

// MARK: - Folder radio menu

/// Shared menu body for assigning a file's single Plaud folder. Radio
/// behavior: a checkmark marks the current folder only; picking a folder
/// replaces the assignment, and picking the current folder again (or the
/// explicit "Unfiled" item at the top) clears it.
private struct FolderRadioMenuItems: View {
    @ObservedObject var store: FileStore
    let fileID: String

    var body: some View {
        let assigned = store.folderIDs(for: fileID)
        Button {
            store.assignFolder(fileID, folderID: nil)
        } label: {
            if assigned.isEmpty {
                Label("Unfiled", systemImage: "checkmark")
            } else {
                Label("Unfiled", systemImage: "tray")
            }
        }
        Divider()
        ForEach(store.folders) { folder in
            let isCurrent = assigned.contains(folder.id)
            Button {
                // Re-clicking the current folder clears the assignment.
                store.assignFolder(fileID, folderID: isCurrent ? nil : folder.id)
            } label: {
                if isCurrent {
                    Label(folder.name, systemImage: "checkmark")
                } else {
                    Text(folder.name)
                }
            }
        }
    }
}

// MARK: - File List

/// Identifiable wrapper so a plain file-id string can drive `.sheet(item:)`.
private struct MoveSheetTarget: Identifiable {
    let id: String
}

private struct FileListView: View {
    @ObservedObject var store: FileStore
    /// File currently picking a destination folder via the swipe "Move…"
    /// action (nil = sheet closed).
    @State private var moveTarget: MoveSheetTarget?
    /// A recording in the trash waiting for "delete for good" confirmation.
    @State private var purgeTarget: MoveSheetTarget?
    /// Persisted search scope: false = 파일명, true = 전체내용. Mirrored into the
    /// store so the filter/debounce logic can read it off the main actor.
    @AppStorage("searchScope") private var searchScopeContent: Bool = false
    /// Row density — compact or comfortable (larger, wrapping title).
    @AppStorage("rowDensity") private var rowDensityRaw: String = RowDensity.compact.rawValue
    private var rowDensity: RowDensity { RowDensity(rawValue: rowDensityRaw) ?? .compact }

    /// Trimmed query for the empty-state check.
    private var trimmedQuery: String {
        store.search.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var calendarMonth: CalendarDay {
        store.calendarMonth ?? CalendarDay(Date()).monthStart
    }

    /// Rows the list shows: everything the filters let through, or — in
    /// calendar mode — just the month/day picked in the calendar.
    private var listedFiles: [PlaudFileVM] {
        guard store.libraryMode == .calendar else { return store.files }
        return RecordingCalendarModel.files(store.files, month: calendarMonth,
                                            days: store.calendarSelection.days)
    }

    /// True when content search is active, settled (not running), and produced
    /// zero visible rows — drives the dedicated empty state.
    private var contentSearchEmpty: Bool {
        searchScopeContent && !trimmedQuery.isEmpty
            && !store.contentSearchRunning
            && store.contentSearchQuery == trimmedQuery
            && store.files.isEmpty
    }

    var body: some View {
        let activities = store.recordingActivities
        VStack(spacing: 0) {
            if store.lastClassifyApply != nil {
                ClassifyUndoBanner(store: store)
                    .padding(.horizontal, AppUI.spacingM)
                    .padding(.bottom, 8)
            }

            // Polished search bar: rounded container with consistent internal treatment
            HStack(spacing: 8) {
                // Magnifier doubles as a scope menu (파일명 ⇄ 전체내용).
                Menu {
                    Picker("", selection: $searchScopeContent) {
                        Label("파일명", systemImage: "textformat")
                            .tag(false)
                        Label("전체 내용", systemImage: "doc.text.magnifyingglass")
                            .tag(true)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    Divider()
                    Toggle("확정 용어집으로 확장", isOn: $store.useSearchGlossary)
                    Button("용어집 다시 읽기") { Task { await store.refreshSearchGlossary() } }
                    Button("로컬 의미 색인 갱신") { Task { await store.updateSemanticIndex() } }
                        .disabled(store.semanticIndexing)
                } label: {
                    Image(systemName: searchScopeContent
                          ? "doc.text.magnifyingglass" : "magnifyingglass")
                        .foregroundStyle(searchScopeContent
                                         ? AppUI.accentPink : .secondary)
                        .frame(width: 18)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("검색 범위: 파일명 또는 전체 내용")

                IMETextField(searchScopeContent ? "전체 내용 검색" : "파일명 검색",
                             text: $store.search, plain: true)
                    .frame(maxWidth: .infinity)
                    .help("공백은 모두 포함 · \"예산 회의\"는 연속 구문 · -초안은 제외")

                if store.contentSearchRunning {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 14, height: 14)
                }

                if searchScopeContent {
                    Button(store.semanticActive ? "일반 검색" : "의미 검색") {
                        store.toggleSemanticSearch()
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(trimmedQuery.isEmpty || (store.semanticActive && store.contentSearchRunning))
                    .help("로컬 임베딩으로 표현이 다른 후보까지 찾습니다. 검색어를 바꾸면 일반 검색으로 돌아갑니다.")
                }

                // Row density picker — the lifecycle badge keeps its own line.
                Menu {
                    Picker("행 밀도", selection: $rowDensityRaw) {
                        ForEach(RowDensity.allCases) { d in
                            Label(d.title, systemImage: d.symbol).tag(d.rawValue)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Image(systemName: rowDensity.symbol)
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("행 밀도: 조밀 또는 여유 — 사용 단계는 별도 줄에 표시")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            // Clean modern search container – matches the dark theme and metric cards above.
            // Uses subtle dark fill with rounded corners for a cohesive header area.
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(NSColor.controlBackgroundColor).opacity(0.75))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
            )
            // Keep the store's scope mirror in sync with the persisted toggle.
            .onAppear { store.contentSearchScope = searchScopeContent }
            .onChange(of: searchScopeContent) { _, newValue in
                store.contentSearchScope = newValue
            }

            usageFilter
            searchDetails

            if !searchScopeContent && store.showingFilenameSuggestions {
                Text("일치하는 파일명 없음 · 한 글자 다른 후보 \(store.files.count)건")
                    .font(AppUI.metaFont).foregroundStyle(.secondary).padding(.bottom, 8)
            }
            if searchScopeContent && !trimmedQuery.isEmpty
                && store.contentSearchQuery == trimmedQuery && !store.files.isEmpty {
                HStack {
                    Text("\(store.semanticActive ? "의미 + 키워드" : "로컬 검색") · \(store.files.count)건 표시")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if store.contentSearchHasMore {
                        Button("더 보기") { store.showMoreSearchResults() }
                            .buttonStyle(.link)
                            .disabled(store.contentSearchRunning)
                            .help("현재 범위에서 최대 \(FileStore.searchPageSize)건을 더 표시합니다.")
                    }
                }
                .font(AppUI.metaFont)
                .padding(.horizontal, 10)
                .padding(.bottom, 8)
            }

            if store.libraryMode == .calendar {
                RecordingCalendarView(
                    files: store.files,
                    month: Binding(get: { calendarMonth },
                                   set: { store.calendarMonth = $0 }),
                    selection: $store.calendarSelection
                )
                .padding(.horizontal, AppUI.spacingM)
                .padding(.bottom, 8)
                calendarScopeBar
            }
            Divider()

            ScrollViewReader { proxy in
            List(selection: $store.selectedID) {
                ForEach(listedFiles) { file in
                    FileRow(file: file,
                            isSelected: store.selectedID == file.id,
                            density: rowDensity,
                            activity: activities[file.id] ?? [],
                            match: searchScopeContent ? store.contentMatches[file.id] : nil,
                            onToggleStar: { store.toggleStar(file.id) })
                        .tag(Optional(file.id))
                        // Flat rows own their padding; zero insets keep the
                        // accent bar + hover fill flush with the list edges.
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        // Drag onto a sidebar folder (or Unfiled) to re-file.
                        // Payload is the plain file id string; click-to-select
                        // is untouched because the drag only starts on movement.
                        // Drag and swipeActions coexist in List — the swipe
                        // only triggers on a horizontal two-finger gesture.
                        .draggable(file.id)
                        .contextMenu {
                            Button {
                                store.toggleStar(file.id)
                            } label: {
                                Label(file.starred ? "Unstar" : "Star",
                                      systemImage: file.starred ? "star.slash" : "star")
                            }
                            let archived = ArchiveVisibility.isArchived(file.usageStatus)
                            Button {
                                Task {
                                    if archived { await store.unarchive(file.id) }
                                    else { await store.archive(file.id) }
                                }
                            } label: {
                                Label(archived ? "Unarchive" : "Archive",
                                      systemImage: archived ? "tray.and.arrow.up" : "archivebox")
                            }
                            Divider()
                            Menu("사용 단계") {
                                UsageStageMenuItems(store: store, fileID: file.id,
                                                    current: file.usageStatus)
                            }
                            Divider()
                            Button("Rename…") {
                                if let newName = promptForFilename(current: file.filename ?? "") {
                                    store.renameFile(file.id, to: newName)
                                }
                            }
                            Button("Open in Plaud Web") {
                                store.openInPlaudWeb(file.id)
                            }
                            Button("Copy Plaud URL") {
                                store.copyPlaudWebURL(file.id)
                            }
                            // plaudnote:// — reopens this recording in this app
                            // from Hookmark, Obsidian or any other app.
                            Button("Copy App Link (Markdown)") {
                                store.copyMarkdownLink(file.id)
                            }
                            Button("Copy App Link (URL)") {
                                store.copyAppLink(file.id)
                            }
                            Divider()
                            // Radio semantics: a file lives in at most ONE
                            // folder (Plaud Web breaks with several). Clicking
                            // a folder replaces the assignment; clicking the
                            // current folder again (or Unfiled) clears it.
                            Menu("Move to folder") {
                                FolderRadioMenuItems(store: store, fileID: file.id)
                            }
                            Button("Send to Obsidian") {
                                Task { await store.sendToObsidian(file.id) }
                            }
                            Button("Transcribe with ElevenLabs") {
                                Task { await store.transcribeWithElevenLabs(file.id) }
                            }
                            Divider()
                            // Plaud 4.0's trash: restorable until deleted
                            // for good from the trash itself.
                            if file.isTrash {
                                Button("휴지통에서 복원") {
                                    Task { await store.restoreFromTrash(file.id) }
                                }
                                Button("영구 삭제…", role: .destructive) {
                                    purgeTarget = MoveSheetTarget(id: file.id)
                                }
                            } else {
                                Button("휴지통으로 이동", role: .destructive) {
                                    Task { await store.moveToTrash(file.id) }
                                }
                            }
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            // Toggle archived <-> unused via the existing
                            // usage-status path. Trash lives in the context
                            // menu, never on a full swipe.
                            let isArchived = ArchiveVisibility.isArchived(file.usageStatus)
                            Button {
                                Task {
                                    if isArchived { await store.unarchive(file.id) }
                                    else { await store.archive(file.id) }
                                }
                            } label: {
                                Label(isArchived ? "Unarchive" : "Archive",
                                      systemImage: isArchived
                                          ? "tray.and.arrow.up" : "archivebox")
                            }
                            .tint(.gray)
                            // Second leading action — never triggered by a
                            // full swipe (that stays Archive).
                            Button {
                                store.toggleStar(file.id)
                            } label: {
                                Label(file.starred ? "Unstar" : "Star",
                                      systemImage: file.starred
                                          ? "star.slash" : "star.fill")
                            }
                            .tint(.yellow)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button {
                                moveTarget = MoveSheetTarget(id: file.id)
                            } label: {
                                Label("Move…", systemImage: "folder")
                            }
                            .tint(.indigo)
                            if !file.folderNames.isEmpty {
                                Button {
                                    store.assignFolder(file.id, folderID: nil)
                                } label: {
                                    Label("Unfile", systemImage: "folder.badge.minus")
                                }
                                .tint(.orange)
                            }
                        }
                }
            }
            .listStyle(.plain)
            .overlay {
                if store.files.isEmpty && !store.usageStages.isEmpty && !store.contentSearchRunning {
                    VStack(spacing: 10) {
                        Text("선택한 사용 단계에 해당하는 녹음이 없습니다.")
                            .multilineTextAlignment(.center)
                        Button("사용 단계 필터 해제") { store.usageStages = [] }
                    }
                    .padding()
                } else if contentSearchEmpty {
                    contentSearchEmptyState
                } else if store.sidebar == .archive && store.files.isEmpty
                            && trimmedQuery.isEmpty {
                    CenteredHint(systemImage: "archivebox",
                                 title: "아카이브가 비어 있습니다",
                                 detail: "중요도가 낮거나 다 쓴 녹음을 Archive로 보내면 다른 목록에서 사라지고 여기 모입니다. 행을 오른쪽으로 밀거나, 우클릭 ▸ Archive, 또는 사이드바 Archive로 끌어다 놓으세요.")
                } else if store.libraryMode == .calendar && listedFiles.isEmpty
                            && !store.files.isEmpty {
                    CenteredHint(systemImage: "calendar",
                                 title: store.calendarSelection.isEmpty
                                    ? "이 달에는 녹음이 없습니다" : "고른 날짜에 녹음이 없습니다",
                                 detail: "달 제목을 눌러 녹음이 있는 달로 이동할 수 있어요.")
                }
            }
            // Deep links (plaudnote://) select a row that may be far down
            // the list; scroll it to the middle once the filters settle.
            .onChange(of: store.revealRequest) { _, request in
                guard let request else { return }
                Task { @MainActor in
                    // A long List only estimates the height of rows it has
                    // not drawn yet, so the first jump to a far row lands
                    // short; the second, once rows near it are laid out,
                    // lands on it.
                    for delay in [80, 250] {
                        try? await Task.sleep(for: .milliseconds(delay))
                        guard store.revealRequest == request else { return }
                        proxy.scrollTo(request.id, anchor: .center)
                    }
                }
            }
            }
        }
        .sheet(item: $moveTarget) { target in
            MoveToFolderSheet(store: store, fileID: target.id) { moveTarget = nil }
        }
        .confirmationDialog(
            "Plaud에서 영구 삭제할까요?",
            isPresented: Binding(
                get: { purgeTarget != nil },
                set: { if !$0 { purgeTarget = nil } }
            ),
            titleVisibility: .visible,
            presenting: purgeTarget
        ) { target in
            Button("영구 삭제", role: .destructive) {
                Task { await store.purgeFromTrash(target.id) }
            }
            Button("취소", role: .cancel) {}
        } message: { _ in
            Text("오디오·전사·요약이 Plaud에서 지워지며 되돌릴 수 없습니다. 이 앱의 CMDS 전사와 최종본 파일은 남습니다.")
        }
        // Selecting a recording dismisses the auto-classify undo banner.
        .onChange(of: store.selectedID) { _, _ in
            store.lastClassifyApply = nil
        }
    }

    private var searchDetails: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !store.searchExpansions.isEmpty {
                let values = store.searchExpansions.joined(separator: " · ")
                Text("용어집 확장: \(values)").lineLimit(2).help(values)
            }
            if let notice = store.searchNotice { Text(notice) }
            if store.semanticIndexing {
                HStack {
                    ProgressView().controlSize(.mini)
                    Text("로컬 의미 색인 갱신 중 · 일반 검색은 계속 사용할 수 있습니다.")
                }
            } else if let notice = store.indexNotice { Text(notice) }
        }
        .font(AppUI.metaFont).foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
    }

    private var usageFilter: some View {
        HStack(spacing: 8) {
            let sidebar = store.sidebar
            Menu {
                Button("전체 단계 (사용 완료 포함)") { store.usageStages = UsageStageFilter.all }
                if sidebar != .trash {
                    Button("기본 (사용 완료 제외)") { store.usageStages = [] }
                }
                Divider()
                ForEach(UsageStage.allCases) { stage in
                    Toggle(stage.title, isOn: Binding(
                        get: { UsageStageFilter.ticked(store.usageStages, in: sidebar).contains(stage) },
                        set: { selected in
                            store.usageStages = UsageStageFilter.toggling(
                                stage, on: selected, stored: store.usageStages, in: sidebar)
                        }
                    ))
                }
            } label: {
                Label("사용 단계", systemImage: "line.3.horizontal.decrease.circle")
            }
            .fixedSize()
            .disabled(sidebar == .archive)
            .help(sidebar == .archive
                  ? "Archive에는 사용 완료 녹음만 있습니다."
                  : "체크한 단계의 녹음만 표시합니다. 사용 완료는 기본으로 빠지고 Archive에 모입니다.")
            Text(UsageStageFilter.label(store.usageStages, in: sidebar))
                .font(AppUI.metaFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if UsageStageFilter.isActive(store.usageStages, in: sidebar) {
                Button { store.usageStages = [] } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("사용 단계 필터 해제")
                .help("사용 단계 필터 해제")
            }
            Picker("보기", selection: $store.libraryMode) {
                Image(systemName: "list.bullet")
                    .accessibilityLabel("목록")
                    .tag(LibraryMode.list)
                Image(systemName: "calendar")
                    .accessibilityLabel("달력")
                    .tag(LibraryMode.calendar)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("목록 / 달력 보기 — 달력에서 날짜를 눌러 그날 녹음만 보기")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    /// What the calendar narrowed the list to, with a way back to the month.
    private var calendarScopeBar: some View {
        let rows = listedFiles
        let totalMs = rows.reduce(0.0) { $0 + max(0, $1.durationMs ?? 0) }
        let scope: String = {
            if !store.calendarSelection.isEmpty {
                return store.calendarSelection.summary()
            }
            return calendarMonth.date()?.formatted(.dateTime.year().month(.wide)) ?? ""
        }()
        return HStack(spacing: 6) {
            Image(systemName: store.calendarSelection.isEmpty ? "calendar" : "calendar.day.timeline.left")
                .foregroundStyle(.secondary)
            Text(scope)
                .font(AppUI.sectionFont)
            Text("· \(rows.count)개 · \(RecordingCalendarModel.durationLabel(ms: totalMs))")
                .font(AppUI.metaFont)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if !store.calendarSelection.isEmpty {
                Button("달 전체") { store.calendarSelection = CalendarSelection() }
                    .buttonStyle(.borderless)
                    .font(AppUI.metaFont)
                    .help("선택한 날짜를 풀고 이 달 전체 보기")
            }
            if store.calendarSelection.days.count == 1,
               let day = store.calendarSelection.days.first {
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(RecordingLink.url(forDay: day).absoluteString, forType: .string)
                } label: {
                    Image(systemName: "link")
                }
                .buttonStyle(.borderless)
                .help("이 날짜 링크 복사 (plaudnote://day) — 데일리 노트에 붙이면 이 날 녹음 목록으로 바로 열림")
            }
        }
        .padding(.horizontal, AppUI.spacingM + 2)
        .padding(.bottom, 6)
    }

    /// Shown when 전체내용 search settles with zero hits. Notes that only
    /// cached recordings are indexed (uncached ones can't be searched yet).
    private var contentSearchEmptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 28, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
            Text("전체 내용에서 '\(trimmedQuery)' 결과 없음")
                .font(AppUI.rowTitleFont)
                .multilineTextAlignment(.center)
            Text("캐시된 녹음만 검색됩니다 — 아직 받아오지 않은 녹음은 색인되지 않아요.")
                .font(AppUI.metaFont)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(AppUI.spacingXL)
        .frame(maxWidth: 280)
        .background(AppUI.cardFill, in: RoundedRectangle(cornerRadius: AppUI.radius))
    }
}

/// Transient bar offering to undo the last auto-classify. Auto-dismisses
/// after ~12s (or when a recording is selected — handled by the list).
private struct ClassifyUndoBanner: View {
    @ObservedObject var store: FileStore

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(AppUI.accentPink)
            Text("\(store.lastClassifyApply?.count ?? 0)개 자동 분류됨")
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 6)
            Button {
                Task { await store.classifyUndo() }
            } label: {
                Label("되돌리기", systemImage: "arrow.uturn.backward")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .disabled(store.classifyRunning)
            Button {
                store.lastClassifyApply = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("배너 닫기")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(AppUI.accentPink.opacity(0.10), in: RoundedRectangle(cornerRadius: AppUI.radius))
        .overlay(
            RoundedRectangle(cornerRadius: AppUI.radius)
                .stroke(AppUI.accentPink.opacity(0.30), lineWidth: 1)
        )
        .task(id: store.lastClassifyApply?.at) {
            // Auto-dismiss after ~12s unless replaced by a newer apply.
            let stamp = store.lastClassifyApply?.at
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            if store.lastClassifyApply?.at == stamp {
                store.lastClassifyApply = nil
            }
        }
    }
}

/// Compact destination picker for the swipe "Move…" action: Unfiled + every
/// folder, single-folder radio semantics (same write path as the menus).
private struct MoveToFolderSheet: View {
    @ObservedObject var store: FileStore
    let fileID: String
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Move to folder").font(.headline)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, AppUI.spacingL)
            .padding(.vertical, AppUI.spacingM)

            Divider()

            ScrollView {
                VStack(spacing: 2) {
                    destinationRow(folder: nil)
                    ForEach(store.folders) { folder in
                        destinationRow(folder: folder)
                    }
                }
                .padding(AppUI.spacingS)
            }
            .frame(maxHeight: 340)
        }
        .frame(width: 300)
    }

    private func destinationRow(folder: FolderVM?) -> some View {
        let assigned = store.folderIDs(for: fileID)
        let isCurrent = folder.map { assigned.contains($0.id) } ?? assigned.isEmpty
        return Button {
            store.assignFolder(fileID, folderID: folder?.id)
            dismiss()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: folder?.sfSymbol ?? "tray")
                    .foregroundStyle(
                        folder?.color.flatMap { Color(hex: $0) } ?? .secondary
                    )
                    .frame(width: 18)
                Text(folder?.name ?? "Unfiled")
                    .font(AppUI.bodyFont)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: AppUI.tightRadius))
        }
        .buttonStyle(.plain)
    }
}

private struct LibraryOverview: View {
    @ObservedObject var store: FileStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("CMDSPACE")
                        .font(.system(size: 10, weight: .heavy))
                        .foregroundStyle(AppUI.brandGreen)
                    Text("Recordings")
                        .font(.system(size: 18, weight: .bold))
                }
                Spacer()
                Image(systemName: "waveform.badge.sparkles")
                    .font(.system(size: 18, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(AppUI.accentPink)
            }

            // Three across when the sidebar is wide enough; at narrow
            // widths Cached (the longest value) drops to its own row.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { allCard; unfiledCard; cachedCard }
                    .frame(minWidth: 252)
                VStack(spacing: 6) {
                    HStack(spacing: 6) { allCard; unfiledCard }
                    cachedCard
                }
            }

            elevenLabsLine
        }
        .padding(10)
        // 2026 Liquid Glass inspired: regularMaterial + brand tint overlay + glass stroke
        .background(
            RoundedRectangle(cornerRadius: AppUI.glassRadius)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppUI.glassRadius)
                .stroke(AppUI.glassStroke, lineWidth: 0.6)
        )
    }

    private var allCard: some View {
        MiniMetricCard(label: "All", value: "\(store.categoryCounts.all)",
                       systemName: "tray.full", color: AppUI.brandGreen)
    }

    private var unfiledCard: some View {
        MiniMetricCard(label: "Unfiled", value: "\(store.categoryCounts.unfiled)",
                       systemName: "tray", color: AnuPalette.sky)
    }

    private var cachedCard: some View {
        MiniMetricCard(label: "Cached",
                       value: "\(store.cacheStatus.cached)/\(store.cacheStatus.total)",
                       systemName: "bolt.horizontal.circle", color: AppUI.accentPink)
    }

    /// ElevenLabs STT credit balance + next reset — the budget behind
    /// CMDS transcription and the dual pipeline. Hidden until fetched;
    /// turns orange under 10% remaining.
    @ViewBuilder
    private var elevenLabsLine: some View {
        if let el = store.elevenLabs, el.status == "ok",
           let remaining = el.remaining, let limit = el.limit, limit > 0 {
            let low = Double(remaining) / Double(limit) < 0.1
            HStack(spacing: 5) {
                Image(systemName: "waveform.circle")
                    .font(.system(size: 10.5, weight: .semibold))
                Text("ElevenLabs \(Self.compact(remaining)) / \(Self.compact(limit)) 크레딧")
                    .font(.system(size: 10.5, weight: .semibold))
                if let reset = el.resetAt, reset > 0 {
                    Text("· 갱신 \(Self.resetLabel(reset))")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(low ? Color.orange : Color.secondary)
            .help(
                "CMDS 전사(ElevenLabs Scribe)·듀얼 파이프라인이 소비하는 크레딧"
                + (el.tier.map { " — \($0) 플랜" } ?? "")
            )
        }
    }

    private static func compact(_ n: Int) -> String {
        n >= 10_000 ? "\(Int((Double(n) / 1000).rounded()))k" : "\(n)"
    }

    private static func resetLabel(_ unix: Int) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(unix))
        let fmt = DateFormatter()
        fmt.dateFormat = "M/d"
        return fmt.string(from: date)
    }
}

private struct MiniMetricCard: View {
    let label: String
    let value: String
    let systemName: String
    let color: Color
    /// When true the whole tile is tinted with `color` — used for the Status
    /// tile so an applied usage status is unmistakable.
    var tinted: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: systemName)
                    .font(.system(size: 10.5, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                Text(label)
                    .font(.system(size: 10.5, weight: .bold))
                    .lineLimit(1)
            }
            .foregroundStyle(color)
            Text(value)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(tinted ? color : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
        }
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            tinted ? color.opacity(0.14) : Color(NSColor.controlBackgroundColor).opacity(0.42),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(tinted ? color.opacity(0.45) : AppUI.cardStroke.opacity(0.7), lineWidth: 1)
        )
    }
}

/// Dense row with a lifecycle rail/badge and an independent selection fill.
private struct FileRow: View {
    let file: PlaudFileVM
    let isSelected: Bool
    /// Compact or comfortable title/spacing layout.
    var density: RowDensity = .compact
    var activity: [String] = []
    /// FTS snippet (with « » around the matched span) shown only in
    /// content-search mode; nil otherwise.
    var match: Database.SearchHit? = nil
    /// Clicking the dot/star slot toggles the star (small tap target only,
    /// so row selection elsewhere is untouched).
    let onToggleStar: () -> Void
    @State private var hovering = false

    private var comfortable: Bool { density == .comfortable }

    /// Leading inset for line 2 so it aligns with the title after the
    /// 11pt state-dot slot + 8pt spacing.
    private static let metaIndent: CGFloat = 19
    private static let metaFont = Font.system(size: 11.5)
    /// Warm gold for the starred state — pretty in dark mode, not neon.
    static let starGold = Color(red: 0.95, green: 0.72, blue: 0.25)

    var body: some View {
        VStack(alignment: .leading, spacing: comfortable ? 4 : 3) {
            HStack(spacing: 8) {
                stateDot
                Text(file.filename ?? "(untitled)")
                    .font(.system(size: comfortable ? 15 : 14, weight: .semibold))
                    .lineLimit(comfortable ? 2 : 1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                    .help(file.filename ?? "(untitled)")
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 8)
                if let date = file.createdAt {
                    Text(Self.formatRowDate(date))
                        .font(Self.metaFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .help(formatRecordingTimestampFull(date))
                }
            }
            // Give lifecycle its own line so folder/tag chips cannot squeeze it out.
            if let usage = meaningfulUsage {
                usageChip(usage)
                    .padding(.leading, Self.metaIndent)
            }
            if let primary = activity.first {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                        .accessibilityHidden(true)
                    Text(primary).font(Self.metaFont.weight(.medium))
                    if activity.count > 1 {
                        Text("+\(activity.count - 1)").font(Self.metaFont)
                    }
                }
                .foregroundStyle(.secondary)
                .padding(.leading, Self.metaIndent)
                .help(activity.joined(separator: "\n"))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(activity.joined(separator: ", "))
            }
            metaLine
            if let match {
                snippetLine("\(match.label) · \(match.snippet)")
            }
        }
        .padding(.horizontal, AppUI.spacingM)
        .padding(.vertical, comfortable ? 10 : 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(rowFill)
        .background((meaningfulUsage?.color ?? .clear).opacity(0.045))
        .overlay(alignment: .leading) {
            // Stage rail stays visible; neutral row fill independently marks selection.
            if isSelected || meaningfulUsage != nil {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(meaningfulUsage?.color ?? Color.accentColor)
                    .frame(width: 3)
                    .padding(.vertical, 3)
            }
        }
        .onHover { hovering = $0 }
    }

    private var rowFill: Color {
        if isSelected { return Color.primary.opacity(0.09) }
        if hovering { return Color.primary.opacity(0.04) } // subtle modern hover (glass-like)
        return Color.clear
    }

    /// 분석 전(Plaud 요약 없음) → 빨강 · 분석됨+안읽음 → 초록 · 읽음 → 회색.
    static let pendingRed = Color(red: 0.91, green: 0.43, blue: 0.41)
    static let unreadGreen = Color(red: 0.29, green: 0.78, blue: 0.47)

    /// State dot: gold star = starred; otherwise the pipeline/review color
    /// from `dotColor` (red = transferred-only, green = analyzed-unread,
    /// gray = read). Clicking the slot toggles the star.
    @ViewBuilder
    private var stateDot: some View {
        Group {
            if file.starred {
                Image(systemName: "star.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Self.starGold)
                    .help("즐겨찾기")
            } else {
                Circle()
                    .fill(dotColor)
                    .frame(width: dotSize, height: dotSize)
                    .help(dotHelp)
            }
        }
        .frame(width: 11, height: 11)
        .contentShape(Rectangle())
        .onTapGesture { onToggleStar() }
    }

    /// Pipeline + review state folded into the dot color (replaces the loud
    /// "Generated" badge): 녹음→전송→(Plaud)전사→앱 리뷰. "전사됨" = the recording's
    /// detail (incl. transcript) is cached locally — a transcript-without-Plaud-
    /// summary file still counts as analyzed (that was the red-when-cached bug).
    private var dotColor: Color {
        if !file.hasContent { return Self.pendingRed }    // 데이터 미수신
        if file.seenAt == nil { return Self.unreadGreen } // 전사 완료, 안 읽음
        return Color.gray.opacity(0.34)                   // 읽음
    }

    private var dotSize: CGFloat {
        // Seen (done) is intentionally smaller/quieter than the active states.
        (file.hasContent && file.seenAt != nil) ? 5 : 7
    }

    private var dotHelp: String {
        if !file.hasContent { return "데이터 미수신 · 클릭하면 Plaud에서 받아옴" }
        if file.seenAt == nil { return "전사 완료 · 아직 안 읽음" }
        return "읽음 (리뷰 완료)"
    }

    /// ⚡ dual-transcribe stage marker for list rows: gray while in progress,
    /// orange when waiting on speaker confirmation, blue when vault-ready,
    /// green once the final note is in the vault.
    private var dualColor: Color? {
        switch file.dualStatus {
        case nil: return nil
        case "relabel-pending": return .orange
        case "vault-ready": return .blue
        case "vault-sent": return .green
        default: return .secondary
        }
    }

    @ViewBuilder
    private var metaLine: some View {
        if file.durationMs != nil || folderLabel != nil
            || !file.primaryTags.isEmpty
            || dualColor != nil {
            HStack(spacing: 6) {
                if file.durationMs != nil {
                    Text(formatRecordingDurationFull(file.durationMs))
                        .font(Self.metaFont)
                        .foregroundStyle(.secondary)
                }
                if let dualColor {
                    Image(systemName: "bolt.badge.waveform")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(dualColor)
                        .help("최종본: \(file.dualStatus ?? "")")
                }
                if let folderLabel {
                    if file.durationMs != nil { dotSeparator }
                    folderChip(folderLabel)
                }
                ForEach(Array(file.primaryTags.prefix(comfortable ? 3 : 2)), id: \.self) { tag in
                    tagChip(tagLabel(tag))
                }
            }
            .padding(.leading, Self.metaIndent)
            .lineLimit(1)
        }
    }

    /// One-line FTS snippet. The CLI wraps the matched span in « », which we
    /// render as an accent-colored, slightly heavier run; surrounding context
    /// stays secondary. Newlines collapse to spaces so it stays single-line.
    private func snippetLine(_ raw: String) -> some View {
        let flat = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return Text(Self.highlightedSnippet(flat))
            .font(Self.metaFont)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.leading, Self.metaIndent)
    }

    /// Build an AttributedString from a `«…»`-marked snippet: matched spans get
    /// the accent color + medium weight, everything else is secondary. The
    /// markers themselves are stripped.
    private static func highlightedSnippet(_ text: String) -> AttributedString {
        var result = AttributedString()
        var insideMatch = false
        var buffer = ""

        func flush() {
            guard !buffer.isEmpty else { return }
            var run = AttributedString(buffer)
            if insideMatch {
                run.foregroundColor = AppUI.accentPink
                run.font = Self.metaFont.weight(.semibold)
            } else {
                run.foregroundColor = .secondary
            }
            result.append(run)
            buffer = ""
        }

        for ch in text {
            if ch == "«" {
                flush(); insideMatch = true
            } else if ch == "»" {
                flush(); insideMatch = false
            } else {
                buffer.append(ch)
            }
        }
        flush()
        return result
    }

    private var dotSeparator: some View {
        Text("·")
            .font(Self.metaFont)
            .foregroundStyle(.tertiary)
    }

    /// Only surface a usage chip for statuses the user actively set — the
    /// default "Not Used" stays invisible so idle rows aren't noisy.
    private var meaningfulUsage: UsageStatusOption? {
        guard let o = usageOption, o.dbValue != "unused" else { return nil }
        return o
    }

    /// Filled, color-coded usage pill so an applied status is easy to spot.
    private func usageChip(_ o: UsageStatusOption) -> some View {
        HStack(spacing: 3) {
            Image(systemName: o.symbolName)
                .font(.system(size: 11, weight: .semibold))
            Text(o.title)
                .font(Self.metaFont.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(o.color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(o.color.opacity(0.20), in: Capsule())
        .fixedSize(horizontal: true, vertical: false)
        .help(o.title)
    }

    /// Plaud-Web-parity row date+time on one line:
    /// today → "11:58"; this year → "Jun 12, 11:58"; older → "Jun 12 '25".
    private static func formatRowDate(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDate(date, equalTo: Date(), toGranularity: .year) {
            let day = date.formatted(.dateTime.month(.abbreviated).day())
            let time = date.formatted(.dateTime.hour().minute())
            return "\(day), \(time)"
        }
        let day = date.formatted(.dateTime.month(.abbreviated).day())
        let yy = date.formatted(.dateTime.year(.twoDigits))
        return "\(day) '\(yy)"
    }

    private var folderLabel: String? {
        guard let first = file.folderNames.first else { return nil }
        let extraCount = file.folderNames.count - 1
        return extraCount > 0 ? "\(first) +\(extraCount)" : first
    }

    private var folderTint: Color {
        file.folderColor.flatMap { Color(hex: $0) } ?? .secondary
    }

    private var usageOption: UsageStatusOption? {
        UsageStatusOption.resolve(file.usageStatus)
    }

    private func folderChip(_ text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "folder.fill")
                .font(.system(size: 8.5))
            Text(text)
                .font(Self.metaFont)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(folderTint)
        .padding(.horizontal, 5)
        .padding(.vertical, 1.5)
        .background(folderTint.opacity(0.13), in: Capsule())
        .help(file.folderNames.joined(separator: ", "))
    }

    private func tagLabel(_ tag: String) -> String {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("#") ? trimmed : "#\(trimmed)"
    }

    private func tagChip(_ text: String) -> some View {
        Text(text)
            .font(Self.metaFont)
            .lineLimit(1)
            .truncationMode(.tail)
            .foregroundStyle(Color.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(Color.primary.opacity(0.07), in: Capsule())
    }
}

private struct UsageStatusOption: Identifiable {
    let dbValue: String
    let title: String
    let symbolName: String
    let color: Color

    var id: String { dbValue }

    // PKM presentation: idle → prepared → tracking → completed.
    // Tracking includes both vault-linked and used-elsewhere without migration.
    static let all: [UsageStatusOption] = [
        UsageStatusOption(
            dbValue: "unused",
            title: "Not Used",
            symbolName: "circle.dotted",
            color: Color.secondary
        ),
        UsageStatusOption(
            dbValue: "metadata-ready",
            title: UsageStage.prepared.title,
            symbolName: "wand.and.sparkles",
            color: Color(red: 0.36, green: 0.56, blue: 0.95)  // blue — prepared
        ),
        UsageStatusOption(
            dbValue: "vault-linked",
            title: UsageStage.tracking.title,
            symbolName: "link.circle.fill",
            color: Color(red: 0.24, green: 0.74, blue: 0.49)  // green — integrated
        ),
        UsageStatusOption(
            dbValue: "archived",
            title: UsageStage.archived.title,
            symbolName: "archivebox.fill",
            color: Color(red: 0.66, green: 0.55, blue: 0.42)  // bronze — closed
        ),
    ]

    static func resolve(_ raw: String?) -> UsageStatusOption? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        let grouped = UsageStage.resolve(raw)?.dbValue ?? raw
        if let option = all.first(where: { $0.dbValue == grouped }) {
            return option
        }
        return UsageStatusOption(
            dbValue: raw,
            title: raw.replacingOccurrences(of: "-", with: " ").capitalized,
            symbolName: "questionmark.circle",
            color: .secondary
        )
    }
}

private struct UsageStageMenuItems: View {
    @ObservedObject var store: FileStore
    let fileID: String
    let current: String?

    var body: some View {
        ForEach(UsageStage.allCases) { stage in
            Button {
                guard let value = stage.updateValue(current: current) else { return }
                Task { await store.setUsageStatus(fileID, status: value) }
            } label: {
                if UsageStage.resolve(current) == stage {
                    Label(stage.title, systemImage: "checkmark")
                } else {
                    Text(stage.title)
                }
            }
        }
    }
}

private enum AnuPalette {
    static let red = Color(red: 0.953, green: 0.545, blue: 0.659)
    static let teal = Color(red: 0.580, green: 0.886, blue: 0.835)
    static let sky = Color(red: 0.537, green: 0.863, blue: 0.922)
    static let flamingo = Color(red: 0.949, green: 0.804, blue: 0.804)
    static let rosewater = Color(red: 0.961, green: 0.878, blue: 0.863)
    static let peach = Color(red: 0.980, green: 0.702, blue: 0.529)
    static let yellow = Color(red: 0.976, green: 0.886, blue: 0.686)
    static let green = Color(red: 0.651, green: 0.890, blue: 0.631)
    static let lavender = Color(red: 0.706, green: 0.745, blue: 0.996)
    static let mauve = Color(red: 0.796, green: 0.651, blue: 0.969)

    static let speakerColors: [Color] = [
        sky, lavender, peach, flamingo, yellow, mauve, green, red,
    ]
}

private struct ViewModeSegment: View {
    @Binding var rawValue: String
    let width: CGFloat
    /// Shared across every raw pane — flipping it once applies everywhere,
    /// which is what you want when a wide markdown table is the reason you
    /// reached for the toggle.
    @AppStorage("rawWrapLines") private var wrapLines: Bool = true

    init(rawValue: Binding<String>, width: CGFloat = 142) {
        self._rawValue = rawValue
        self.width = width
    }

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                ForEach(ContentViewMode.allCases) { mode in
                    segmentButton(mode.title, isSelected: rawValue == mode.rawValue) {
                        rawValue = mode.rawValue
                    }
                }
            }
            .padding(3)
            .background(AppUI.subtleFill, in: RoundedRectangle(cornerRadius: AppUI.radius))
            .frame(width: width)

            // Only meaningful in Raw mode — Rendered has its own layout rules.
            if rawValue == ContentViewMode.raw.rawValue {
                Button {
                    wrapLines.toggle()
                } label: {
                    Image(systemName: wrapLines
                          ? "text.alignleft"
                          : "arrow.left.and.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(wrapLines ? .secondary : AnuPalette.teal)
                }
                .buttonStyle(.plain)
                .help(wrapLines
                      ? "줄바꿈 켜짐 — 클릭하면 가로 스크롤 (표·코드용)"
                      : "가로 스크롤 켜짐 — 클릭하면 줄바꿈")
            }
        }
    }

    private func segmentButton(
        _ title: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(AppUI.controlFont)
                .foregroundStyle(isSelected ? .primary : .secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .background(
                    isSelected ? AppUI.selectedFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: AppUI.tightRadius)
                )
        }
        .buttonStyle(.plain)
    }
}

/// Monospaced raw view for transcripts / markdown source.
///
/// Raw mode is for reading structure — long timestamped lines, markdown
/// tables, code fences. Soft-wrapping those at the (narrow) middle-pane width
/// shreds the alignment that makes them readable, so lines keep their real
/// length and the pane scrolls sideways instead. `wrap` flips back to the old
/// behavior for prose-heavy transcripts.
private struct RawTextView: View {
    /// Bound to the shared `rawWrapLines` preference the Raw/Rendered
    /// control toggles. Wrapping is the default because most raw content
    /// here is prose; horizontal scroll is for tables, code, and long
    /// timestamped lines whose alignment matters.
    var wrapLines: Bool = true
    let text: String

    var body: some View {
        if wrapLines {
            Text(text)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ScrollView(.horizontal, showsIndicators: true) {
                Text(text)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.trailing, 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Consistent centered placeholder for loading / empty states, matching the
/// no-selection `ContentUnavailableView` style: a centered message with
/// padding and a subtle background, optionally fronted by a spinner.
private struct CenteredStateView: View {
    let message: String
    var loading: Bool = false
    var systemImage: String? = nil
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: AppUI.spacingS) {
            if loading {
                ProgressView().controlSize(.small)
            } else if let systemImage {
                Image(systemName: systemImage)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(tint)
            }
            Text(message)
                .font(AppUI.bodyFont)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(AppUI.spacingL)
        .frame(maxWidth: .infinity)
        .background(AppUI.subtleFill, in: RoundedRectangle(cornerRadius: AppUI.radius))
        .padding(.vertical, AppUI.spacingM)
    }
}

private struct MarkdownDocumentView: View {
    let text: String

    @State private var document: MarkdownDocument?

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 7) {
            if let document, document.source == text {
                ForEach(document.blocks) { block in
                    blockView(block.kind)
                }
            } else if !text.isEmpty {
                ProgressView().controlSize(.small)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: text) {
            let source = text
            let parsed = await Task.detached(priority: .userInitiated) {
                MarkdownDocument(text: source)
            }.value
            guard !Task.isCancelled else { return }
            document = parsed
        }
    }

    @ViewBuilder
    private func blockView(_ kind: MarkdownDocument.Kind) -> some View {
        switch kind {
        case .heading(let level, let body):
            Text(body)
                .font(headingFont(level))
                .foregroundStyle(headingColor(level))
                .padding(.top, level <= 2 ? 8 : 4)
                .padding(.bottom, level == 2 ? 4 : 0)
            if level == 2 {
                Rectangle()
                    .fill(AnuPalette.teal.opacity(0.3))
                    .frame(height: 1)
                    .padding(.bottom, 4)
            }
        case .bullet(let body):
            HStack(alignment: .top, spacing: 8) {
                Text("•")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(AnuPalette.teal)
                Text(body)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .quote(let body):
            HStack(alignment: .top, spacing: 8) {
                Rectangle()
                    .fill(AnuPalette.rosewater.opacity(0.65))
                    .frame(width: 3)
                Text(body)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 2)
        case .paragraph(let body):
            Text(body)
                .font(.body)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        case .code(let body):
            Text(body)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(AnuPalette.rosewater)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(NSColor.controlBackgroundColor).opacity(0.75),
                            in: RoundedRectangle(cornerRadius: AppUI.tightRadius))
        case .rule:
            Divider()
                .padding(.vertical, 6)
        case .blank:
            Spacer().frame(height: 4)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title2.weight(.bold)
        case 2: return .title3.weight(.bold)
        case 3: return .headline.weight(.semibold)
        case 4: return .subheadline.weight(.semibold)
        default: return .body.weight(.semibold)
        }
    }

    private func headingColor(_ level: Int) -> Color {
        // Headings are large surfaces — keep them neutral and let the type
        // scale carry the hierarchy; pastel accents stay on small details
        // (bullets, the H2 underline, quote bars).
        switch level {
        case 1, 2, 3: return .primary
        default: return .secondary
        }
    }

}

private struct TranscriptBubbleList: View {
    let text: String
    /// Lowercased `is_self` speaker names, resolved once by `FileStore`.
    /// Previously each bubble ran its own `SELECT … FROM speakers` during
    /// layout — ~1,400 locked SQLite reads per render on a long recording.
    var selfNames: [String] = []

    private struct Message: Identifiable {
        let id: Int
        let timestamp: String
        let speaker: String
        var body: String
        /// Resolved at parse time so the render path stays pure layout.
        let isSelf: Bool
        let color: Color
    }

    /// Parsing 166KB of transcript is done once per distinct `text` and
    /// cached, because SwiftUI re-evaluates `body` on every ancestor publish
    /// (hover, sync tick, search keystroke) and the old code re-split and
    /// re-parsed the whole string each time.
    private var messages: [Message] {
        Self.cache.messages(for: text, selfNames: selfNames)
    }

    var body: some View {
        // Lazy: only the bubbles near the viewport get built and laid out.
        // A plain VStack materialized all ~1,400 of them up front, which is
        // what made opening a long recording feel like a stall.
        LazyVStack(alignment: .leading, spacing: 9) {
            ForEach(messages) { message in
                bubble(message)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Single-entry memo — the detail pane shows one transcript at a time, so
    /// a one-slot cache keyed by (text identity, self-names) hits ~100%.
    private final class MessageCache: @unchecked Sendable {
        private let lock = NSLock()
        private var key: (text: String, names: [String])?
        private var value: [Message] = []

        func messages(for text: String, selfNames: [String]) -> [Message] {
            lock.lock(); defer { lock.unlock() }
            if let key, key.text == text, key.names == selfNames { return value }
            let parsed = TranscriptBubbleList.parse(text, selfNames: selfNames)
            key = (text, selfNames)
            value = parsed
            return parsed
        }
    }

    private static let cache = MessageCache()

    private func bubble(_ message: Message) -> some View {
        let selfSpeaker = message.isSelf
        let color = message.color
        return HStack(alignment: .bottom) {
            if selfSpeaker { Spacer(minLength: 44) }
            VStack(alignment: selfSpeaker ? .trailing : .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if !selfSpeaker {
                        Circle()
                            .fill(color)
                            .frame(width: 7, height: 7)
                    }
                    Text(displayName(message.speaker, isSelf: selfSpeaker))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(color)
                    Text(message.timestamp)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Text(message.body)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        color.opacity(selfSpeaker ? 0.22 : 0.18),
                        in: RoundedRectangle(cornerRadius: 16)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(color.opacity(0.38), lineWidth: 1)
                    )
            }
            .frame(maxWidth: 620, alignment: selfSpeaker ? .trailing : .leading)
            if !selfSpeaker { Spacer(minLength: 44) }
        }
        .frame(maxWidth: .infinity)
    }

    /// Parse the flat `[mm:ss] speaker: body` transcript into bubbles,
    /// resolving self-flag and color per *distinct speaker* (memoized in
    /// `styles`) rather than per line.
    private static func parse(_ text: String, selfNames: [String]) -> [Message] {
        var out: [Message] = []
        var styles: [String: (isSelf: Bool, color: Color)] = [:]

        // Palette slots already taken by a speaker in THIS transcript, so two
        // people in the same conversation never share a color.
        var usedSlots = Set<Int>()

        func style(_ speaker: String) -> (isSelf: Bool, color: Color) {
            if let cached = styles[speaker] { return cached }
            let isSelf = isSelfSpeaker(speaker, selfNames: selfNames)
            let color: Color
            if isSelf {
                color = AnuPalette.teal
            } else {
                let slot = claimSlot(for: speaker, used: &usedSlots)
                color = AnuPalette.speakerColors[slot]
            }
            let resolved = (isSelf, color)
            styles[speaker] = resolved
            return resolved
        }

        func append(timestamp: String, speaker: String, body: String) {
            let s = style(speaker)
            out.append(Message(id: out.count, timestamp: timestamp, speaker: speaker,
                               body: body, isSelf: s.isSelf, color: s.color))
        }

        for line in text.components(separatedBy: .newlines) {
            guard !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            if let parsed = parseLine(line) {
                if var last = out.last,
                   last.speaker == parsed.speaker,
                   last.timestamp == parsed.timestamp {
                    last.body += "\n" + parsed.body
                    out[out.count - 1] = last
                } else {
                    append(timestamp: parsed.timestamp,
                           speaker: parsed.speaker,
                           body: parsed.body)
                }
            } else if var last = out.last {
                last.body += "\n" + line
                out[out.count - 1] = last
            } else {
                append(timestamp: "", speaker: "Unknown", body: line)
            }
        }
        return out
    }

    private static func parseLine(_ line: String)
        -> (timestamp: String, speaker: String, body: String)? {
        guard line.first == "[",
              let close = line.firstIndex(of: "]") else { return nil }
        let timestamp = String(line[line.index(after: line.startIndex)..<close])
        let rest = line[line.index(after: close)...]
            .trimmingCharacters(in: .whitespaces)
        guard let colon = rest.firstIndex(of: ":") else {
            return (timestamp, "Unknown", rest)
        }
        let speaker = String(rest[..<colon])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let body = String(rest[rest.index(after: colon)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (timestamp, speaker.isEmpty ? "Unknown" : speaker, body)
    }

    private func displayName(_ speaker: String, isSelf: Bool) -> String {
        if isSelf { return speaker.isEmpty ? "Me" : "Me · \(speaker)" }
        return speaker.isEmpty ? "Unknown" : speaker
    }

    /// No configured self-speaker → no self-styling. Match the transcript's
    /// speaker label against any saved self speaker (case-insensitive,
    /// substring either direction to tolerate "Me · Name" style labels).
    /// `selfNames` arrives already trimmed + lowercased from `FileStore`.
    private static func isSelfSpeaker(_ speaker: String, selfNames: [String]) -> Bool {
        let lower = speaker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return selfNames.contains { name in
            lower == name || lower.contains(name) || name.contains(lower)
        }
    }

    /// Pick a palette slot for `speaker`: their stable preferred slot when it
    /// is free, otherwise the next free one.
    ///
    /// Stability matters (the same person keeps their color across
    /// recordings), but *distinctness within one conversation* matters more —
    /// the whole point of the color is telling two speakers apart on screen.
    /// Probing gives both: collisions only shift the later arrival.
    private static func claimSlot(for speaker: String, used: inout Set<Int>) -> Int {
        let count = AnuPalette.speakerColors.count
        let preferred = stableHash(speaker) % count
        if used.count >= count {
            // More speakers than colors — reuse is unavoidable; stay stable.
            return preferred
        }
        var slot = preferred
        while used.contains(slot) { slot = (slot + 1) % count }
        used.insert(slot)
        return slot
    }

    /// FNV-1a over the UTF-8 bytes.
    ///
    /// The previous hash summed code points, which collides constantly for
    /// Korean names: 전창대 and 안창현 both summed to a multiple-of-8 offset
    /// and landed on the same slot, so every non-self speaker looked alike.
    /// FNV-1a mixes each byte into the whole word, so single-character
    /// differences move the result.
    private static func stableHash(_ text: String) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x1000_0000_01b3
        }
        return Int(hash % UInt64(Int.max))
    }
}

// MARK: - Detail

private enum SourceTab: String, CaseIterable, Identifiable {
    case plaud = "Plaud"
    case cmds = "CMDS"
    case final = "Final"
    var id: String { rawValue }
}

/// Derived pipeline stage for the Progress tile. Stage = highest reached:
/// Integrated (any integrated .md on disk) > Transcribed (cmds_transcripts
/// row) > Cached (file_content row) > New. Computed for the *selected* file
/// only — one directory scan + one EXISTS query — never per list row.
enum PipelineStage {
    case integrated, transcribed, cached, new

    /// Called from `FileStore.loadContent` on a background task — it touches
    /// the filesystem (`data/integrated/<id>/`) and SQLite, neither of which
    /// belongs in a view body.
    static func derive(fileID: String, hasContent: Bool) -> PipelineStage {
        if Database.shared.integratedAnyExists(fileID: fileID) { return .integrated }
        if Database.shared.cmdsTranscriptExists(for: fileID) { return .transcribed }
        if hasContent { return .cached }
        return .new
    }

    var title: String {
        switch self {
        case .integrated: return "Integrated"
        case .transcribed: return "Transcribed"
        case .cached: return "Cached"
        case .new: return "New"
        }
    }

    var symbolName: String {
        switch self {
        case .integrated: return "checkmark.seal"
        case .transcribed: return "waveform"
        case .cached: return "internaldrive"
        case .new: return "circle.dashed"
        }
    }

    var color: Color {
        switch self {
        case .integrated: return AnuPalette.green
        case .transcribed: return AnuPalette.teal
        case .cached: return AnuPalette.sky
        case .new: return Color.secondary
        }
    }
}

private struct DetailView: View {
    @ObservedObject var store: FileStore
    @State private var player: AVPlayer?
    @State private var showingPassages = false
    /// KVO handle on the current player item's `status`. Held so we can surface
    /// a friendly error when streaming fails (e.g. an expired signed URL).
    @State private var statusObserver: NSKeyValueObservation?
    @State private var sourceTab: SourceTab = .plaud
    @AppStorage("showRightWorkSidebar") private var showRightWorkSidebar: Bool = true
    /// Default 350pt follows the Sep 6 reference. New preferences retain
    /// deliberate divider drags without preserving the previous cramped layout.
    @AppStorage(WorkspaceLayout.workKey) private var workSidebarWidth: Double = Double(WorkspaceLayout.workDefault)
    /// Inline title editing (detail header). Click the title (or the hover
    /// pencil) to edit; Enter commits, Esc/blur cancels.
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @State private var speakerSheetFileID: String?
    @FocusState private var titleFieldFocused: Bool

    var body: some View {
        if let file = store.selectedFile {
            Group {
                if showRightWorkSidebar {
                    HSplitView {
                        mainContent(file: file)
                            .frame(minWidth: WorkspaceLayout.detailMinimum)
                            .frame(
                                maxWidth: .infinity,
                                maxHeight: .infinity,
                                alignment: .topLeading
                            )

                        AIInspectorPanel(store: store, showSpeakers: {
                            speakerSheetFileID = file.id
                        }, collapse: {
                            showRightWorkSidebar = false
                        })
                        .frame(
                            minWidth: WorkspaceLayout.workRange.lowerBound,
                            idealWidth: WorkspaceLayout.clamped(CGFloat(workSidebarWidth),
                                                               to: WorkspaceLayout.workRange,
                                                               fallback: WorkspaceLayout.workDefault),
                            maxWidth: WorkspaceLayout.workRange.upperBound
                        )
                        .background(WorkspaceSplitWidths(role: .work))
                    }
                } else {
                    mainContent(file: file)
                        .frame(
                            maxWidth: .infinity,
                            maxHeight: .infinity,
                            alignment: .topLeading
                        )
                }
            }
            .toolbar { toolbar(file: file) }
            .sheet(isPresented: Binding(
                get: { speakerSheetFileID != nil },
                set: { if !$0 { speakerSheetFileID = nil } }
            )) {
                if let fid = speakerSheetFileID, let dual = store.dualState,
                   dual.fileID == fid {
                    DualSpeakerSheet(store: store, fileID: fid, proposal: dual.proposal) {
                        speakerSheetFileID = nil
                    }
                }
            }
            .onChange(of: store.dualState?.status) { previous, status in
                guard store.dualState?.fileID == file.id else { return }
                if status == "relabel-pending" {
                    speakerSheetFileID = file.id
                } else if status == "vault-ready", previous == "integrating" {
                    sourceTab = .final
                }
            }
            .onChange(of: store.selectedID) { _, _ in
                statusObserver = nil
                showingPassages = false
                player?.pause()
                player = nil
                store.audioURL = nil
                editingTitle = false
                speakerSheetFileID = nil
            }
            .onChange(of: store.audioURL) { _, url in
                statusObserver = nil
                guard let url else { player = nil; return }
                let item = AVPlayerItem(url: url)
                statusObserver = item.observe(\.status) { item, _ in
                    if item.status == .failed {
                        Task { @MainActor in
                            store.lastCommandError =
                                "Could not stream audio (link may have expired — click Reload)."
                        }
                    }
                }
                let newPlayer = AVPlayer(playerItem: item)
                player = newPlayer
                newPlayer.play()
            }
        } else {
            // Nicer empty state for the detail pane – matches the modern dark/glass aesthetic
            VStack(spacing: 16) {
                Image(systemName: "waveform")
                    .font(.system(size: 48, weight: .light))
                    .foregroundStyle(.secondary)
                    .symbolRenderingMode(.hierarchical)

                VStack(spacing: 6) {
                    Text("No file selected")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text("Pick a recording from the list to see details,\ntranscripts, and AI summaries.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: 320)
            .padding(40)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(NSColor.controlBackgroundColor).opacity(0.6))
            )
        }
    }

    private func mainContent(file: PlaudFileVM) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            header(file: file)
            audioBar(file: file)
            sourceSwitcher
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            Divider()

            switch sourceTab {
            case .plaud: PlaudPanel(store: store)
            case .cmds: CmdsPanel(store: store)
            case .final: FinalPanel(store: store)
            }
        }
    }

    private var sourceSwitcher: some View {
        HStack(spacing: 8) {
            Text("Source")
                .font(AppUI.sectionFont)
                .foregroundStyle(.secondary)
            HStack(spacing: 2) {
                ForEach(SourceTab.allCases) { source in
                    Button {
                        sourceTab = source
                    } label: {
                        Text(source.rawValue)
                            .font(AppUI.controlFont)
                            .foregroundStyle(sourceTab == source ? .primary : .secondary)
                            .frame(width: 78)
                            .padding(.vertical, 6)
                            .background(
                                sourceTab == source
                                    ? AppUI.selectedFill
                                    : Color.clear,
                                in: RoundedRectangle(cornerRadius: AppUI.tightRadius)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(4)
            // Liquid Glass segmented for 2026
            .background(
                RoundedRectangle(cornerRadius: AppUI.glassRadius)
                    .fill(.regularMaterial)
            )
            // Liquid Glass style via material + stroke (glassEffect for macOS 26+)
            .background(
                RoundedRectangle(cornerRadius: AppUI.glassRadius)
                    .fill(.regularMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AppUI.glassRadius)
                    .stroke(AppUI.glassStroke, lineWidth: 0.5)
            )
            Spacer(minLength: 0)
        }
    }

    private func header(file: PlaudFileVM) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                if editingTitle {
                    TextField("Recording title", text: $titleDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 18, weight: .semibold))
                        .focused($titleFieldFocused)
                        .onSubmit { commitTitleEdit(file: file) }
                        .onExitCommand { cancelTitleEdit() }
                        .onChange(of: titleFieldFocused) { _, focused in
                            if !focused && editingTitle { cancelTitleEdit() }
                        }
                        .onAppear { titleFieldFocused = true }
                } else {
                    Text(file.filename ?? store.content?.title ?? "(untitled)")
                        .font(.system(size: 18, weight: .semibold))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onTapGesture { beginTitleEdit(file: file) }
                        .help("클릭하여 이름 변경: \(file.filename ?? "")")
                    Button { beginTitleEdit(file: file) } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("녹음 이름 변경")
                }
                Button { showRightWorkSidebar.toggle() } label: {
                    Image(systemName: "sidebar.trailing")
                }
                .buttonStyle(.plain)
                .help(showRightWorkSidebar ? "정보·작업 사이드바 숨기기" : "정보·작업 사이드바 열기")
                .accessibilityLabel("정보·작업 사이드바 전환")
            }
            HStack(spacing: 8) {
                if let date = file.createdAt {
                    Text(Self.shortDate(date))
                }
                Text(formatRecordingDurationFull(file.durationMs))
            }
            .font(AppUI.metaFont)
            .foregroundStyle(.secondary)
        }
        .padding(12)
    }

    private static func shortDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    // MARK: Inline title editing

    private func beginTitleEdit(file: PlaudFileVM) {
        titleDraft = file.filename ?? store.content?.title ?? ""
        editingTitle = true
    }

    private func commitTitleEdit(file: PlaudFileVM) {
        guard editingTitle else { return }
        editingTitle = false
        let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = file.filename ?? store.content?.title ?? ""
        guard !trimmed.isEmpty, trimmed != current else { return }
        // Optimistic local rename + background `plaud rename`.
        store.renameFile(file.id, to: trimmed)
    }

    private func cancelTitleEdit() {
        editingTitle = false
    }

    @ViewBuilder
    private func audioBar(file: PlaudFileVM) -> some View {
        HStack(spacing: 8) {
            Button {
                Task { await store.loadAudioURL(file.id) }
            } label: {
                Label(player == nil ? "Load audio" : "Reload",
                      systemImage: "waveform.circle")
            }
            if store.contentSearchScope, let hit = store.contentMatches[file.id],
               store.contentSearchQuery == store.search.trimmingCharacters(in: .whitespacesAndNewlines),
               let content = store.content {
                Button { showingPassages = true } label: {
                    Label("발화 찾기", systemImage: "text.magnifyingglass")
                }
                .help("검색어가 나온 Plaud 원문과 앞뒤 발화 확인 · 인용 복사")
                .popover(isPresented: $showingPassages) {
                    PassageBrowser(lines: content.utterances, query: store.contentSearchQuery,
                                   expanded: store.searchExpansions, hit: hit,
                                   fileID: file.id, title: file.filename ?? content.title ?? file.id,
                                   player: player, copy: store.copyToClipboard)
                        .id(file.id + store.contentSearchQuery)
                }
            }
            if let player {
                AudioPlayerView(player: player)
                    .frame(height: 50)
                    .frame(maxWidth: .infinity)
            } else {
                Text("Audio not loaded — click to stream from Plaud.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .font(AppUI.bodyFont)
    }

    @ToolbarContentBuilder
    private func toolbar(file: PlaudFileVM) -> some ToolbarContent {
        ToolbarItem {
            VaultSendMenu(store: store, fileID: file.id, compact: true)
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help("Send to Obsidian vault")
        }
        ToolbarItem {
            Menu {
                Button("Export audio") { Task { await store.download(file.id) } }
                Button("Export transcript") {
                    Task { await store.exportContent(file.id, kind: "transcript") }
                }
                Button("Export notes") {
                    Task { await store.exportContent(file.id, kind: "notes") }
                }
                Button("Export outline") {
                    Task { await store.exportContent(file.id, kind: "outline") }
                }
            } label: {
                ToolbarIconLabel(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .help("More")
        }
    }
}

/// Speaker real-name confirmation — the dual pipeline's one required human
/// checkpoint. Shows the LLM proposal (name + confidence + evidence) with
/// editable fields; Apply resumes the pipeline with the confirmed map.
private struct DualSpeakerSheet: View {
    @ObservedObject var store: FileStore
    let fileID: String
    let proposal: [SpeakerProposalVM]
    let onDone: () -> Void

    @State private var names: [String: String] = [:]
    @State private var hints = SpeakerHintsVM()

    var body: some View {
        VStack(alignment: .leading, spacing: AppUI.spacingM) {
            HStack(spacing: 8) {
                Image(systemName: "person.wave.2")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(AppUI.accentPink)
                VStack(alignment: .leading, spacing: 2) {
                    Text("화자 실명 확인")
                        .font(.title3.weight(.semibold))
                    Text("제안된 이름을 수정하거나 비워두세요 (빈 칸은 speaker 번호 유지). 확정한 이름은 다음 녹음의 제안 정확도를 높입니다.")
                        .font(AppUI.metaFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                ForEach(proposal) { p in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: AppUI.spacingS) {
                            Text(p.speaker)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 92, alignment: .leading)
                            IMETextField("이름", text: binding(for: p))
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 150)
                            if let match = hints.plaudMatches[p.speaker] {
                                Label(
                                    "Plaud: \(match.name) · \(Int(match.share * 100))%",
                                    systemImage: "arrow.triangle.merge"
                                )
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(match.share >= 0.7 ? Color.green : .orange)
                            } else if p.confidence > 0, !p.name.isEmpty {
                                Text("\(Int(p.confidence * 100))%")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(p.confidence >= 0.7 ? Color.green : .orange)
                            }
                            Spacer(minLength: 0)
                        }
                        // What this speaker actually said — the hint that lets
                        // the user decide when no name could be suggested.
                        ForEach(hints.samples[p.speaker] ?? [], id: \.self) { sample in
                            HStack(alignment: .top, spacing: 6) {
                                Text(sample.timestamp)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 92, alignment: .trailing)
                                Text(sample.text)
                                    .font(AppUI.metaFont)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                            }
                        }
                        if (hints.samples[p.speaker] ?? []).isEmpty, !p.evidence.isEmpty {
                            Text(p.evidence)
                                .font(AppUI.metaFont)
                                .foregroundStyle(.tertiary)
                                .padding(.leading, 98)
                        }
                    }
                }
            }

            HStack {
                Button("Cancel") { onDone() }
                Spacer()
                Button {
                    IMETextField.finishEditing()
                    let map = names.filter {
                        !$0.value.trimmingCharacters(in: .whitespaces).isEmpty
                    }
                    onDone()
                    Task { await store.runDual(fileID, speakerMap: map) }
                } label: {
                    Label("Apply & Continue", systemImage: "bolt.badge.waveform")
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.dualRunningIDs.contains(fileID))
            }
        }
        .padding(20)
        .frame(width: 620)
        .task {
            let fid = fileID
            let loaded = await Task.detached(priority: .userInitiated) {
                Database.shared.speakerHints(for: fid)
            }.value
            guard !Task.isCancelled else { return }
            hints = loaded
            // Prefill from the timeline match when the model suggested nothing,
            // so a provider outage no longer means typing every name by hand.
            for p in proposal where (names[p.speaker] ?? "").isEmpty {
                if let match = loaded.plaudMatches[p.speaker] {
                    names[p.speaker] = match.name
                }
            }
        }
        .onAppear {
            for p in proposal where names[p.speaker] == nil {
                names[p.speaker] = p.name
            }
        }
    }

    private func binding(for p: SpeakerProposalVM) -> Binding<String> {
        Binding(
            get: { names[p.speaker] ?? p.name },
            set: { names[p.speaker] = $0 }
        )
    }
}

private struct RecordingInfoPanel: View {
    @ObservedObject var store: FileStore
    let file: PlaudFileVM
    let showSpeakers: () -> Void
    @State private var newTag = ""

    private var metadata: NoteMetadataVM? {
        guard store.noteMetadata?.fileID == file.id else { return nil }
        return store.noteMetadata
    }
    private var tags: [NoteTagVM] { metadata?.tags ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("사용 단계·폴더").font(.headline)
                Menu {
                    UsageStageMenuItems(store: store, fileID: file.id,
                                        current: metadata?.usageStatus ?? file.usageStatus)
                } label: {
                    let option = UsageStatusOption.resolve(metadata?.usageStatus ?? file.usageStatus)
                        ?? UsageStatusOption.all[0]
                    Label(option.title, systemImage: option.symbolName)
                        .foregroundStyle(option.color)
                }
                .menuStyle(.borderlessButton)
                folderMenu
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("태그").font(.headline)
                ForEach(tags) { tag in tagChip(tag) }
                HStack {
                    TextField("태그 추가", text: $newTag)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addTag() }
                    Button { addTag() } label: { Image(systemName: "plus.circle.fill") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("태그 추가")
                        .disabled(newTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !tagSuggestions.isEmpty {
                    Menu("기존 태그 선택") {
                        ForEach(tagSuggestions, id: \.self) { suggestion in
                            Button("#\(suggestion)") {
                                newTag = ""
                                Task { await store.addTag(suggestion, to: file.id) }
                            }
                        }
                    }
                    .menuStyle(.borderlessButton)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("녹음 정보").font(.headline)
                infoRow("녹음 일시", formatRecordingStartLong(file.createdAt) ?? "—")
                infoRow("길이", formatRecordingDurationFull(file.durationMs))
                infoRow("처리 단계", store.selectedStage.title)
                if let type = metadata?.noteType { infoRow("유형", type) }
                if let description = metadata?.description, !description.isEmpty {
                    Text(description).font(AppUI.metaFont).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let path = metadata?.finalNotePath, !path.isEmpty {
                    Button("생성한 볼트 노트 열기") { store.openPath(path) }
                }
                if let failure = metadata?.autoMetaFailure {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Label(failure.line, systemImage: "exclamationmark.triangle.fill")
                            .font(AppUI.metaFont)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(failure.reason)
                        Spacer(minLength: 4)
                        Button("다시 시도") {
                            Task { await store.generateMetadata(file.id) }
                        }
                        .controlSize(.small)
                        .disabled(store.metadataGeneratingIDs.contains(file.id))
                    }
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("최종본·재사용").font(.headline)
                dualReuseRow
            }
            Divider()
            DisclosureGroup("상세 정보") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(file.id).font(.caption).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if let keywords = store.content?.keywords {
                        ForEach(keywords, id: \.self) { keyword in
                            Button(keyword) { store.search = keyword }
                                .buttonStyle(.link)
                        }
                    }
                    Button("Plaud 원본 열기") { store.openInPlaudWeb(file.id) }
                    Button("전사·요약 새로 받기") {
                        Task { await store.refetchDetail(file.id) }
                    }
                }
                .padding(.top, 8)
            }
        }
        .font(AppUI.controlFont)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: file.id) { _, _ in newTag = "" }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(AppUI.metaFont).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Name of the file's single assigned folder, preferring the live folder
    /// sync over the (lagging) note_metadata copy.
    private var currentFolderName: String {
        if let name = file.folderNames.first, !name.isEmpty { return name }
        if let name = metadata?.folderName, !name.isEmpty { return name }
        return "Unfiled"
    }

    private var folderMenu: some View {
        Menu {
            FolderRadioMenuItems(store: store, fileID: file.id)
        } label: {
            Label(currentFolderName, systemImage: "folder")
                .font(AppUI.metaFont)
                .lineLimit(2)
        }
        .menuStyle(.borderlessButton)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(.secondary)
        .help("Assign Plaud folder (one folder per file)")
    }

    /// Up to 5 existing tags matching the current input (case-insensitive
    /// substring), excluding tags already attached to this file.
    private var tagSuggestions: [String] {
        let needle = newTag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard needle.count >= 1 else { return [] }
        let attached = Set(tags.map { $0.tag.lowercased() })
        return store.tagCounts
            .map { $0.tag }
            .filter { tag in
                let lower = tag.lowercased()
                return lower.contains(needle) && lower != needle && !attached.contains(lower)
            }
            .prefix(5)
            .map { $0 }
    }

    private func addTag() {
        let tag = newTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { return }
        newTag = ""
        Task { await store.addTag(tag, to: file.id) }
    }

    // MARK: Dual pipeline + reuse marks row

    private var dualForFile: DualStateVM? {
        guard store.dualState?.fileID == file.id else { return nil }
        return store.dualState
    }

    private var isDualRunning: Bool { store.dualRunningIDs.contains(file.id) }

    private static let reuseChannels = [
        "newsletter", "lecture", "shorts", "sns", "consulting", "research",
    ]

    private var dualReuseRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            dualControl
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), alignment: .leading)],
                      alignment: .leading, spacing: 6) {
                ForEach(Self.reuseChannels, id: \.self) { channel in reuseChip(channel) }
            }
        }
    }

    @ViewBuilder
    private var dualControl: some View {
        if isDualRunning {
            HStack(spacing: 5) {
                ProgressView().controlSize(.small)
                Text(dualForFile.map { Self.dualStageLabel($0.status) } ?? "최종본…")
                    .font(AppUI.metaFont)
                    .foregroundStyle(.secondary)
            }
        } else if let dual = dualForFile {
            VStack(alignment: .leading, spacing: 5) {
                dualBadge(dual)
                switch dual.status {
                case "relabel-pending":
                    Button("Confirm Speakers…", action: showSpeakers)
                        .font(AppUI.metaFont)
                        .buttonStyle(.link)
                case "vault-ready":
                    Button("Send to Vault") {
                        Task { await store.dualSend(file.id) }
                    }
                    .font(AppUI.metaFont)
                    .buttonStyle(.link)
                case "vault-sent":
                    if let path = dual.vaultPath, !path.isEmpty {
                        Button {
                            store.openPath(path)
                        } label: {
                            Image(systemName: "arrow.up.forward.app")
                                .font(.system(size: 11))
                        }
                        .buttonStyle(.plain)
                        .help("Open the vault transcript note")
                    }
                default:
                    // marked / parked-with-error: resume from where it stopped.
                    Button {
                        Task { await store.runDual(file.id) }
                    } label: {
                        Image(systemName: "play.circle")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .help("Resume the dual pipeline")
                }
            }
            .contextMenu {
                Button("Re-run stage") { Task { await store.runDual(file.id) } }
                Button("Remove from pipeline") { Task { await store.dualUnmark(file.id) } }
            }
        } else {
            // Never run: an unmistakable call-to-action pill (vs the colored
            // stage badge shown once the pipeline has state).
            Button {
                Task { await store.runDual(file.id) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "bolt.badge.waveform")
                        .font(.system(size: 10, weight: .semibold))
                    Text("최종본 만들기")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .overlay(Capsule().stroke(AppUI.accentPink.opacity(0.55), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppUI.accentPink)
            .help("ElevenLabs로 전사하고 Plaud 전사와 비교해 최종본(전사·요약)을 만듭니다. 화자 이름은 최종본 탭에서 한 번에 정합니다.")
        }
    }

    private func dualBadge(_ dual: DualStateVM) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "bolt.badge.waveform")
                .font(.system(size: 10, weight: .semibold))
            Text(Self.dualStageLabel(dual.status))
                .font(.system(size: 10.5, weight: .semibold))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Self.dualStageColor(dual.status, hasError: dual.error != nil).opacity(0.16),
                    in: Capsule())
        .foregroundStyle(Self.dualStageColor(dual.status, hasError: dual.error != nil))
        .help(dual.error ?? Self.dualStageLabel(dual.status))
    }

    private static func dualStageLabel(_ status: String) -> String {
        switch status {
        case "marked": return "최종본: 대기"
        case "transcribing": return "Transcribing…"
        case "relabel-pending": return "Speakers?"
        case "integrating": return "Integrating…"
        case "vault-ready": return "Vault Ready"
        case "vault-sent": return "In Vault"
        default: return status
        }
    }

    private static func dualStageColor(_ status: String, hasError: Bool) -> Color {
        if hasError { return .red }
        switch status {
        case "relabel-pending": return .orange
        case "vault-ready": return .blue
        case "vault-sent": return .green
        default: return .secondary
        }
    }

    /// Reuse chips: tap cycles none → flagged → drafted → published → none.
    private func reuseChip(_ channel: String) -> some View {
        let mark = store.reuseMarks.first { $0.channel == channel }
        let color: Color = switch mark?.status {
        case "flagged": .orange
        case "drafted": .blue
        case "published": .green
        default: .secondary
        }
        return Button {
            Task { await store.cycleReuse(file.id, channel: channel) }
        } label: {
            Text(channel)
                .font(.system(size: 10.5, weight: mark == nil ? .regular : .semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    (mark == nil ? Color.secondary.opacity(0.08) : color.opacity(0.16)),
                    in: Capsule()
                )
                .foregroundStyle(mark == nil ? Color.secondary : color)
        }
        .buttonStyle(.plain)
        .help(mark.map { "\(channel): \($0.status)\($0.note.map { n in " — \(n)" } ?? "")" }
              ?? "Mark as \(channel) material")
    }

    private func tagChip(_ tag: NoteTagVM) -> some View {
        HStack(spacing: 4) {
            Text("#\(tag.tag)")
                .fixedSize(horizontal: false, vertical: true)
                .font(AppUI.metaFont)
                .foregroundStyle(.primary)
            Button {
                Task { await store.removeTag(tag.tag, from: file.id) }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(AppUI.metaFont)
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Remove tag")
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: AppUI.tightRadius))
    }
}

// MARK: - Plaud Panel

/// Source › Final: the final transcript (Plaud × CMDS compared) + summary.
/// One kind of output whichever button made it — the dual pipeline or an AI
/// slot's 최종본 mode; when several models made one, pick which to read.
/// Speakers are named here in one go, with one-click copy for downstream
/// content work (newsletter, lecture, …).
private struct FinalPanel: View {
    /// Shared with `ViewModeSegment`'s wrap toggle: wrap prose, or let
    /// column-structured raw content scroll sideways.
    @AppStorage("rawWrapLines") private var wrapLines: Bool = true

    @ObservedObject var store: FileStore
    @State private var tab: Tab = .transcript
    /// Every final of this recording, newest first; `chosenLabel` nil = newest.
    @State private var variants: [IntegratedContentVM] = []
    @State private var chosenLabel: String?
    @AppStorage("defaultContentViewMode") private var viewModeRaw: String =
        ContentViewMode.rendered.rawValue

    enum Tab: Hashable { case transcript, summary, review }

    private struct VariantsKey: Equatable {
        let fileID: String?
        let newest: IntegratedContentVM?
        let revision: UInt64
    }

    private var newest: IntegratedContentVM? {
        guard store.integratedContent?.fileID == store.selectedID else { return nil }
        return store.integratedContent
    }

    private var integrated: IntegratedContentVM? {
        if let chosenLabel, let match = variants.first(where: { $0.label == chosenLabel }),
           match.fileID == store.selectedID {
            return match
        }
        return newest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if let integrated {
                ScrollView {
                    content(integrated)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            } else {
                emptyState
            }
        }
        .onChange(of: store.selectedID) { _, _ in
            tab = .transcript; chosenLabel = nil; variants = []
        }
        .onChange(of: hasReview) { _, has in
            if !has && tab == .review { tab = .transcript }
        }
        .task(id: VariantsKey(fileID: store.selectedID, newest: newest,
                              revision: store.contentRevision)) {
            guard let fid = store.selectedID else { return }
            let loaded = await Task.detached(priority: .userInitiated) {
                Database.shared.integratedVariants(for: fid)
            }.value
            guard !Task.isCancelled, fid == store.selectedID else { return }
            variants = loaded
        }
    }

    private var header: some View {
        SourcePanelHeader(
            title: "최종본",
            systemImage: "bolt.badge.waveform",
            help: "Plaud 전사와 CMDS 전사를 비교해 만든 최종 전사·요약"
        ) {
            if variants.count > 1 {
                variantMenu
            } else if let label = integrated?.label {
                PanelDetailText(text: Self.variantName(label))
            }
        } tabs: {
            if integrated != nil {
                PanelTabStrip {
                    PanelTab(title: "Transcript", isSelected: tab == .transcript) { tab = .transcript }
                    PanelTab(title: "Summary", isSelected: tab == .summary) { tab = .summary }
                    if hasReview {
                        PanelTab(title: "Review", isSelected: tab == .review,
                                 help: "이름·명칭, 내용, 화자 귀속, 논리를 점검한 노트") { tab = .review }
                    }
                }
            }
        } trailing: {
            if integrated != nil {
                ViewModeSegment(rawValue: $viewModeRaw)
                copyMenu
            }
        }
    }

    private var hasReview: Bool { !(integrated?.review.isEmpty ?? true) }

    /// Several models made a final for this recording: read any of them.
    private var variantMenu: some View {
        Menu {
            ForEach(Array(variants.enumerated()), id: \.element.label) { index, variant in
                Button {
                    chosenLabel = index == 0 ? nil : variant.label
                } label: {
                    if variant.label == integrated?.label {
                        Label(Self.variantName(variant.label) + (index == 0 ? " · 최신" : ""),
                              systemImage: "checkmark")
                    } else {
                        Text(Self.variantName(variant.label) + (index == 0 ? " · 최신" : ""))
                    }
                }
            }
        } label: {
            Text("\(Self.variantName(integrated?.label ?? "")) (\(variants.count))")
                .font(.system(size: 10.5, design: .monospaced))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("이 녹음의 최종본 \(variants.count)개 — 모델별로 골라 보기")
    }

    /// `claude-fable-5-1__integrated` → `claude-fable-5-1 · integrated`.
    static func variantName(_ label: String) -> String {
        label.replacingOccurrences(of: "__", with: " · ")
    }

    /// Copy for downstream context use: everything as one block, or a part.
    private var copyMenu: some View {
        PanelCopyMenu(help: "최종본을 클립보드로 — 다른 작업의 컨텍스트로 붙여넣기") { copy in
            Button("Copy all") { copy(buildAll()) }
            Divider()
            Button("Copy transcript") { copy(integrated?.transcript ?? "") }
                .disabled(integrated?.transcript.isEmpty ?? true)
            Button("Copy summary") { copy(integrated?.summary ?? "") }
                .disabled(integrated?.summary.isEmpty ?? true)
            if hasReview {
                Button("Copy review") { copy(integrated?.review ?? "") }
            }
        }
    }

    private func buildAll() -> String {
        guard let i = integrated else { return "" }
        let file = store.selectedFile
        return FinalCopy.all(.init(
            title: file?.filename ?? store.content?.title ?? "",
            recordedAt: file?.createdAt,
            durationMs: file?.durationMs,
            summary: i.summary,
            transcript: i.transcript,
            review: i.review
        ))
    }

    @ViewBuilder
    private func content(_ integrated: IntegratedContentVM) -> some View {
        let mode = ContentViewMode(rawValue: viewModeRaw) ?? .rendered
        switch tab {
        case .transcript:
            if integrated.transcript.isEmpty {
                CenteredStateView(message: "최종 전사본 섹션이 비어 있습니다.",
                                  systemImage: "bolt.badge.waveform")
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    SpeakerNamingBar(store: store, fileID: integrated.fileID,
                                     transcript: integrated.transcript)
                    if mode == .raw {
                        RawTextView(wrapLines: wrapLines, text: integrated.transcript)
                    } else {
                        TranscriptBubbleList(text: integrated.transcript,
                                             selfNames: store.selfSpeakerNames)
                    }
                }
            }
        case .summary:
            if integrated.summary.isEmpty {
                CenteredStateView(message: "종합 요약 섹션이 비어 있습니다.",
                                  systemImage: "text.badge.xmark")
            } else if mode == .raw {
                RawTextView(wrapLines: wrapLines, text: integrated.summary)
            } else {
                MarkdownDocumentView(text: integrated.summary)
            }
        case .review:
            if integrated.review.isEmpty {
                CenteredStateView(message: "이 최종본에는 Review가 없습니다.\n최종본을 다시 만들면 이름·내용·화자·논리를 점검한 Review가 함께 나옵니다.",
                                  systemImage: "checkmark.shield")
            } else if mode == .raw {
                RawTextView(wrapLines: wrapLines, text: integrated.review)
            } else {
                MarkdownDocumentView(text: integrated.review)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: AppUI.spacingM) {
            CenteredStateView(
                message: store.dualRunningIDs.contains(store.selectedID ?? "")
                    ? "최종본을 만들고 있습니다. 완료되면 여기에 표시됩니다."
                    : "아직 최종본이 없습니다.\nElevenLabs로 전사한 뒤 Plaud 전사와 비교해 최종본을 만듭니다.\n(AI 작업 탭의 슬롯에서 최종본 모드로 만들어도 같습니다.)",
                loading: store.dualRunningIDs.contains(store.selectedID ?? ""),
                systemImage: "bolt.badge.waveform"
            )
            if let id = store.selectedID {
                Button {
                    Task { await store.runDual(id) }
                } label: {
                    Label("최종본 만들기", systemImage: "bolt.badge.waveform")
                }
                .disabled(store.dualRunningIDs.contains(id))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PlaudPanel: View {
    /// Shared with `ViewModeSegment`'s wrap toggle: wrap prose, or let
    /// column-structured raw content scroll sideways.
    @AppStorage("rawWrapLines") private var wrapLines: Bool = true

    @ObservedObject var store: FileStore
    @State private var tab: Tab = .summary
    @State private var summaryIndex: Int = 0
    @State private var renamingSpeakers: Bool = false
    /// Distinct speakers of the Plaud transcript — worked out once per
    /// transcript, not on every body pass (the transcript can be 150KB+).
    @State private var speakers: [String] = []
    @AppStorage("defaultContentViewMode") private var viewModeRaw: String =
        ContentViewMode.rendered.rawValue

    enum Tab: Hashable { case transcript, summary, outline }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            tabBar
            Divider()
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .onChange(of: store.selectedID) { _, _ in
            tab = .summary; summaryIndex = 0
        }
        .onChange(of: store.content?.summaries.count) { _, _ in
            // Summaries can be appended/replaced after generation; reset the
            // selected tab index so it never points past the new array bounds.
            summaryIndex = 0
        }
        .task(id: store.content?.transcript) {
            let transcript = store.content?.transcript ?? ""
            let found = await Task.detached(priority: .userInitiated) {
                Self.distinctSpeakers(in: transcript)
            }.value
            guard !Task.isCancelled else { return }
            speakers = found
        }
        .sheet(isPresented: $renamingSpeakers) {
            if let fid = store.selectedID {
                PlaudSpeakerRenameSheet(
                    store: store,
                    fileID: fid,
                    speakers: speakers
                ) { renamingSpeakers = false }
            }
        }
    }

    private var tabBar: some View {
        SourcePanelHeader(
            title: "Plaud",
            systemImage: "waveform.badge.mic",
            help: "Plaud 서버의 전사·요약"
        ) {
        } tabs: {
            PanelTabStrip {
                PanelTab(title: "Transcript", isSelected: tab == .transcript) { tab = .transcript }
                ForEach(Array((store.content?.summaries ?? []).enumerated()),
                        id: \.offset) { idx, s in
                    PanelTab(title: s.title,
                             isSelected: tab == .summary && summaryIndex == idx) {
                        tab = .summary; summaryIndex = idx
                    }
                }
                PanelTab(title: "Outline", isSelected: tab == .outline) { tab = .outline }
            }
        } trailing: {
            ViewModeSegment(rawValue: $viewModeRaw)
            copyMenu
        }
    }

    /// Same strip as above the CMDS and 최종본 transcripts; here the rename
    /// goes to the Plaud server, so it opens the Plaud rename sheet.
    @ViewBuilder
    private var speakerStrip: some View {
        if !speakers.isEmpty {
            SpeakerSummaryRow(labels: speakers) {
                SavedSpeakersButton(store: store)
                Button("이름 바꾸기") { renamingSpeakers = true }
                    .buttonStyle(.borderless)
                    .font(AppUI.metaFont)
                    .disabled(store.selectedID == nil)
                    .help("Plaud 서버의 전사에서 화자 이름을 바꿉니다. CMDS 전사·최종본은 그대로입니다.")
            }
        }
    }

    /// Distinct speaker labels in the formatted Plaud transcript
    /// (`[ts] Speaker: content` lines), in first-seen order.
    nonisolated private static func distinctSpeakers(in transcript: String) -> [String] {
        var seen: [String] = []
        for line in transcript.components(separatedBy: .newlines) {
            guard line.first == "[",
                  let close = line.firstIndex(of: "]") else { continue }
            let rest = line[line.index(after: close)...]
                .trimmingCharacters(in: .whitespaces)
            guard let colon = rest.firstIndex(of: ":") else { continue }
            let speaker = String(rest[..<colon])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !speaker.isEmpty, !seen.contains(speaker) {
                seen.append(speaker)
            }
        }
        return seen
    }

    private var copyMenu: some View {
        PanelCopyMenu(help: "Plaud 전사·요약을 클립보드로") { copy in
            Button("Copy all") { copy(buildAll()) }
            Divider()
            Button("Copy transcript") { copy(store.content?.transcript ?? "") }
                .disabled(store.content?.transcript.isEmpty ?? true)
            ForEach(Array((store.content?.summaries ?? []).enumerated()),
                    id: \.offset) { _, s in
                Button("Copy \(s.title)") { copy(s.body) }
            }
            Button("Copy outline") { copy(store.content?.outline ?? "") }
                .disabled(store.content?.outline.isEmpty ?? true)
        }
    }

    private func buildAll() -> String {
        guard let c = store.content else { return "" }
        var parts: [String] = []
        if let t = c.title { parts.append("# \(t)") }
        if !c.keywords.isEmpty {
            parts.append("Keywords: " + c.keywords.joined(separator: ", "))
        }
        for s in c.summaries {
            parts.append("\n## \(s.title)\n\n\(s.body)")
        }
        if !c.outline.isEmpty {
            parts.append("\n## Outline\n\n\(c.outline)")
        }
        if !c.transcript.isEmpty {
            parts.append("\n## Transcript\n\n\(c.transcript)")
        }
        return parts.joined(separator: "\n")
    }

    @ViewBuilder
    private var content: some View {
        let mode = ContentViewMode(rawValue: viewModeRaw) ?? .rendered
        if let plaudContent = store.content {
            switch tab {
            case .transcript:
                let transcript = plaudContent.transcript
                VStack(alignment: .leading, spacing: 10) {
                    speakerStrip
                    if mode == .raw {
                        RawTextView(wrapLines: wrapLines, text: transcript)
                    } else {
                        TranscriptBubbleList(text: transcript,
                                             selfNames: store.selfSpeakerNames)
                    }
                }
            case .summary:
                if !plaudContent.summaries.isEmpty,
                   summaryIndex < plaudContent.summaries.count {
                    let body = plaudContent.summaries[summaryIndex].body
                    if mode == .raw {
                        RawTextView(wrapLines: wrapLines, text: body)
                    } else {
                        MarkdownDocumentView(text: body)
                    }
                } else {
                    VStack(spacing: AppUI.spacingS) {
                        CenteredStateView(
                            message: "이 녹음의 Plaud 요약이 아직 없습니다.\nPlaud에서 처리 중이거나 받아오지 못한 상태일 수 있어요.",
                            systemImage: "doc.text.magnifyingglass"
                        )
                        if let id = store.selectedID {
                            Button {
                                Task { await store.refetchDetail(id) }
                            } label: {
                                Label("Plaud에서 다시 받아오기", systemImage: "arrow.clockwise")
                            }
                        }
                    }
                }
            case .outline:
                let outline = plaudContent.outline
                if mode == .raw {
                    RawTextView(wrapLines: wrapLines, text: outline)
                } else {
                    MarkdownDocumentView(text: outline)
                }
            }
        } else {
            missingContentState
        }
    }

    @ViewBuilder
    private var missingContentState: some View {
        if store.auth == nil {
            CenteredStateView(message: "Loading content…", loading: true)
        } else {
            switch AuthStateStyle(store.auth?.state) {
            case .expired:
                CenteredStateView(
                    message: store.auth?.autoRefreshReady == true
                        ? "Plaud auth expired. Use auth > Refresh Token Now (renews without a browser), then sync again."
                        : "Plaud auth expired. Use auth > Authenticate with Plaud, then sync again.",
                    systemImage: "xmark.shield.fill",
                    tint: .red
                )
            case .unconfigured:
                CenteredStateView(
                    message: "Plaud auth is not configured. Use auth > Authenticate with Plaud.",
                    systemImage: "shield.slash.fill",
                    tint: .red
                )
            case .unknown:
                CenteredStateView(
                    message: "Plaud content is not cached yet. Check auth, then sync or select the recording again.",
                    systemImage: "questionmark.folder.fill"
                )
            case .valid, .expiring:
                // Only spin while a detail fetch is actually in flight;
                // otherwise the fetch already failed and a retry is needed.
                if store.selectedID.map({ store.pendingDetailFetch.contains($0) }) == true {
                    CenteredStateView(message: "Loading content…", loading: true)
                } else {
                    VStack(spacing: AppUI.spacingS) {
                        CenteredStateView(
                            message: "Couldn't load content for this recording.",
                            systemImage: "exclamationmark.triangle.fill",
                            tint: .orange
                        )
                        Button {
                            store.retryContentFetch()
                        } label: {
                            Label("Retry", systemImage: "arrow.clockwise")
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Plaud Speaker Rename Sheet

/// Rename speakers on the **Plaud server** the way Plaud Web 4.0 does: the
/// transcript and its polished copy, the names inside Plaud's summary (unless
/// turned off), and Plaud's name suggestions. Lists the distinct speaker
/// labels of the displayed transcript, each prefilled with the current name.
/// Apply runs `plaud plaud-relabel <id> OLD=NEW … --json`, then re-fetches.
private struct PlaudSpeakerRenameSheet: View {
    @ObservedObject var store: FileStore
    let fileID: String
    let speakers: [String]
    let dismiss: () -> Void

    /// Target name per raw speaker label, prefilled with the current name.
    @State private var names: [String: String] = [:]
    @State private var roster: [Database.Speaker] = []
    /// Plaud Web rewrites the names in the summary too; on by default.
    @State private var includeSummary = true
    @State private var resultLine: String?

    private var isRunning: Bool { store.plaudRelabelingIDs.contains(fileID) }

    /// Mapping of only the names the user actually changed.
    private var changedMapping: [String: String] {
        var mapping: [String: String] = [:]
        for raw in speakers {
            let new = (names[raw] ?? raw)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !new.isEmpty, new != raw {
                mapping[raw] = new
            }
        }
        return mapping
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Plaud 화자 이름 바꾸기").font(.headline)
            Text("Plaud 웹과 같이 전사·다듬은 전사의 이름을 바꾸고, 새 이름은 Plaud 이름 제안에 넣습니다. "
                 + "CMDS 전사와 최종본은 그대로입니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if speakers.isEmpty {
                Text("이 전사에서 화자를 찾지 못했습니다.")
                    .font(AppUI.bodyFont)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(speakers, id: \.self) { raw in
                    HStack(spacing: 8) {
                        Text(raw)
                            .font(AppUI.bodyFont)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(width: 140, alignment: .leading)
                        Image(systemName: "arrow.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        IMETextField("새 이름", text: binding(for: raw))
                            .textFieldStyle(.roundedBorder)
                            .disabled(isRunning)
                        rosterMenu(raw)
                    }
                }
            }

            Toggle("Plaud 요약의 이름도 바꾸기", isOn: $includeSummary)
                .toggleStyle(.checkbox)
                .font(.caption)
                .disabled(isRunning)
                .help("요약 본문에서 같은 이름을 통째로만 바꿉니다(화자1은 바꾸고 화자10은 그대로).")

            HStack {
                if isRunning {
                    ProgressView().controlSize(.small)
                    Text("Plaud에서 바꾸는 중…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let resultLine {
                    Text(resultLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                Button("취소") { dismiss() }
                    .disabled(isRunning)
                Button("적용") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isRunning || changedMapping.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 440)
        .onAppear {
            for raw in speakers where names[raw] == nil {
                names[raw] = raw
            }
            roster = Database.shared.savedSpeakers()
        }
        .task { await store.loadPlaudSpeakerNames() }
    }

    /// The same ▾ as the speaker strip: pick a saved speaker for this label,
    /// or a name Plaud already knows from earlier renames.
    private func rosterMenu(_ raw: String) -> some View {
        let rosterNames = Set(roster.map(\.name))
        let plaudNames = store.plaudSpeakerNames.filter { !rosterNames.contains($0) }
        return Menu {
            if roster.isEmpty && plaudNames.isEmpty {
                Text("저장된 화자가 없습니다")
            }
            if !roster.isEmpty {
                Section("저장된 화자") {
                    ForEach(roster) { sp in
                        Button(sp.isSelf ? "★ \(sp.name)" : sp.name) { names[raw] = sp.name }
                    }
                }
            }
            if !plaudNames.isEmpty {
                Section("Plaud 이름 제안") {
                    ForEach(plaudNames.prefix(30), id: \.self) { name in
                        Button(name) { names[raw] = name }
                    }
                }
            }
            Divider()
            Button("바꾸지 않기") { names[raw] = raw }
        } label: {
            Image(systemName: "chevron.down.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(isRunning)
        .help("저장된 화자나 Plaud 이름 제안에서 고르기")
    }

    private func binding(for raw: String) -> Binding<String> {
        Binding(
            get: { names[raw] ?? raw },
            set: { names[raw] = $0 }
        )
    }

    private func apply() {
        IMETextField.finishEditing()
        let mapping = changedMapping
        guard !mapping.isEmpty else { return }
        Task {
            // Failure surfaces via store.lastCommandError (alert in
            // ContentView). On success the sheet shows what changed briefly.
            let result = await store.relabelPlaudSpeakers(
                fileID, mapping: mapping, includeSummary: includeSummary)
            if let result {
                resultLine = result.summaryLine
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
            dismiss()
        }
    }
}

// MARK: - CMDS Panel

private struct CmdsPanel: View {
    /// Shared with `ViewModeSegment`'s wrap toggle: wrap prose, or let
    /// column-structured raw content scroll sideways.
    @AppStorage("rawWrapLines") private var wrapLines: Bool = true

    @ObservedObject var store: FileStore

    @State private var numSpeakers: Int = 0
    @State private var sections: [Database.CmdsSection] = []
    /// Per-section, per-raw-speaker target name. Keyed by "<sectionId>::<raw>".
    @State private var sectionMap: [String: String] = [:]
    @State private var savedSpeakers: [Database.Speaker] = []
    @State private var gapSeconds: Double = 10
    @State private var refreshRevision = 0

    private struct SectionRequest: Equatable {
        let fileID: String?
        let transcript: String?
        let gapSeconds: Double
        let revision: Int
    }

    private var sectionRequest: SectionRequest {
        SectionRequest(fileID: store.selectedID, transcript: store.cmdsTranscript,
                       gapSeconds: gapSeconds, revision: refreshRevision)
    }
    @AppStorage("defaultContentViewMode") private var viewModeRaw: String =
        ContentViewMode.rendered.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    controlBar
                    if let cmds = store.cmdsTranscript, !cmds.isEmpty {
                        if let fid = store.selectedID {
                            SpeakerNamingBar(store: store, fileID: fid, transcript: cmds)
                        }
                        if sections.count > 1 {
                            DisclosureGroup("구간별로 다르게 지정 — 한 녹음에 대화 \(sections.count)개") {
                                sectionRelabelBars
                                    .padding(.top, 6)
                            }
                            .font(AppUI.metaFont)
                        }
                        if (ContentViewMode(rawValue: viewModeRaw) ?? .rendered) == .raw {
                            RawTextView(wrapLines: wrapLines, text: cmds)
                        } else {
                            TranscriptBubbleList(text: cmds,
                                                 selfNames: store.selfSpeakerNames)
                        }
                    } else if let fid = store.selectedID,
                              store.transcribingIDs.contains(fid) {
                        CenteredStateView(
                            message: "ElevenLabs Scribe로 전사하는 중…",
                            loading: true
                        )
                    } else {
                        CenteredStateView(
                            message: "아직 CMDS 전사가 없습니다.\n위에서 화자 수를 정하고 ‘ElevenLabs로 전사’를 누르세요.",
                            systemImage: "person.wave.2"
                        )
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: sectionRequest) {
            let request = sectionRequest
            let result = await Task.detached(priority: .userInitiated) {
                let speakers = Database.shared.savedSpeakers()
                let sections = request.fileID.map {
                    Database.shared.cmdsSections(for: $0, gapSec: request.gapSeconds)
                } ?? []
                return (speakers, sections)
            }.value
            guard !Task.isCancelled, sectionRequest == request else { return }
            savedSpeakers = result.0
            sections = result.1
        }
        .onChange(of: store.selectedID) { _, _ in
            sections = []
            sectionMap = [:]
        }
        .onChange(of: gapSeconds) { _, _ in sectionMap = [:] }
    }

    private var headerBar: some View {
        SourcePanelHeader(
            title: "CMDS",
            systemImage: "person.wave.2",
            help: "ElevenLabs Scribe로 직접 만든 전사"
        ) {
            PanelDetailText(text: "ElevenLabs Scribe")
        } tabs: {
        } trailing: {
            ViewModeSegment(rawValue: $viewModeRaw)
            copyMenu
        }
    }

    private var hasTranscript: Bool { !(store.cmdsTranscript ?? "").isEmpty }

    private var copyMenu: some View {
        PanelCopyMenu(help: "CMDS 전사를 클립보드로") { copy in
            Button("Copy all") { copy(buildAllSections()) }
                .disabled(!hasTranscript)
                .help(sections.count > 1 ? "대화 구간마다 머리글을 붙여 전부" : "")
            Divider()
            Button("Copy transcript") { copy(store.cmdsTranscript ?? "") }
                .disabled(!hasTranscript)
            if sections.count > 1 {
                Divider()
                ForEach(sections) { sec in
                    Button("Copy [\(formatTime(sec.startSec))–\(formatTime(sec.endSec))]") {
                        copy(sectionPackage(sec))
                    }
                }
            }
        }
    }

    private func sectionPackage(_ sec: Database.CmdsSection) -> String {
        let header = "[\(formatTime(sec.startSec))–\(formatTime(sec.endSec))] " +
                     "speakers: \(sec.speakers.joined(separator: ", "))"
        return header + "\n\n" + sec.body
    }

    private func buildAllSections() -> String {
        if sections.isEmpty {
            return store.cmdsTranscript ?? ""
        }
        return sections.map { sectionPackage($0) }
                       .joined(separator: "\n\n---\n\n")
    }

    private func refresh() {
        refreshRevision &+= 1
    }

    /// Transcription settings, drawn as the same strip as the speaker bar
    /// below it. Saved speakers moved into that bar, so every transcript
    /// (Plaud, CMDS, 최종본) reaches them from the same place.
    private var controlBar: some View {
        let isTranscribing = store.selectedID.map { store.transcribingIDs.contains($0) } ?? true
        return HStack(spacing: 8) {
            Image(systemName: "waveform")
                .foregroundStyle(.secondary)
            Text("전사")
                .font(AppUI.sectionFont)
                .foregroundStyle(.secondary)
            Text("화자 수")
                .font(AppUI.metaFont)
                .foregroundStyle(.secondary)
            Stepper(value: $numSpeakers, in: 0...10) {
                Text(numSpeakers == 0 ? "자동" : "\(numSpeakers)명")
                    .font(AppUI.metaFont.monospacedDigit())
                    .frame(minWidth: 30, alignment: .trailing)
            }
            .fixedSize()
            .help("자동 = ElevenLabs가 정합니다. 1–10 = 그 인원으로 고정합니다.")
            Button {
                if let fid = store.selectedID {
                    Task { await store.transcribeWithElevenLabs(fid,
                                                                numSpeakers: numSpeakers) }
                }
            } label: {
                if isTranscribing {
                    ProgressView().controlSize(.small)
                } else {
                    Text(hasTranscript ? "다시 전사" : "ElevenLabs로 전사")
                }
            }
            .controlSize(.small)
            .disabled(isTranscribing)
            .help(hasTranscript
                  ? "ElevenLabs Scribe로 처음부터 다시 전사합니다 (크레딧 사용)."
                  : "ElevenLabs Scribe로 전사합니다 (크레딧 사용).")

            Divider().frame(height: 16)
            Text("대화 구분")
                .font(AppUI.metaFont)
                .foregroundStyle(.secondary)
            Stepper(value: $gapSeconds, in: 3...60, step: 1) {
                Text("\(Int(gapSeconds))초")
                    .font(AppUI.metaFont.monospacedDigit())
                    .frame(minWidth: 26, alignment: .trailing)
            }
            .fixedSize()
            .help("이만큼 조용하면 다른 대화로 나눕니다. 나뉜 대화마다 화자를 따로 지정할 수 있습니다.")
            Spacer(minLength: 0)
        }
        .panelStripBackground()
    }

    @ViewBuilder
    private var sectionRelabelBars: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(Int(gapSeconds))초 넘게 조용한 곳을 기준으로 대화 \(sections.count)개를 찾았습니다.")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(sections) { section in
                sectionRelabelRow(
                    section: section,
                    label: "\(formatTime(section.startSec))–\(formatTime(section.endSec))"
                )
                .padding(8)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(AppUI.tightRadius)
            }
            Button("모두 적용") {
                applyAllSections()
            }
            .keyboardShortcut(.defaultAction)
        }
        // A name added in 저장된 화자 shows up the next time this opens.
        .task { savedSpeakers = Database.shared.savedSpeakers() }
    }

    private func sectionRelabelRow(section: Database.CmdsSection,
                                   label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).font(.caption.bold())
                Text("· \(section.preview.trimmingCharacters(in: .whitespaces))")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            // A conversation with 6+ speakers needs ~900pt of pickers, which
            // the middle pane never has — they used to clip and collide with
            // the Apply button. Scroll the pickers horizontally and keep
            // Apply pinned outside the scroll area so it stays reachable.
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: true) {
                    HStack(alignment: .bottom, spacing: 8) {
                        ForEach(section.speakers, id: \.self) { raw in
                            speakerPicker(sectionId: section.id, raw: raw)
                        }
                    }
                    .padding(.bottom, 4)
                }
                Button("적용") {
                    applySection(section)
                }
                .fixedSize()
            }
        }
    }

    private func speakerPicker(sectionId: Int, raw: String) -> some View {
        let key = "\(sectionId)::\(raw)"
        return VStack(alignment: .leading, spacing: 2) {
            Text(raw).font(.caption2).foregroundStyle(.tertiary)
            Picker("", selection: Binding(
                get: { sectionMap[key] ?? "" },
                set: { sectionMap[key] = $0 }
            )) {
                Text("(그대로)").tag("")
                ForEach(savedSpeakers) { sp in
                    Text(sp.isSelf ? "★ \(sp.name)" : sp.name).tag(sp.name)
                }
            }
            .frame(width: 140)
            .labelsHidden()
        }
    }

    /// Relabel a single section, clear its map, and refresh — inline (awaitable)
    /// so callers can serialize multiple sections without overlapping writes.
    private func applySectionAsync(_ section: Database.CmdsSection, fileID fid: String) async {
        guard store.selectedID == fid else { return }
        var map: [String: String] = [:]
        for raw in section.speakers {
            let key = "\(section.id)::\(raw)"
            if let v = sectionMap[key], !v.isEmpty { map[raw] = v }
        }
        guard !map.isEmpty else { return }
        // pad endSec slightly so the last segment is included
        await store.relabelCmdsSpeakers(
            fid, mapping: map,
            startSec: section.startSec,
            endSec: section.endSec + 0.5
        )
        guard store.selectedID == fid else { return }
        // clear that section's map after apply
        for raw in section.speakers {
            sectionMap["\(section.id)::\(raw)"] = ""
        }
        refresh()
    }

    private func applySection(_ section: Database.CmdsSection) {
        guard let fid = store.selectedID else { return }
        Task { await applySectionAsync(section, fileID: fid) }
    }

    private func applyAllSections() {
        // Serialize: relabel writes share the same SQLite rows + sectionMap.
        // Firing overlapping Tasks let later relabels race the earlier ones.
        // A single Task that awaits each section in turn keeps them ordered.
        guard let fid = store.selectedID else { return }
        let snapshot = sections
        Task {
            for section in snapshot {
                guard store.selectedID == fid else { break }
                await applySectionAsync(section, fileID: fid)
            }
        }
    }

    /// Section labels share the app-wide M:SS convention (H:MM:SS ≥ 1 hour)
    /// via `Database.formatMinSec` instead of a hand-rolled format.
    private func formatTime(_ sec: Double) -> String {
        Database.formatMinSec(Int(sec))
    }
}

// MARK: - AI Inspector Panel (right side)

/// Right-side inspector hosting AI Summary slots. Always visible regardless
/// of the source tab (Plaud / CMDS) shown in the main pane.
///
/// Each slot can run either:
///   - `summarize` (CMDS transcript only → one summary file), or
///   - `integrate` (CMDS + Plaud transcripts + Plaud summaries → final
///     transcript **and** comprehensive summary, both saved separately).
///
/// Destination/mode menu for sending a recording's generated content into an
/// Obsidian vault. Integrated-first: every entry defaults to the fused output
/// (with summary/plaud fallback in the CLI). Used in the Work Sidebar Actions
/// row, the detail toolbar, and the command palette.
struct VaultSendMenu: View {
    @ObservedObject var store: FileStore
    let fileID: String
    /// Compact = toolbar icon; full = labeled button for the Actions row.
    var compact: Bool = false

    private var isSending: Bool { store.vaultSendingIDs.contains(fileID) }

    var body: some View {
        Menu {
            Section("Main Vault") {
                Button {
                    send()
                } label: {
                    Label("Inbox로 보내기 (통합본 · 즉시)", systemImage: "tray.and.arrow.down")
                }
                Button {
                    send(withTranscript: true)
                } label: {
                    Label("Inbox로 + 전사본 포함", systemImage: "doc.plaintext")
                }
                Button {
                    send(dest: "meetings")
                } label: {
                    Label("Meetings 폴더로 (63. Meetings)", systemImage: "person.2")
                }
            }
            Section("템플릿으로 작성") {
                Button {
                    store.composeRequest = VaultComposeRequest(fileID: fileID, presetVault: nil)
                } label: {
                    Label("템플릿으로 작성해서 보내기…", systemImage: "doc.badge.gearshape")
                }
            }
            Section("Wiki Vault (CMDS_LLM_Wiki)") {
                Button {
                    store.composeRequest = VaultComposeRequest(fileID: fileID, presetVault: "wiki")
                } label: {
                    Label("Raw Source로 넣기… (수집 목적 입력)", systemImage: "books.vertical")
                }
            }
            Section("AI로 다듬어서") {
                Button {
                    send(via: "claude")
                } label: {
                    Label("Claude가 정형화 후 저장 (headless, 수 분)", systemImage: "wand.and.stars")
                }
                Button {
                    send(via: "claude-window")
                } label: {
                    Label("Claude Terminal에서 직접 파일링…", systemImage: "terminal")
                }
            }
        } label: {
            if compact {
                if isSending {
                    ProgressView().controlSize(.small)
                } else {
                    ToolbarIconLabel(systemName: "paperplane")
                }
            } else {
                HStack(spacing: 4) {
                    if isSending {
                        ProgressView().controlSize(.small)
                        Text("Sending…")
                    } else {
                        Label("Send to Vault", systemImage: "paperplane.fill")
                    }
                }
            }
        }
        .disabled(fileID.isEmpty || isSending)
        .help("생성된 요약/통합본을 옵시디언 볼트로 보내기")
    }

    private func send(
        dest: String = "",
        via: String = "direct",
        withTranscript: Bool = false
    ) {
        Task {
            await store.vaultSend(
                fileID, dest: dest, via: via, withTranscript: withTranscript
            )
        }
    }
}

/// The slot row exposes a mode picker (Summary / Integrated) so the user can
/// flip between both kinds of output for the same file.
private struct AIInspectorPanel: View {
    /// Shared with `ViewModeSegment`'s wrap toggle: wrap prose, or let
    /// column-structured raw content scroll sideways.
    @AppStorage("rawWrapLines") private var wrapLines: Bool = true

    @ObservedObject var store: FileStore
    let showSpeakers: () -> Void
    let collapse: () -> Void
    @AppStorage("workInspectorTab") private var inspectorTab = "info"

    @State private var slots: [Database.Slot] = []
    @State private var templates: [TemplateMeta] = []
    @State private var addingSlot: Bool = false
    /// Per-slot mode the user picked (.summary or .integrated). Without a
    /// pick, `SlotModeDefaults.opensIntegrated` decides from the template's
    /// declared kind.
    @State private var modeMap: [String: SlotMode] = [:]
    @State private var expanded: Set<String> = []
    /// Slot whose output is shown in the large expand sheet (nil = closed).
    @State private var expandedSlot: Database.Slot?
    /// Per-slot view: which integrated subsection to show (all / transcript / summary).
    @State private var viewMap: [String: Database.IntegratedKind] = [:]
    @State private var refreshTick: Int = 0
    @State private var slotOutputs: SlotOutputSnapshot?
    @State private var loadingSlots = true

    private struct OutputRequest: Equatable {
        let fileID: String
        let slots: [Database.Slot]
        let runningKeys: Set<String>
        let revision: UInt64
    }

    private var outputRequest: OutputRequest {
        OutputRequest(fileID: store.selectedID ?? "", slots: slots,
                      runningKeys: store.summarizingKeys,
                      revision: store.contentRevision)
    }
    /// "Ask about this recording…" prompt sheet (Claude Code bridge).
    @State private var askingClaude: Bool = false
    @State private var claudeQuestion: String = ""
    @AppStorage("defaultContentViewMode") private var viewModeRaw: String =
        ContentViewMode.rendered.rawValue

    enum SlotMode: String, CaseIterable, Identifiable {
        case summary, integrated
        var id: String { rawValue }
        var label: String { self == .summary ? "Summary" : "최종본" }
        /// Segment icon: plain doc for the single-summary path, merge arrows
        /// for the integrated (Plaud + CMDS) pipeline.
        var icon: String {
            self == .summary ? "doc.text" : "arrow.triangle.merge"
        }
        /// Accent tint so the two modes are distinct at a glance:
        /// Summary = blue, Integrated = green.
        var tint: Color { self == .summary ? .blue : .green }
        /// One-line explanation of what generating in this mode produces.
        var caption: String {
            self == .summary
                ? "Plaud 전사·요약만 사용해 단일 요약 생성"
                : "Plaud × CMDS 전사를 비교해 최종본(전사 + 요약) 생성 — 최종본 탭에 표시"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ZStack {
                ScrollView {
                    if let file = store.selectedFile {
                        RecordingInfoPanel(store: store, file: file, showSpeakers: showSpeakers)
                            .padding(12)
                    }
                }
                .opacity(inspectorTab == "info" ? 1 : 0)
                .disabled(inspectorTab != "info")
                .allowsHitTesting(inspectorTab == "info")
                .accessibilityHidden(inspectorTab != "info")
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        outputControls
                        quickActions
                        if slots.isEmpty {
                            if loadingSlots {
                                CenteredStateView(message: "Loading summary slots…", loading: true)
                            } else {
                                Text("No summary slots configured.")
                                    .foregroundStyle(.secondary)
                                    .padding(12)
                            }
                        } else {
                            ForEach(slots) { slot in
                                slotCard(slot)
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .opacity(inspectorTab == "ai" ? 1 : 0)
                .disabled(inspectorTab != "ai")
                .allowsHitTesting(inspectorTab == "ai")
                .accessibilityHidden(inspectorTab != "ai")
            }
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Color(NSColor.windowBackgroundColor))
        .task(id: SlotListLoadKey(refreshTick: refreshTick,
                                  templatesRevision: store.templatesRevision)) {
            let loaded = await Task.detached(priority: .userInitiated) {
                (Database.shared.loadSlots(), Database.shared.listTemplateInfos())
            }.value
            guard !Task.isCancelled else { return }
            slots = loaded.0
            templates = loaded.1
            loadingSlots = false
        }
        .task(id: outputRequest) {
            let request = outputRequest
            let snapshot = await Task.detached(priority: .userInitiated) {
                SlotOutputSnapshot.load(fileID: request.fileID, slots: request.slots)
            }.value
            guard !Task.isCancelled, outputRequest == request else { return }
            slotOutputs = snapshot
        }
        .onChange(of: store.selectedID) { _, _ in
            expanded.removeAll()
            expandedSlot = nil
            modeMap.removeAll()  // re-derive the template-kind defaults per file
            store.lastVaultSend = nil
        }
        .sheet(isPresented: $addingSlot) {
            AddSlotSheet(templates: templates, store: store) {
                addingSlot = false
                reload()
            }
        }
        .sheet(isPresented: $askingClaude) {
            VStack(alignment: .leading, spacing: AppUI.spacingM) {
                Label("Ask Claude about this recording", systemImage: "asterisk.circle")
                    .font(.title3.weight(.semibold))
                Text("Terminal에서 Claude Code 세션이 열립니다 — plaud 스킬·MCP·CLI가 모두 사용 가능한 환경에서 이 녹음의 전사/요약을 근거로 답합니다.")
                    .font(AppUI.metaFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $claudeQuestion)
                    .font(.system(size: 13))
                    .frame(height: 90)
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 1))
                HStack {
                    Button("Cancel") { askingClaude = false }
                    Spacer()
                    Button("Open Claude Code") {
                        let question = claudeQuestion
                        askingClaude = false
                        claudeQuestion = ""
                        if let fid = store.selectedID {
                            Task { await store.launchClaude(fid, task: "ask", prompt: question) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(claudeQuestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 460)
        }
        .sheet(item: $expandedSlot) { slot in
            slotOutputSheet(slot)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("정보·작업").font(.headline)
                Spacer()
                Button(action: collapse) { Image(systemName: "sidebar.trailing") }
                    .buttonStyle(.plain)
                    .help("사이드바 숨기기")
                    .accessibilityLabel("정보·작업 사이드바 숨기기")
            }
            Picker("사이드바 보기", selection: $inspectorTab) {
                Text("정보·정리").tag("info")
                Text("AI 작업").tag("ai")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
        .padding(12)
    }

    private var outputControls: some View {
        HStack(spacing: 6) {
            ViewModeSegment(rawValue: $viewModeRaw, width: 120)
            Spacer()
            Button {
                store.openPath((Database.shared.outputBaseDir(kind: "integrated") as NSString).appendingPathComponent(store.selectedID ?? ""))
            } label: {
                ToolbarIconLabel(systemName: "folder")
            }
            .help("Reveal integrated outputs folder")
            .buttonStyle(.borderless)
            Button {
                store.openProjectFolder("templates")
            } label: {
                ToolbarIconLabel(systemName: "doc.text")
            }
            .help("Open templates folder")
            .buttonStyle(.borderless)
        }
    }


    private var quickActions: some View {
        let fid = store.selectedID ?? ""
        let metadataRunning = store.metadataGeneratingIDs.contains(fid)
        let meetingRunning = store.meetingNoteGeneratingIDs.contains(fid)

        return VStack(alignment: .leading, spacing: 8) {
            Text("Actions")
                .font(AppUI.sectionFont)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                VaultSendMenu(store: store, fileID: fid)
                    .menuStyle(.borderlessButton)
                    .fixedSize()

                Button {
                    // No explicit model: the CLI resolves the configured
                    // classify model (Settings > Auto-classify).
                    Task { await store.generateMetadata(fid) }
                } label: {
                    if metadataRunning {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.small)
                            Text("Metadata")
                        }
                    } else {
                        Label("Metadata", systemImage: "sparkles")
                    }
                }
                .fixedSize()
                .disabled(fid.isEmpty || metadataRunning)
            }
            HStack(spacing: 6) {
                Button {
                    let choice = defaultAIModelChoice()
                    Task {
                        await store.writeMeetingNote(
                            fid, model: choice.provider, modelID: choice.modelID
                        )
                    }
                } label: {
                    if meetingRunning {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.small)
                            Text("Meeting Note")
                        }
                    } else {
                        Label("Meeting Note", systemImage: "doc.badge.plus")
                    }
                }
                .fixedSize()
                .disabled(fid.isEmpty || meetingRunning)

                Button {
                    addingSlot = true
                } label: {
                    Label("Summary Slot", systemImage: "plus")
                }
                .fixedSize()
                .disabled(fid.isEmpty)
            }
            HStack(spacing: 12) {
                Button {
                    // Kick every slot's generation concurrently, in the mode
                    // its template's kind declares (internal ones are skipped)
                    // — each runs as its own CLI process; per-card spinners
                    // come from summarizingKeys.
                    for slot in slots {
                        let s = slot
                        let action = batchAction(for: s)
                        guard action != .skip else { continue }
                        Task {
                            switch action {
                            case .summarize:
                                await store.summarize(
                                    fileID: fid, model: s.model,
                                    modelID: s.modelID ?? "", template: s.template
                                )
                            case .integrate:
                                await store.integrate(
                                    fileID: fid, model: s.model,
                                    modelID: s.modelID ?? "", template: s.template
                                )
                            case .skip:
                                break
                            }
                            refreshTick &+= 1
                        }
                    }
                } label: {
                    Label("Generate All", systemImage: "arrow.triangle.merge")
                }
                .fixedSize()
                .disabled(fid.isEmpty || !slots.contains { batchAction(for: $0) != .skip }
                          || !store.summarizingKeys.isEmpty)
                .help("모든 슬롯을 템플릿 종류대로 한 번에 생성 — integrated는 Integrated, "
                      + "summary는 Summary, 내부용(internal)은 건너뜀")

                // CLI/MCP bridge: open a Claude Code session preloaded with
                // this recording's context — plaud-* skills + Plaud MCP +
                // this repo's CLI all available in that session.
                Menu {
                    Button("Ask about this recording…") { askingClaude = true }
                    Button("Follow-up draft (plaud-followup)") {
                        Task { await store.launchClaude(fid, task: "followup") }
                    }
                    Button("Recent digest (plaud-digest)") {
                        Task { await store.launchClaude("", task: "digest") }
                    }
                } label: {
                    Label("Claude", systemImage: "asterisk.circle")
                }
                .fixedSize()
                .disabled(fid.isEmpty)
                .help("Claude Code 세션을 이 녹음 컨텍스트로 열기 (Terminal)")
            }
            vaultSendFeedback(fid)
        }
        .buttonStyle(.borderless)
        .lineLimit(1)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(AppUI.controlFont)
        // Liquid Glass quick actions area
        .background(
            RoundedRectangle(cornerRadius: AppUI.glassRadius)
                .fill(.regularMaterial)
        )
        // Liquid Glass style via material + stroke (use .glassEffect on macOS 26+)
        .background(
            RoundedRectangle(cornerRadius: AppUI.glassRadius)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppUI.glassRadius)
                .stroke(AppUI.glassStroke, lineWidth: 0.6)
        )
    }

    private func reload() {
        refreshTick &+= 1
    }

    private func output(for slot: Database.Slot) -> SlotOutputSnapshot.Output? {
        slotOutputs?.output(for: slot.id, selectedID: store.selectedID)
    }

    /// Vault-send progress/result strip under the action buttons: spinner
    /// while a send runs, then the written note's filename + Open button.
    @ViewBuilder
    private func vaultSendFeedback(_ fid: String) -> some View {
        if store.vaultSendingIDs.contains(fid) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("볼트로 보내는 중…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if let sent = store.lastVaultSend, sent.showsFeedback(selectedID: fid) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.system(size: 11))
                Text(sent.noteFilename)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let label = sent.feedbackLabel {
                    Text(label)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize()
                }
                Spacer(minLength: 4)
                Button("Open") {
                    store.openVaultNote(sent)
                }
                .controlSize(.small)
                .font(.caption)
            }
        }
    }

    /// The slot template's parsed front matter; nil when the file is gone.
    private func templateMeta(_ name: String) -> TemplateMeta? {
        templates.first { $0.name == name }
    }

    private func batchAction(for slot: Database.Slot) -> SlotModeDefaults.BatchAction {
        SlotModeDefaults.batchAction(kind: templateMeta(slot.template)?.kind)
    }

    /// The user's pick wins; otherwise the template's declared kind decides,
    /// and only a template missing from disk falls back to "integrated when a
    /// fused output already exists".
    private func mode(for slot: Database.Slot) -> SlotMode {
        if let m = modeMap[slot.id] { return m }
        return SlotModeDefaults.opensIntegrated(
            kind: templateMeta(slot.template)?.kind,
            hasIntegratedOutput: output(for: slot)?.hasIntegrated == true
        ) ? .integrated : .summary
    }

    private func viewKind(for slot: Database.Slot) -> Database.IntegratedKind {
        viewMap[slot.id] ?? .all
    }

    @ViewBuilder
    private func slotCard(_ slot: Database.Slot) -> some View {
        let fid = store.selectedID ?? ""
        let key = "\(fid)::\(slot.model)::\(slot.outputModel)::\(slot.template)"
        let isRunning = store.summarizingKeys.contains(key)
        let isOpen = expanded.contains(slot.id)
        let m = mode(for: slot)
        let meta = templateMeta(slot.template)
        let runnable = SlotModeDefaults.canGenerate(integratedMode: m == .integrated,
                                                    kind: meta?.kind)
        let hasOutput: Bool = {
            switch m {
            case .summary:
                return output(for: slot)?.summary != nil
            case .integrated:
                return output(for: slot)?.hasIntegrated == true
            }
        }()

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: hasOutput ? "checkmark.circle.fill" : "circle.dashed")
                    .foregroundColor(hasOutput ? .green : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(slot.name).font(AppUI.rowTitleFont)
                    HStack(spacing: 4) {
                        slotChip("\(slot.model) · \(slot.outputModel)",
                                 icon: "cpu")
                        slotChip(meta?.pickerLabel ?? slot.template, icon: "doc.plaintext")
                    }
                }
                Spacer()
                Button(role: .destructive) {
                    Task { await store.deleteSlot(slot.name); reload() }
                } label: { Image(systemName: "trash") }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
            }

            slotModeControl(slot)

            // Action row (Generate + Copy + Show)
            HStack(spacing: 6) {
                if isRunning {
                    ProgressView().controlSize(.small)
                    Text("Running…").font(.caption).foregroundStyle(.secondary)
                } else {
                    Button(hasOutput ? "Re-generate" : "Generate") {
                        Task {
                            switch m {
                            case .summary:
                                await store.summarize(
                                    fileID: fid, model: slot.model,
                                    modelID: slot.modelID ?? "",
                                    template: slot.template
                                )
                            case .integrated:
                                await store.integrate(
                                    fileID: fid, model: slot.model,
                                    modelID: slot.modelID ?? "",
                                    template: slot.template
                                )
                            }
                            refreshTick &+= 1
                        }
                    }
                    .controlSize(.small)
                    .disabled(fid.isEmpty || !runnable)
                    .help(runnable ? "" : SlotModeDefaults.generateBlockedHelp(kind: meta?.kind))
                }
                Spacer()
                if hasOutput {
                    Button {
                        Task {
                            await store.vaultSend(
                                fid,
                                content: m == .integrated ? "integrated" : "summary",
                                model: slot.outputModel,
                                template: slot.template
                            )
                        }
                    } label: {
                        Image(systemName: "paperplane")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .buttonStyle(.borderless)
                    .disabled(store.vaultSendingIDs.contains(fid))
                    .help("이 결과물을 메인 볼트 Inbox로 보내기")
                    copyMenu(slot: slot, mode: m)
                    Button {
                        expandedSlot = slot
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .buttonStyle(.borderless)
                    .help("Expand output in a larger window")
                    Button(isOpen ? "Hide" : "Show") {
                        if isOpen { expanded.remove(slot.id) }
                        else { expanded.insert(slot.id) }
                    }
                    .buttonStyle(.borderless)
                    .font(AppUI.controlFont)
                }
            }

            if m == .integrated, !isRunning, let failure = output(for: slot)?.integrateFailure {
                Text(failure.line)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(failure.reason)
            }

            if isOpen, hasOutput {
                outputBody(slot: slot, mode: m)
            }
        }
        .padding(10)
        // Liquid Glass card (2026): regular material base + subtle glass stroke
        .background(
            RoundedRectangle(cornerRadius: AppUI.glassRadius)
                .fill(.regularMaterial)
        )
        // Liquid Glass style via material + stroke (use .glassEffect on macOS 26+)
        .background(
            RoundedRectangle(cornerRadius: AppUI.glassRadius)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppUI.glassRadius)
                .stroke(AppUI.glassStroke, lineWidth: 0.6)
        )
    }

    /// Small rounded chip for slot metadata (model id, template).
    private func slotChip(_ text: String, icon: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .semibold))
            Text(text)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(Color.primary.opacity(0.07), in: Capsule())
    }

    /// Mode picker: icon + label segments, tinted per mode (Summary = blue,
    /// Integrated = green), with a one-line caption explaining what the
    /// selected mode generates.
    private func slotModeControl(_ slot: Database.Slot) -> some View {
        let current = mode(for: slot)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 2) {
                ForEach(SlotMode.allCases) { option in
                    let selected = current == option
                    Button {
                        modeMap[slot.id] = option
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: option.icon)
                                .font(.system(size: 10.5, weight: .semibold))
                                .symbolRenderingMode(.hierarchical)
                            Text(option.label)
                        }
                        .font(AppUI.controlFont)
                        .foregroundStyle(selected ? option.tint : .secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(
                            selected ? option.tint.opacity(0.14) : Color.clear,
                            in: RoundedRectangle(cornerRadius: AppUI.tightRadius)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: AppUI.tightRadius)
                                .stroke(selected ? option.tint.opacity(0.45)
                                                 : Color.clear,
                                        lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(AppUI.subtleFill,
                        in: RoundedRectangle(cornerRadius: AppUI.radius))

            Text(current.caption)
                .font(.caption2)
                .foregroundStyle(current.tint)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func outputBody(slot: Database.Slot, mode m: SlotMode) -> some View {
        switch m {
        case .summary:
            if let body = output(for: slot)?.summary {
                renderMarkdown(body)
            }
        case .integrated:
            VStack(alignment: .leading, spacing: 6) {
                integratedKindControl(slot)
                if let body = output(for: slot)?.integrated[viewKind(for: slot)] {
                    renderMarkdown(body)
                }
            }
        }
    }

    /// Large resizable sheet showing a slot's output. Reuses the exact inline
    /// pieces: `outputBody` (same rendered markdown view, and for integrated
    /// mode the same All / Transcript / Summary picker backed by the shared
    /// `viewMap`, so the card and sheet stay in sync) and `copyMenu` (same raw
    /// markdown copy logic).
    @ViewBuilder
    private func slotOutputSheet(_ slot: Database.Slot) -> some View {
        let m = mode(for: slot)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("\(slot.name) — \(m.label)")
                    .font(.headline)
                Spacer()
                copyMenu(slot: slot, mode: m)
                Button("Done") { expandedSlot = nil }
                    .keyboardShortcut(.defaultAction)
            }
            Divider()
            ScrollView {
                outputBody(slot: slot, mode: m)
                    .padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .frame(minWidth: 720, minHeight: 560)
    }

    private func integratedKindControl(_ slot: Database.Slot) -> some View {
        let options: [(String, Database.IntegratedKind)] = [
            ("All", .all),
            ("Transcript", .transcript),
            ("Summary", .summary),
        ]
        return HStack(spacing: 2) {
            ForEach(options, id: \.0) { title, kind in
                let selected = viewKind(for: slot) == kind
                Button {
                    viewMap[slot.id] = kind
                } label: {
                    Text(title)
                        .font(AppUI.controlFont)
                        .foregroundStyle(selected ? .primary : .secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background(
                            selected ? AppUI.selectedFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: AppUI.tightRadius)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(AppUI.subtleFill, in: RoundedRectangle(cornerRadius: AppUI.radius))
    }

    @ViewBuilder
    private func renderMarkdown(_ body: String) -> some View {
        Group {
            if (ContentViewMode(rawValue: viewModeRaw) ?? .rendered) == .raw {
                RawTextView(wrapLines: wrapLines, text: body)
            } else {
                MarkdownDocumentView(text: body)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.windowBackgroundColor))
        .cornerRadius(6)
    }

    /// Copy menu: Summary mode → just "Copy". Integrated mode → All / Transcript / Summary.
    @ViewBuilder
    private func copyMenu(slot: Database.Slot, mode m: SlotMode) -> some View {
        switch m {
        case .summary:
            Button("Copy") {
                store.copyToClipboard(output(for: slot)?.summary ?? "")
            }
            .buttonStyle(.borderless)
        case .integrated:
            Menu("Copy") {
                Button("Copy all") {
                    store.copyToClipboard(output(for: slot)?.integrated[.all] ?? "")
                }
                Button("Copy transcript") {
                    store.copyToClipboard(output(for: slot)?.integrated[.transcript] ?? "")
                }
                Button("Copy summary") {
                    store.copyToClipboard(output(for: slot)?.integrated[.summary] ?? "")
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

}

private struct AddSlotSheet: View {
    /// Usable templates only: no internal prompts, no deprecated ones.
    let choices: [TemplateMeta]
    @ObservedObject var store: FileStore
    let dismiss: () -> Void

    @State private var name: String = ""
    @State private var model: String = "claude"
    @State private var modelID: String = Database.fallbackModelIDs["claude"] ?? "claude-fable-5"
    @State private var template: String
    @State private var presets: [ModelPresetVM] = []

    init(templates: [TemplateMeta], store: FileStore, dismiss: @escaping () -> Void) {
        let choices = TemplateMeta.newSlotChoices(templates)
        self.choices = choices
        self.store = store
        self.dismiss = dismiss
        _template = State(initialValue: TemplateMeta.initialSelection(choices: choices))
    }

    private let models = ["claude", "codex", "gemini", "grok"]

    private var providerPresets: [ModelPresetVM] {
        presets.filter { $0.provider == model }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New summary slot").font(.headline)
            HStack {
                Text("Name").frame(width: 80, alignment: .leading)
                TextField("e.g. Meeting (Claude)", text: $name)
                    .textFieldStyle(.roundedBorder)
            }
            HStack {
                Text("Model").frame(width: 80, alignment: .leading)
                Picker("", selection: $model) {
                    ForEach(models, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .onChange(of: model) { _, newValue in
                    if let preset = presets.first(where: { $0.provider == newValue }) {
                        modelID = preset.apiName
                    }
                }
            }
            HStack {
                Text("Model ID").frame(width: 80, alignment: .leading)
                TextField("api model id", text: $modelID)
                    .textFieldStyle(.roundedBorder)
                Menu {
                    ForEach(providerPresets) { preset in
                        Button(preset.apiName) {
                            modelID = preset.apiName
                        }
                    }
                } label: {
                    Image(systemName: "list.bullet.rectangle")
                }
                .menuStyle(.borderlessButton)
                .help("Pick from CMDS API Information presets")
            }
            HStack {
                Text("Template").frame(width: 80, alignment: .leading)
                Picker("", selection: $template) {
                    if choices.isEmpty {
                        Text("note-general").tag("note-general")
                    } else {
                        ForEach(choices) { meta in
                            Text(meta.pickerLabel).tag(meta.name)
                        }
                    }
                }.labelsHidden()
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add") {
                    Task {
                        await store.addSlot(
                            name: name, model: model,
                            modelID: modelID.trimmingCharacters(in: .whitespacesAndNewlines),
                            template: template
                        )
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 460)
        .task {
            let initialModel = model
            let initialModelID = modelID
            let loaded = await Task.detached(priority: .userInitiated) {
                Database.shared.loadModelPresets()
            }.value
            guard !Task.isCancelled else { return }
            presets = loaded
            // A delayed preset response must not replace an ID the user typed.
            if model == initialModel, modelID == initialModelID,
               let preset = loaded.first(where: { $0.provider == model }) {
                modelID = preset.apiName
            }
        }
    }
}

// MARK: - Speakers Manager Sheet

/// Saved speakers: the roster the speaker strips offer, and who is "me".
struct SpeakersManagerSheet: View {
    @ObservedObject var store: FileStore
    let dismiss: () -> Void

    @State private var speakers: [Database.Speaker] = []
    @State private var newName: String = ""
    @State private var newIsSelf: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("저장된 화자").font(.headline)

            if speakers.isEmpty {
                Text("아직 저장된 화자가 없습니다.")
                    .foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(speakers) { sp in
                        HStack {
                            Image(systemName: sp.isSelf ? "person.fill.checkmark"
                                                        : "person")
                                .foregroundStyle(sp.isSelf ? .blue : .secondary)
                            Text(sp.name)
                            if sp.isSelf {
                                Text("나").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                Task {
                                    await store.deleteSpeaker(sp.id)
                                    speakers = Database.shared.savedSpeakers()
                                }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(minHeight: 160, maxHeight: 240)
            }

            Divider()
            HStack {
                IMETextField("새 화자 이름", text: $newName)
                    .textFieldStyle(.roundedBorder)
                Toggle("나", isOn: $newIsSelf)
                    .help("내 목소리 — 이 사람의 말은 오른쪽 말풍선으로 보입니다.")
                Button("추가") {
                    IMETextField.finishEditing()
                    let name = newName
                    let isSelf = newIsSelf
                    Task {
                        await store.addSpeaker(name: name, isSelf: isSelf)
                        newName = ""
                        newIsSelf = false
                        speakers = Database.shared.savedSpeakers()
                    }
                }.disabled(newName.isEmpty)
            }

            HStack {
                Spacer()
                Button("완료") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 420)
        .onAppear { speakers = Database.shared.savedSpeakers() }
    }
}

// MARK: - Edit Folder Sheet

private struct EditFolderSheet: View {
    let folder: FolderVM
    @ObservedObject var store: FileStore
    let dismiss: () -> Void

    @State private var name: String
    @State private var color: String
    @State private var icon: String

    init(folder: FolderVM, store: FileStore, dismiss: @escaping () -> Void) {
        self.folder = folder
        self.store = store
        self.dismiss = dismiss
        _name = State(initialValue: folder.name)
        _color = State(initialValue: folder.color ?? PLAUD_COLORS[0])
        _icon = State(initialValue: "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit folder").font(.headline)

            HStack {
                Text("Name").frame(width: 60, alignment: .leading)
                TextField("Folder name", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Color").foregroundStyle(.secondary).font(.caption)
                HStack(spacing: 10) {
                    ForEach(PLAUD_COLORS, id: \.self) { hex in
                        ColorSwatch(hex: hex, selected: hex == color) {
                            color = hex
                        }
                    }
                }
            }

            HStack {
                Text("Icon").frame(width: 60, alignment: .leading)
                TextField("iconfont_folder_speech (optional)", text: $icon)
                    .textFieldStyle(.roundedBorder)
                    .help("Plaud icon identifier; leave blank to keep current.")
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    Task {
                        await store.updateFolder(
                            folder.id,
                            name: name == folder.name ? nil : name,
                            color: color == folder.color ? nil : color,
                            icon: icon.isEmpty ? nil : icon
                        )
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 360)
    }
}

private struct ColorSwatch: View {
    let hex: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(hex: hex) ?? .gray)
                    .frame(width: 30, height: 30)
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(.white)
                        .font(.caption.bold())
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(.white.opacity(selected ? 0.6 : 0), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Audio Player

/// NSViewRepresentable wrapper around AVPlayerView so we can host AVKit
/// playback inside SwiftUI without using the unbundled SwiftPM-incompatible
/// `VideoPlayer` (which crashes with a demangling error in executable targets).
struct AudioPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = false
        view.showsFrameSteppingButtons = false
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
        }
    }
}

// MARK: - Color helper
//
// `Color(hex:)` now lives in `ColorHex.swift` as an internal extension so it is
// shared across the module instead of being fileprivate to this file.

/// Fetch evidence only for the selected recording. Opening this popover never
/// downloads audio; the user can opt in through the existing Load audio button.
private struct PassageBrowser: View {
    let lines: [RecordingUtterance]
    let query: String
    let expanded: [String]
    let hit: Database.SearchHit
    let fileID: String
    let title: String
    let player: AVPlayer?
    let copy: (String) -> Void
    @State private var hits: [RecordingUtterance.Passage]?
    @State private var cursor = 0
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Plaud 원문 · \(query)").font(.headline).lineLimit(2)
            if let hits, hits.indices.contains(cursor), lines.indices.contains(hits[cursor].range.upperBound) {
                let passage = hits[cursor]
                let index = passage.range.lowerBound
                let line = lines[index]
                HStack {
                    Text("\(passage.range == hit.semanticRange ? "의미 후보" : "일치 구간") \(cursor + 1) / \(hits.count)").monospacedDigit()
                    Spacer()
                    Button("이전") { cursor -= 1 }.disabled(cursor == 0)
                    Button("다음") { cursor += 1 }.disabled(cursor + 1 == hits.count)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(max(0, index - 1)...min(lines.count - 1, passage.range.upperBound + 1), id: \.self) { i in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(lines[i].timestamp)  \(lines[i].speaker ?? "")")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Text(lines[i].content).textSelection(.enabled)
                            }
                            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                            .background(passage.range.contains(i) ? Color.accentColor.opacity(0.12) : .clear,
                                        in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .frame(maxHeight: 300).id(index)
                HStack {
                    Button("\(line.timestamp)부터 재생") {
                        player?.seek(to: CMTime(value: Int64(max(0, line.start_time)), timescale: 1000),
                                     toleranceBefore: .zero, toleranceAfter: .zero)
                        player?.play()
                    }.disabled(player == nil)
                    Spacer()
                    Button(copied ? "복사됨" : "출처와 발화 복사") {
                        copy(passage.citation(in: lines, fileID: fileID, title: title))
                        copied = true
                    }
                }
                if player == nil {
                    Text("오디오를 들으려면 먼저 Load audio를 누르세요.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if hits == nil {
                ProgressView().controlSize(.small)
            } else {
                Text(hit.semanticKind == "summary" ? "의미 후보의 출처는 Plaud 요약입니다. 직접 인용하기 전에 전사를 확인하세요." : "전사에서 일치하는 발화를 찾지 못했습니다. 제목이나 Plaud 요약도 확인하세요.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16).frame(width: 440)
        .onChange(of: cursor) { _, _ in copied = false }
        .task(id: lines) {
            hits = nil
            let result = await Task.detached(priority: .userInitiated) { [lines, query, expanded, hit] in
                RecordingUtterance.matches(in: lines, query: RecordingQuery(query),
                                            expanded: expanded, semantic: hit.semanticRange)
            }.value
            guard !Task.isCancelled else { return }
            let literal = result.indices.max { result[$0].coverage < result[$1].coverage } ?? 0
            cursor = hit.tier == .semantic ? (result.firstIndex { $0.range == hit.semanticRange } ?? literal) : literal
            hits = result
        }
    }
}
