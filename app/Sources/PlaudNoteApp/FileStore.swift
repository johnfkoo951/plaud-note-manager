import AppKit
import Combine
import Foundation

/// Snapshot of Plaud credential health, mirroring the JSON emitted by
/// `plaud auth --json`. All fields are optional/tolerant so a partial or
/// malformed payload still decodes into *something* the UI can render.
struct AuthStatus: Codable, Equatable {
    var configured: Bool
    var state: String  // valid | expiring | expired | unconfigured | unknown
    var workspaceID: String?
    var memberID: String?
    var role: String?
    var issuedAt: Int?
    var expiresAt: Int?
    var secondsRemaining: Int?
    var remainingHuman: String?
    var liveOK: Bool?
    var liveState: String?
    /// Renewal readiness: ready | expiring | expired | disabled |
    /// not_bootstrapped | store_unavailable.
    var autoRefresh: String?
    /// When the *refresh* token itself dies (epoch s) — the re-bootstrap horizon.
    var refreshExpiresAt: Int?
    var detail: String
    /// The app's Plaud login (fixed 30-day account session):
    /// valid | expiring | expired | unknown | missing. Older CLIs omit these.
    var accountSessionState: String? = nil
    var accountSessionExpiresAt: Int? = nil
    /// app_mint | web_page | browser_import | curl | legacy
    var credentialSource: String? = nil
    /// Sign in again before the account session runs out.
    var reauthRecommended: Bool? = nil
    /// The renewal family nears its fixed end while the login can still mint.
    var proactiveMintDue: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case configured
        case state
        case workspaceID = "workspace_id"
        case memberID = "member_id"
        case role
        case issuedAt = "issued_at"
        case expiresAt = "expires_at"
        case secondsRemaining = "seconds_remaining"
        case remainingHuman = "remaining_human"
        case liveOK = "live_ok"
        case liveState = "live_state"
        case autoRefresh = "auto_refresh"
        case refreshExpiresAt = "refresh_expires_at"
        case detail
        case accountSessionState = "account_session_state"
        case accountSessionExpiresAt = "account_session_expires_at"
        case credentialSource = "credential_source"
        case reauthRecommended = "reauth_recommended"
        case proactiveMintDue = "proactive_mint_due"
    }

    /// True when the CLI can renew the token headlessly (no browser needed).
    var autoRefreshReady: Bool {
        autoRefresh == "ready" || autoRefresh == "expiring"
    }

    /// Fallback used when the CLI output can't be decoded — keeps the indicator
    /// alive (gray "unknown") instead of crashing or vanishing.
    static func unknown(detail: String) -> AuthStatus {
        AuthStatus(
            configured: false,
            state: "unknown",
            workspaceID: nil,
            memberID: nil,
            role: nil,
            issuedAt: nil,
            expiresAt: nil,
            secondsRemaining: nil,
            remainingHuman: nil,
            liveOK: nil,
            autoRefresh: nil,
            refreshExpiresAt: nil,
            detail: detail
        )
    }
}

/// Single-flight auth repair state.  WebKit is mounted only during
/// ``webSession`` so it cannot compete with Keychain during normal operation.
enum AuthRecoveryPhase: Equatable {
    case idle
    case webSession
    case verifying
    case needsInteractive
}

/// Builds positional tag commands with an explicit option terminator. Tags
/// such as `-topic` and `--topic` are user data, not Typer options.
enum PlaudTagCommandArguments {
    static func add(fileID: String, tag: String) -> [String] {
        ["tag-add", fileID, "--", tag]
    }

    static func remove(fileID: String, tag: String) -> [String] {
        ["tag-remove", fileID, "--", tag]
    }
}

/// One line for the classify preview when the LLM assist was needed but
/// failed, was unavailable, or was skipped after an earlier failure.
enum ClassifyLLMNotice {
    static func line(for plans: [FileStore.ClassifyPlan]) -> String? {
        let failed = plans.filter(\.llmFailed)
        guard !failed.isEmpty else { return nil }
        let reason = failed.lazy.map { FailureText.oneLine($0.llmError) }.first { !$0.isEmpty }
        return "LLM 보조 실패 \(failed.count)건" + (reason.map { " — \($0)" } ?? "")
    }
}

@MainActor
final class FileStore: ObservableObject {
    /// The full library (trash included) loaded once from SQLite.
    /// Filename search filters this synchronously. Content search uses the
    /// same membership rules before querying the local index off-main.
    private var masterFiles: [Database.MasterFile] = []
    var recordingActivities: [String: [String]] {
        RecordingActivity.snapshot(dual: dualRunningIDs, metadata: metadataGeneratingIDs,
                                   meeting: meetingNoteGeneratingIDs, vault: vaultSendingIDs,
                                   transcribing: transcribingIDs, relabeling: plaudRelabelingIDs,
                                   fetching: pendingDetailFetch, summaryKeys: summarizingKeys)
    }

    @Published var files: [PlaudFileVM] = []
    @Published var folders: [FolderVM] = []
    /// Distinct tags with file counts, refreshed in `reload()`. Drives the
    /// sidebar Tags section.
    @Published var tagCounts: [(tag: String, count: Int)] = []
    /// Tags pinned to the top of the Tags section (config.json `pinned_tags`).
    @Published var pinnedTags: [String] = []
    @Published var categoryCounts = CategoryCounts()
    @Published var cacheStatus: (total: Int, cached: Int) = (0, 0)
    // didSet sees the new value, unlike a @Published sink (willSet).
    @Published var sidebar: SidebarItem = .allFiles {
        didSet { if sidebar != oldValue { refreshFilter() } }
    }
    @Published var search: String = "" {
        didSet { if search != oldValue { semanticActive = false; refreshFilter() } }
    }
    @Published var usageStages: Set<UsageStage> = [] {
        didSet { if usageStages != oldValue { refreshFilter() } }
    }
    @Published var contentSearchScope: Bool = false {
        didSet { if contentSearchScope != oldValue { semanticActive = false; refreshFilter() } }
    }
    @Published var useSearchGlossary = true {
        didSet { if oldValue != useSearchGlossary { refreshFilter() } }
    }
    @Published private(set) var semanticActive = false
    @Published private(set) var semanticIndexing = false
    @Published private(set) var searchNotice: String?
    @Published private(set) var indexNotice: String?
    @Published private(set) var searchExpansions: [String] = []
    private var synonyms: [String: [String]] = [:]
    private var glossaryGeneration = 0
    private var activeGlossary: [String: [String]] { useSearchGlossary ? synonyms : [:] }
    static let searchPageSize = 200
    private var searchLimit = FileStore.searchPageSize
    @Published private(set) var contentSearchHasMore = false
    /// FTS hit file ids in RELEVANCE order (best match first). Empty when not
    /// in content-search mode or the query is blank. Drives both the filter
    /// (which rows are visible) and the order (rank, not date).
    @Published var contentSearchHits: [String] = []
    /// file_id -> snippet (with « » around the matched span) for the matched
    /// rows. Only populated in content-search mode.
    @Published private(set) var contentMatches: [String: Database.SearchHit] = [:]
    @Published private(set) var showingFilenameSuggestions = false
    /// Includes the debounce interval and the off-main SQLite read.
    @Published var contentSearchRunning: Bool = false
    /// The query the current `contentSearchHits` correspond to — used by the
    /// empty-state copy so it shows the term that returned nothing.
    @Published var contentSearchQuery: String = ""
    @Published var selectedID: String?
    /// List column layout (목록 / 달력). Entering the calendar pages it to
    /// the selected recording's month.
    @Published var libraryMode: LibraryMode = LibraryMode.stored {
        didSet {
            UserDefaults.standard.set(libraryMode.rawValue, forKey: LibraryMode.defaultsKey)
            if libraryMode == .calendar, oldValue != .calendar { alignCalendarWithSelection() }
        }
    }
    /// First day of the month the calendar shows (nil until first opened).
    @Published var calendarMonth: CalendarDay?
    /// Days picked in the calendar (⌘ / ⇧ multi-select); empty = the whole
    /// month on screen is listed.
    @Published var calendarSelection = CalendarSelection()
    /// Set by deep links so the list scrolls the revealed row into view.
    @Published var revealRequest: RevealRequest?
    /// User-facing problem with an incoming `plaudnote://` link.
    @Published var deepLinkNotice: String?
    /// A link that arrived before the first library load (cold launch).
    private var pendingDeepLink: RecordingLink?
    private var libraryLoaded = false
    @Published var content: FileContentVM?
    @Published var noteMetadata: NoteMetadataVM?
    /// Dual-transcribe pipeline state of the selected recording (nil = unmarked).
    @Published var dualState: DualStateVM?
    /// Content-reuse marks of the selected recording.
    @Published var reuseMarks: [ReuseMarkVM] = []
    /// Dual final artifacts (cross-analyzed transcript + summary) of the
    /// selected recording — drives the Source › Final tab.
    @Published var integratedContent: IntegratedContentVM?
    /// Recordings with a `plaud dual` stage running (drives the ⚡ spinner).
    @Published var dualRunningIDs: Set<String> = []

    /// ElevenLabs STT credit balance for the library-overview indicator.
    struct ElevenLabsStatus: Decodable, Equatable {
        let status: String
        var tier: String?
        var remaining: Int?
        var limit: Int?
        var resetAt: Int?

        enum CodingKeys: String, CodingKey {
            case status, tier, remaining, limit
            case resetAt = "reset_at"
        }
    }

    @Published var elevenLabs: ElevenLabsStatus?
    private var elevenLabsFetchedAt: Date?

    /// Fetch the ElevenLabs balance, throttled to every 30 min — it's a
    /// passive indicator, not something worth an API call per sync. Pass
    /// force after transcription runs, which actually spend credits.
    func refreshElevenLabs(force: Bool = false) async {
        if !force, let at = elevenLabsFetchedAt,
           Date().timeIntervalSince(at) < 1800 { return }
        elevenLabsFetchedAt = Date()
        let output = await runPlaudOutput(
            args: ["elevenlabs-status", "--json"], showError: false
        )
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8), !data.isEmpty,
              let decoded = try? JSONDecoder().decode(ElevenLabsStatus.self, from: data)
        else { return }
        elevenLabs = decoded
    }
    @Published var isSyncing: Bool = false
    @Published var lastSyncedAt: Date?
    @Published var deepSyncRunning: Bool = false
    @Published var lastCommandError: String?
    /// Latest Plaud credential health, refreshed at launch, after each sync,
    /// and on app activation. Drives the toolbar auth-status indicator.
    @Published var auth: AuthStatus?
    /// True while `plaud ws-refresh` mints a fresh token headlessly (drives
    /// the popover's Refresh Token button spinner).
    @Published var refreshingWorkspaceToken: Bool = false
    /// True while `refreshAuthCredentials()` parses the copied Plaud cURL and
    /// replaces the Keychain credential bundle. Drives auth UI spinners and disabled
    /// state.
    @Published var refreshingAuth = false
    /// Outcome metadata for the most recent manual cURL import. A valid access
    /// token and durable automatic renewal are separate facts; the auth sheet
    /// uses these fields to avoid claiming "one-time setup" when Chrome's
    /// rotating workspace token could not be captured.
    @Published private(set) var lastCurlImportAutoRefreshArmed: Bool?
    @Published private(set) var lastCurlImportDetail: String?
    /// Password-free fallback through the app's persistent Plaud Web session.
    @Published var authRecoveryPhase: AuthRecoveryPhase = .idle
    @Published var authRecoveryRequestID: Int = 0
    @Published var authRecoveryStatus: String?
    @Published var interactiveLoginActive = false
    let plaudLoginWindow = PlaudLoginWindowController()
    /// One automatic attempt per rejected access-token generation. A healthy
    /// replacement clears this in `selfHealAuthIfNeeded`.
    var selfHealCredentialIssuedAt: Int?
    var authMissingSessionGeneration: Int?
    var authPromptedGeneration: Int?
    var authRecoveryRetryAfter: Date?
    var authStatusRequestID: UInt64 = 0
    /// Refresh-family end we already tried to replace with a proactive mint.
    var proactiveMintHorizon: Int?
    /// Last time the app login's horizon (`pld_urt` expiry) was reported.
    var accountSessionReportedAt: Date?
    /// Silent recovery should renew the login's account token before minting.
    var authRecoveryRefreshAccountFirst = false
    /// `pld_ut` expiry as last read from the login WebView's cookies.
    var accountTokenEnd: Int?
    var accountTokenCheckedAt: Date?
    var accountTokenRenewalAttemptedAt: Date?
    /// Silent recoveries that asked for sign-in while the login was on record.
    var silentNeedsLoginStrikes = 0

    private var lastSyncAttempt: Date?
    private var cacheSyncRetryAfter: Date?
    @Published var cacheSyncNotice: String?
    private var cloudSyncTimer: Timer?
    private var cloudSyncInterval: TimeInterval = 30
    private var cancellables: Set<AnyCancellable> = []
    private var lifecycleObservers: [NSObjectProtocol] = []
    /// File IDs with an in-flight `detail` fetch. Published so the detail
    /// pane can distinguish "loading" from "fetch finished with nothing".
    @Published private(set) var pendingDetailFetch: Set<String> = []
    /// Generation counter to coalesce bursts of reload requests: only the
    /// latest off-main fetch is allowed to publish its results.
    private var reloadGeneration: UInt64 = 0
    private var reloadInFlight = false
    private var reloadRequested = false
    @Published private(set) var contentRevision: UInt64 = 0
    private var loadedContentID: String?
    /// Same coalescing trick for detail loads: a fast arrow-key walk down the
    /// list fires one load per row, and only the newest may publish.
    private var contentGeneration: UInt64 = 0

    /// Lowercased names of speakers flagged `is_self`, refreshed once per
    /// `reload()`. Read by the transcript renderer instead of hitting SQLite
    /// per bubble.
    @Published var selfSpeakerNames: [String] = []

    /// Pipeline stage of the current selection (Integrated > Transcribed >
    /// Cached > New). Derived off-main in `loadContent` — deriving it inside
    /// the detail view's body meant a `data/integrated/` directory scan plus
    /// two queries on every publish.
    @Published var selectedStage: PipelineStage = .new
    /// Generation token guarding content search: a slow earlier query can't
    /// overwrite a newer one's results.
    private var contentSearchGeneration: UInt64 = 0
    /// Pending debounce task for content search (cancelled on each keystroke).
    private var contentSearchDebounce: Task<Void, Never>?

    var selectedFile: PlaudFileVM? { files.first { $0.id == selectedID } }

    private struct CommandResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String

        var ok: Bool { exitCode == 0 }

        var mentionsAuth: Bool {
            let text = (stderr + stdout).lowercased()
            return ["workspace token expired", "plaud auth expired", "-419", "-420",
                    "missing plaud credentials", "unauthorized"].contains { text.contains($0) }
        }

        var failureMessage: String {
            let rawBody = [stderr, stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? "No output"
            let body = Self.conciseBody(from: rawBody)
            return "Exit \(exitCode): \(body)"
        }

        private static func conciseBody(from raw: String) -> String {
            let cleaned = stripANSI(raw)
            let lines = cleaned
                .components(separatedBy: .newlines)
                .map { trimTraceLine($0) }
                .filter { !$0.isEmpty }
            if cleaned.localizedCaseInsensitiveContains("workspace token expired") {
                // Static context — can't check autoRefreshReady here, so point at
                // the popover, which offers whichever renewal path is available.
                return "Plaud auth expired. Use the toolbar auth button to renew, then retry."
            }

            if cleaned.localizedCaseInsensitiveContains("traceback")
                || cleaned.localizedCaseInsensitiveContains("most recent call last") {
                if let explicit = lines.reversed().first(where: isUsefulErrorLine) {
                    return explicit
                }
                if cleaned.contains("httpx") || cleaned.contains("httpcore") {
                    return "Plaud network request failed. Check your internet connection or Plaud session, then retry."
                }
                return lines.suffix(4).joined(separator: "\n")
            }

            let body = lines.joined(separator: "\n")
            if body.count <= 1200 { return body }
            return String(body.prefix(1200)) + "\n…"
        }

        private static func isUsefulErrorLine(_ line: String) -> Bool {
            let lower = line.lowercased()
            if lower.contains("plaud network error")
                || lower.contains("plaud content network error")
                || lower.contains("plaud audio network error")
                || lower.contains("plaud http")
                || lower.contains("plaud api error")
                || lower.contains("missing plaud credentials") {
                return true
            }
            return line.range(
                of: #"([A-Za-z_][A-Za-z0-9_.]*(Error|Exception|Timeout)):"#,
                options: .regularExpression
            ) != nil
        }

        private static func trimTraceLine(_ line: String) -> String {
            line
                .replacingOccurrences(of: "│", with: " ")
                .replacingOccurrences(of: "┃", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private static func stripANSI(_ text: String) -> String {
            let pattern = #"\u{001B}\[[0-?]*[ -/]*[@-~]"#
            guard let regex = try? NSRegularExpression(pattern: pattern) else {
                return text
            }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return regex.stringByReplacingMatches(
                in: text,
                options: [],
                range: range,
                withTemplate: ""
            )
        }
    }

    typealias ContentLookup = @Sendable (String, [String], Int) -> [Database.SearchHit]
    private let lookup: ContentLookup

    /// A library snapshot can be filtered without starting watchers or cloud sync.
    init(masterFiles: [Database.MasterFile], lookup: @escaping ContentLookup) {
        self.masterFiles = masterFiles
        self.lookup = lookup
        applyFilter()
    }

    convenience init() {
        self.init(masterFiles: []) { query, ids, limit in
            Database.shared.searchContent(query, fileIDs: ids, limit: limit)
        }
        DatabaseWatcher.shared.start()
        reload()
        Task { await refreshSearchGlossary() }

        // Debounce DB-change ticks so a burst of rapid CLI writes (sync,
        // relabel, classify…) coalesces into a single reload instead of one
        // full re-query per WAL touch.
        NotificationCenter.default.publisher(for: .plaudDBChanged)
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.templatesMayHaveChanged()
                Task { @MainActor in await self?.refreshSearchGlossary() }
                Task { @MainActor in await self?.sync(showError: false) }
            }
            .store(in: &cancellables)

        $selectedID
            .removeDuplicates()
            .sink { [weak self] id in
                if let self { RecordingLinkBoard.shared.activeStore = self }
                self?.loadContent(for: id)
                // Opening a recording marks it seen (read-state dot flips
                // green -> gray without waiting for a DB-watcher reload).
                if let id { self?.markSeen(id) }
            }
            .store(in: &cancellables)

        registerLifecycleObservers()
        // Show the auth indicator immediately at launch with a cheap offline
        // check, before the (slower, network-bound) initial sync finishes.
        Task { await refreshAuth() }
        Task { await sync(showError: false) }
        startCloudPolling(every: 30)
    }

    deinit {
        cloudSyncTimer?.invalidate()
        let center = NotificationCenter.default
        for observer in lifecycleObservers {
            center.removeObserver(observer)
        }
    }

    /// Suspend the cloud-sync poll while the app is in the background and
    /// resume it on activation, so the 30s network poll doesn't run forever.
    private func registerLifecycleObservers() {
        guard lifecycleObservers.isEmpty else { return }
        let center = NotificationCenter.default
        lifecycleObservers.append(
            center.addObserver(forName: NSApplication.didResignActiveNotification,
                               object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stopCloudPolling() }
            }
        )
        lifecycleObservers.append(
            center.addObserver(forName: NSApplication.didBecomeActiveNotification,
                               object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.startCloudPolling(every: self?.cloudSyncInterval ?? 30) }
            }
        )
    }

    func startCloudPolling(every seconds: TimeInterval) {
        cloudSyncInterval = seconds
        cloudSyncTimer?.invalidate()
        let t = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.sync(showError: false) }
        }
        RunLoop.main.add(t, forMode: .common)
        cloudSyncTimer = t
    }

    func stopCloudPolling() {
        cloudSyncTimer?.invalidate()
        cloudSyncTimer = nil
    }

    /// Refresh all list/count state from SQLite.
    ///
    /// The blocking SQLite queries run on a detached background task; only the
    /// resulting value-type snapshots are published back on the main actor, so
    /// SwiftUI updates stay safe and the main thread never stalls on a full
    /// query. Bursts of reload requests are coalesced via `reloadGeneration` —
    /// only the most recent fetch is allowed to publish, collapsing a flurry of
    /// `.plaudDBChanged` ticks into one visible update.
    ///
    /// Ordering note: callers that mutate SQLite first (e.g. `assignFolder` ->
    /// `writeFileFolders`) complete their synchronous write before invoking
    /// `reload()`, so the off-main read launched here always observes that
    /// committed write — the optimistic update is never raced away.
    func reload() {
        guard !reloadInFlight else {
            reloadRequested = true
            return
        }
        reloadInFlight = true
        reloadGeneration &+= 1
        let generation = reloadGeneration
        let selectedID = self.selectedID

        Task.detached(priority: .userInitiated) { [weak self] in
            let master = Database.shared.masterFiles()
            let folders = Database.shared.folders()
            let tagCounts = Database.shared.tagCounts()
            let pinnedTags = Database.shared.loadAppConfig().pinnedTags
            let categoryCounts = Database.shared.categoryCounts()
            let cacheStatus = Database.shared.contentCacheStatus()
            // Self-speaker names are hoisted out of the transcript render
            // path: `TranscriptBubbleList` used to re-query `speakers` once
            // per bubble (~1,400 locked SQLite reads for a 1h20m recording,
            // every single body evaluation).
            let selfNames = Database.shared.savedSpeakers()
                .filter(\.isSelf)
                .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }

            guard let strongSelf = self else { return }
            await MainActor.run {
                guard generation == strongSelf.reloadGeneration else { return }
                strongSelf.masterFiles = master
                if strongSelf.folders != folders { strongSelf.folders = folders }
                if !strongSelf.tagCounts.elementsEqual(tagCounts, by: {
                    $0.tag == $1.tag && $0.count == $1.count
                }) { strongSelf.tagCounts = tagCounts }
                if strongSelf.pinnedTags != pinnedTags { strongSelf.pinnedTags = pinnedTags }
                if strongSelf.categoryCounts != categoryCounts { strongSelf.categoryCounts = categoryCounts }
                if strongSelf.cacheStatus != cacheStatus { strongSelf.cacheStatus = cacheStatus }
                // Re-derive the visible list against the freshly-loaded master
                // set using the *current* sidebar/search.
                // A sync tick must not reload a model or interrupt an explicit search.
                if strongSelf.semanticActive { strongSelf.applyFilter() }
                else { strongSelf.refreshFilter(resetLimit: false) }
                strongSelf.libraryLoaded = true
                if let link = strongSelf.pendingDeepLink {
                    strongSelf.pendingDeepLink = nil
                    strongSelf.open(link)
                }
                if strongSelf.selfSpeakerNames != selfNames { strongSelf.selfSpeakerNames = selfNames }
                strongSelf.reloadInFlight = false
                if strongSelf.reloadRequested {
                    strongSelf.reloadRequested = false
                    strongSelf.reload()
                }
                if let id = selectedID, id == strongSelf.selectedID {
                    strongSelf.loadContent(for: id)
                    // Covers the launch race where a file is selected before
                    // the first master load lands (no-op once seen).
                    strongSelf.markSeen(id)
                }
            }
        }
    }

    /// Resolve both search modes against the same in-memory sidebar scope.
    private func applyFilter() {
        let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)

        // Content-search mode: when scope = 전체내용 and there's a non-empty
        // query, the visible set + ORDER come from the FTS hit list (relevance
        // ranked) — NOT the filename substring + date sort. The sidebar
        // selection still narrows the result (search-within-selection).
        let contentMode = contentSearchScope && !trimmed.isEmpty
        if contentMode {
            if showingFilenameSuggestions { showingFilenameSuggestions = false }
            // Never leave another query's rows actionable during debounce.
            guard trimmed == contentSearchQuery else {
                if !files.isEmpty { files = [] }
                return
            }
            // Order by FTS relevance (hit order), narrowing within the current
            // sidebar selection. Files not in the local master set (uncached /
            // unindexed) are skipped — they can't be shown.
            let byID = Dictionary(masterFiles.map { ($0.id, $0) },
                                  uniquingKeysWith: { a, _ in a })
            let result = contentSearchHits.compactMap { id -> PlaudFileVM? in
                guard let item = byID[id],
                      matchesSidebar(item.file, folderIDs: item.folderIDs,
                                     sidebar: sidebar, searching: true)
                else { return nil }
                return item.file
            }
            if files != result { files = result }
            return
        }

        let scoped = masterFiles.compactMap { item in
            matchesSidebar(item.file, folderIDs: item.folderIDs, sidebar: sidebar,
                           searching: !trimmed.isEmpty) ? item.file : nil
        }
        let result = trimmed.isEmpty ? (files: scoped, suggested: false)
            : RecordingQuery(trimmed, aliases: activeGlossary).filenames(in: scoped)
        if showingFilenameSuggestions != result.suggested { showingFilenameSuggestions = result.suggested }
        if files != result.files { files = result.files }
    }

    /// Whether a file matches the sidebar selection. Shared by the normal and
    /// content-search filter paths. Archived recordings only pass where
    /// `ArchiveVisibility` lets them (Archive, Trash, a search, 사용 완료).
    private func matchesSidebar(_ file: PlaudFileVM, folderIDs: Set<String>,
                                sidebar: SidebarItem, searching: Bool) -> Bool {
        guard UsageStage.matches(file.usageStatus, selection: usageStages) else { return false }
        guard ArchiveVisibility.shows(isArchived: ArchiveVisibility.isArchived(file.usageStatus),
                                      in: sidebar, stageFilter: usageStages,
                                      searching: searching) else { return false }
        switch sidebar {
        case .allFiles:
            return !file.isTrash
        case .unfiled:
            return !file.isTrash && folderIDs.isEmpty
        case .starred:
            return !file.isTrash && file.starred
        case .trash:
            return file.isTrash
        case .archive:
            return !file.isTrash
        case .folder(let id):
            return !file.isTrash && folderIDs.contains(id)
        case .tag(let tag):
            return !file.isTrash && file.allTags.contains(tag)
        case .tagPrefix(let prefix):
            // Parent node: equal to the prefix OR a `prefix/...` descendant.
            return !file.isTrash && file.allTags.contains {
                $0 == prefix || $0.hasPrefix(prefix + "/")
            }
        }
    }

    func refreshSearchGlossary() async {
        glossaryGeneration += 1
        let generation = glossaryGeneration
        let output = await runPlaudOutput(args: ["search-glossary"], timeout: 15, showError: false)
        guard generation == glossaryGeneration else { return }
        let next = PlaudJSON.decode([String: [String]].self, from: output) ?? [:]
        guard next != synonyms else { return }
        synonyms = next
        if useSearchGlossary && !search.isEmpty { refreshFilter() }
    }

    func toggleSemanticSearch() {
        guard contentSearchScope, !RecordingQuery(search).terms.isEmpty else { return }
        semanticActive.toggle()
        refreshFilter()
    }

    func updateSemanticIndex() async {
        guard !semanticIndexing else { return }
        semanticIndexing = true
        indexNotice = nil
        defer { semanticIndexing = false }
        struct Report: Decodable { let total: Int?; let indexed: Int?; let warning: String? }
        let output = await runPlaudOutput(args: ["search-index", "--json"], showError: false)
        let report = PlaudJSON.decode(Report.self, from: output)
        guard let total = report?.total, let updated = report?.indexed else {
            indexNotice = report?.warning ?? "의미 색인을 갱신하지 못했습니다."
            return
        }
        indexNotice = "의미 색인 \(total)건 · \(updated)건 갱신"
        if semanticActive { refreshFilter(resetLimit: false) }
    }

    func showMoreSearchResults() {
        guard contentSearchHasMore, !contentSearchRunning else { return }
        searchLimit += Self.searchPageSize
        refreshFilter(resetLimit: false)
    }

    /// A filter change invalidates the SQL scope just like a new keystroke.
    /// Keep expanded pages across DB refreshes, but not across new searches.
    private func refreshFilter(resetLimit: Bool = true) {
        contentSearchDebounce?.cancel()
        contentSearchGeneration &+= 1
        if resetLimit { searchLimit = Self.searchPageSize }
        let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let expansions = RecordingQuery(trimmed, aliases: activeGlossary).expanded
        if searchExpansions != expansions { searchExpansions = expansions }
        if searchNotice != nil { searchNotice = nil }
        guard contentSearchScope, !trimmed.isEmpty else {
            if contentSearchRunning || !contentSearchQuery.isEmpty {
                contentSearchHits = []
                contentMatches = [:]
                contentSearchQuery = ""
                contentSearchRunning = false
                contentSearchHasMore = false
            }
            applyFilter()
            return
        }

        contentSearchRunning = true
        applyFilter()
        let generation = contentSearchGeneration
        contentSearchDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            await self?.runContentSearch(query: trimmed, generation: generation)
        }
    }

    private func runContentSearch(query: String, generation: UInt64) async {
        let ids = masterFiles.compactMap { item in
            matchesSidebar(item.file, folderIDs: item.folderIDs, sidebar: sidebar,
                           searching: true) ? item.id : nil
        }
        let limit = searchLimit
        let request = SearchRequest(query: query, ids: ids, limit: limit + 1,
                                    semantic: semanticActive, expand: useSearchGlossary)
        var response: SearchResponse?
        let advanced = semanticActive || !searchExpansions.isEmpty
        if advanced, let data = try? JSONEncoder().encode(request) {
            let output = await runPlaudOutput(args: ["search-app"],
                stdin: String(decoding: data, as: UTF8.self), timeout: 60, showError: false)
            guard generation == contentSearchGeneration else { return }
            response = PlaudJSON.decode(SearchResponse.self, from: output)
        }
        let hits: [Database.SearchHit]
        if let response {
            hits = response.hits.map(\.native)
            searchExpansions = response.expanded
            searchNotice = response.notice
        } else {
            hits = await Task.detached(priority: .userInitiated) { [lookup] in
                lookup(query, ids, limit + 1)
            }.value
            guard generation == contentSearchGeneration else { return }
            if advanced { searchNotice = "확장 검색 실패 · 일반 검색 결과만 표시합니다." }
        }

        let page = hits.prefix(limit)
        contentSearchHasMore = hits.count > limit
        contentSearchHits = page.map(\.fileID)
        contentMatches = Dictionary(page.map { ($0.fileID, $0) },
                                     uniquingKeysWith: { first, _ in first })
        contentSearchQuery = query
        contentSearchRunning = false
        applyFilter()
    }

    func sync(showError: Bool = true) async {
        guard !isSyncing else { return }
        // Activation and timer ticks can arrive together. Manual sync always
        // runs; passive refreshes share a 30-second cooldown.
        if !showError, let attempted = lastSyncAttempt,
           Date().timeIntervalSince(attempted) < 30 { return }
        lastSyncAttempt = Date()
        isSyncing = true
        defer { isSyncing = false }
        var result = await executePlaud(args: ["sync"])
        if !result.ok {
            // Inspect this command's result, never a previous UI alert. Even
            // quiet/background failures must refresh the auth indicator.
            await refreshAuth()
            if result.mentionsAuth && auth?.state == "valid" {
                result = await executePlaud(args: ["sync"])
            }
        }
        guard result.ok else {
            if showError { lastCommandError = result.failureMessage }
            reload()
            return
        }
        lastSyncedAt = Date()
        reload()
        await refreshAuth()
        Task { await self.refreshElevenLabs() }
        // Backfill only when uncached recordings exist; a warm library must
        // not start another Python/AI job on every automatic poll.
        let currentCache = await Task.detached(priority: .utility) {
            Database.shared.contentCacheStatus()
        }.value
        if !deepSyncRunning, currentCache.cached < currentCache.total {
            Task { await self.deepSync(showError: false) }
        }
    }

    func refreshAuth(live: Bool = false) async {
        await reportAccountSessionHorizonIfNeeded()
        authStatusRequestID &+= 1
        let requestID = authStatusRequestID
        var args = ["auth", "--json"]
        if live { args.append("--live") }
        let output = await runPlaudOutput(args: args, showError: false)
        guard requestID == authStatusRequestID else { return }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8), !data.isEmpty else {
            auth = AuthStatus.unknown(detail: "No output from plaud auth.")
            return
        }
        if let decoded = try? JSONDecoder().decode(AuthStatus.self, from: data) {
            auth = decoded
            await selfHealAuthIfNeeded(decoded)
        } else {
            auth = AuthStatus.unknown(
                detail: "Could not read auth status from Plaud CLI."
            )
        }
    }

    /// Minimal shape of `plaud refresh-auth --json`'s output. The credential
    /// itself is *never* in this payload — the command writes it straight to
    /// macOS Keychain after parsing the copied Plaud cURL.
    private struct RefreshAuthResult: Decodable {
        let status: String
        let detail: String?
        let autoRefreshArmed: Bool?
        let autoRefreshDetail: String?

        enum CodingKeys: String, CodingKey {
            case status
            case detail
            case autoRefreshArmed = "auto_refresh_armed"
            case autoRefreshDetail = "auto_refresh_detail"
        }
    }

    /// Refresh Plaud credentials from a Plaud API cURL. When `curlText` is nil,
    /// the CLI falls back to the macOS pasteboard for the lightweight toolbar
    /// flow. The full in-app auth sheet passes pasted text directly via stdin,
    /// so the user never needs to run terminal commands.
    ///
    /// On success we re-run a *live* `refreshAuth()` so the toolbar indicator
    /// reflects the new token, and a `sync()` so the library picks up anything
    /// that was previously blocked on auth. The token/cookie are never surfaced
    /// — we only read the `status`/`detail` fields the command prints.
    @discardableResult
    func refreshAuthCredentials(curlText: String? = nil) async -> Bool {
        guard !interactiveLoginActive else {
            lastCommandError = "열린 로그인 창을 먼저 닫은 뒤 cURL을 가져와 주세요."
            return false
        }
        guard !refreshingAuth else { return false }
        refreshingAuth = true
        authStatusRequestID &+= 1
        lastCurlImportAutoRefreshArmed = nil
        lastCurlImportDetail = nil
        defer { refreshingAuth = false }

        let cleanCurl = curlText?.trimmingCharacters(in: .whitespacesAndNewlines)
        var args = ["refresh-auth", "--json", "--validate-live"]
        let stdinText: String?
        if let cleanCurl, !cleanCurl.isEmpty {
            args.append("--stdin")
            stdinText = cleanCurl
        } else {
            stdinText = nil
        }

        let output = await runPlaudOutput(
            args: args,
            stdin: stdinText,
            timeout: 20,
            showError: false
        )
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let data = trimmed.data(using: .utf8), !data.isEmpty,
              let result = try? JSONDecoder().decode(RefreshAuthResult.self, from: data)
        else {
            lastCommandError = trimmed.isEmpty
                ? "인증 갱신에 실패했습니다 — Plaud CLI에서 응답이 없습니다."
                : "인증 갱신 응답을 해석하지 못했습니다: \(trimmed.prefix(200))"
            return false
        }

        let detail = result.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let detailOrNil = (detail?.isEmpty ?? true) ? nil : detail
        lastCurlImportAutoRefreshArmed = result.autoRefreshArmed
        let refreshDetail = result.autoRefreshDetail?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        lastCurlImportDetail = (refreshDetail?.isEmpty == false) ? refreshDetail : nil

        switch result.status {
        case "ok":
            lastCommandError = nil
            // Import already validated access. Do not make authentication wait
            // for another network probe and a full library sync.
            await refreshAuth()
            Task { await self.sync(showError: false) }
            return true
        case "live_check_unavailable":
            // Validate-before-write keeps the previous Keychain generation
            // intact when the network cannot prove the pasted candidate.
            await refreshAuth(live: false)
            lastCommandError = detailOrNil
                ?? "Plaud 연결을 검증하지 못해 새 자격증명을 저장하지 않았습니다. 네트워크를 확인해주세요."
            return false
        case "live_auth_failed":
            // Validate-before-write leaves the previous Keychain item unchanged.
            lastCommandError = detailOrNil
                ?? "Plaud가 복사한 인증 정보를 거부했습니다. 최신 cURL을 다시 복사해주세요."
            return false
        case "clipboard_empty":
            lastCommandError = detailOrNil
                ?? "Plaud API 요청을 cURL로 복사한 뒤 다시 눌러주세요."
            return false
        case "pbpaste_missing":
            lastCommandError = detailOrNil
                ?? "macOS 클립보드를 읽을 수 없습니다. 인증 창에 Plaud cURL을 직접 붙여넣어 주세요."
            return false
        default:
            // invalid_curl | anything else.
            let suffix = detailOrNil.map { " — \($0)" } ?? ""
            lastCommandError = "인증 갱신에 실패했습니다 (\(result.status))\(suffix)"
            return false
        }
    }

    @Published var classifyRunning: Bool = false
    @Published var classifyResult: String?
    /// Decoded dry-run plans driving the preview sheet (nil = sheet closed).
    @Published var classifyPlans: [ClassifyPlan]?
    /// "LLM 보조 실패 N건 — <reason>" for the last dry run, counted over every
    /// row — including the ones dropped from the sheet for having no folder.
    @Published var classifyLLMNotice: String?

    /// v0.8: OAuth / subscription login state per LLM provider (`plaud llm-auth --json`).
    struct LLMAuthRow: Identifiable, Decodable {
        let provider: String
        let label: String
        let backend: String
        let cliInstalled: Bool
        let oauthLoggedIn: Bool?
        let account: String
        let apiKeyEnv: String
        let apiKeySet: Bool
        let loginCommand: String
        let note: String
        let ready: Bool

        var id: String { provider }

        enum CodingKeys: String, CodingKey {
            case provider, label, backend, account, note, ready
            case cliInstalled = "cli_installed"
            case oauthLoggedIn = "oauth_logged_in"
            case apiKeyEnv = "api_key_env"
            case apiKeySet = "api_key_set"
            case loginCommand = "login_command"
        }
    }

    @Published var llmAuth: [LLMAuthRow] = []
    @Published var llmAuthLoading: Bool = false

    func refreshLLMAuth() async {
        guard !llmAuthLoading else { return }
        llmAuthLoading = true
        defer { llmAuthLoading = false }
        let output = await runPlaudOutput(args: ["llm-auth", "--json"], showError: false)
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8), !data.isEmpty,
              let rows = try? JSONDecoder().decode([LLMAuthRow].self, from: data)
        else { return }
        llmAuth = rows
    }
    /// Set after a successful apply so the file list can offer an undo banner.
    /// `count` = how many recordings were actually moved.
    @Published var lastClassifyApply: (count: Int, at: Date)?

    /// One planned classification, decoded from `plaud classify --json`.
    /// In a dry run (`moved_to == ""`) this is a proposal; the preview lets the
    /// user uncheck wrong matches before applying.
    struct ClassifyPlan: Identifiable, Hashable, Decodable {
        let fileID: String
        let title: String
        let folderName: String
        let confidence: Double
        let reason: String
        /// v0.8: CMDS vault mapping + how the verdict was reached (rule | llm | default).
        var cmds: String = ""
        var index: String = ""
        var source: String = "rule"
        var alternatives: [String] = []
        /// How the LLM assist went: off | ok | rejected | failed |
        /// unavailable | skipped. Older CLIs omit it (→ off).
        var llmStatus: String = "off"
        var llmError: String = ""

        var id: String { fileID }
        var isLLM: Bool { source == "llm" }
        /// The assist was needed but produced nothing usable.
        var llmFailed: Bool { ["failed", "unavailable", "skipped"].contains(llmStatus) }

        enum CodingKeys: String, CodingKey {
            case fileID = "file_id"
            case title
            case folderName = "folder_name"
            case confidence
            case reason
            case cmds
            case index
            case source
            case alternatives
            case llmStatus = "llm_status"
            case llmError = "llm_error"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.fileID = (try? c.decode(String.self, forKey: .fileID)) ?? ""
            self.title = (try? c.decode(String.self, forKey: .title)) ?? "(untitled)"
            self.folderName = (try? c.decode(String.self, forKey: .folderName)) ?? ""
            self.confidence = (try? c.decode(Double.self, forKey: .confidence)) ?? 0
            self.reason = (try? c.decode(String.self, forKey: .reason)) ?? ""
            self.cmds = (try? c.decode(String.self, forKey: .cmds)) ?? ""
            self.index = (try? c.decode(String.self, forKey: .index)) ?? ""
            self.source = (try? c.decode(String.self, forKey: .source)) ?? "rule"
            self.alternatives = (try? c.decode([String].self, forKey: .alternatives)) ?? []
            self.llmStatus = (try? c.decode(String.self, forKey: .llmStatus)) ?? "off"
            self.llmError = (try? c.decode(String.self, forKey: .llmError)) ?? ""
        }
    }

    /// Run a DRY-RUN classification (`classify --json`, no `--apply`) and
    /// publish the decoded plans into `classifyPlans` to open the preview
    /// sheet. The App's unique capability — the web client cannot do this.
    /// Nothing is moved here; the user reviews + confirms in the sheet.
    func classifyPreview() async {
        guard !classifyRunning else { return }
        classifyRunning = true
        defer { classifyRunning = false }
        let output = await runPlaudOutput(args: ["classify", "--json"])
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8), !data.isEmpty,
              let plans = try? JSONDecoder().decode([ClassifyPlan].self, from: data)
        else {
            // Only surface an error if the command itself didn't already report
            // one (runPlaudOutput sets lastCommandError on non-zero exit).
            if lastCommandError == nil {
                classifyResult = "No recordings to classify, or the plan could not be read."
            }
            return
        }
        let notice = ClassifyLLMNotice.line(for: plans)
        classifyLLMNotice = notice
        // Only files that resolved to a folder are actionable proposals.
        let actionable = plans.filter { !$0.folderName.isEmpty }
        if actionable.isEmpty {
            classifyResult = ["No recordings matched a folder.", notice]
                .compactMap { $0 }.joined(separator: "\n")
            return
        }
        classifyPlans = actionable.sorted { $0.confidence > $1.confidence }
    }

    /// Apply classification for ONLY the given file ids (`classify --apply`
    /// with one `--only <id>` each), then sync + reload. Sets
    /// `lastClassifyApply` so the UI can offer an Undo banner.
    func applyClassify(fileIDs: [String], overrides: [String: String] = [:]) async {
        guard !classifyRunning, !fileIDs.isEmpty else { return }
        classifyRunning = true
        defer { classifyRunning = false }
        var byFolder: [String: [String]] = [:]
        for (id, folder) in overrides where fileIDs.contains(id) {
            byFolder[folder, default: []].append(id)
        }
        var commands = byFolder.sorted(by: { $0.key < $1.key }).map { folder, ids in
            ["classify", "--apply", "--json", "--folder", folder]
                + ids.sorted().flatMap { ["--only", $0] }
        }
        let remaining = fileIDs.filter { overrides[$0] == nil }
        if !remaining.isEmpty {
            commands.append(["classify", "--apply", "--json"]
                + remaining.flatMap { ["--only", $0] })
        }
        var moved = 0
        for (index, command) in commands.enumerated() {
            let args = command + (index > 0 ? ["--append-undo"] : [])
            let result = await executePlaud(args: args)
            if !result.ok { lastCommandError = result.failureMessage }
            if let rows = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [[String: Any]] {
                moved += rows.filter { !(($0["moved_to"] as? String) ?? "").isEmpty }.count
            }
            // Stop after failure so subsequent invocations cannot obscure
            // the failure or replace a partially written recovery record.
            if !result.ok { break }
        }
        if moved > 0 { lastClassifyApply = (count: moved, at: Date()) }
        reload()
    }

    /// Keep failed entries actionable: the CLI retains their undo snapshots.
    func classifyUndo() async {
        guard !classifyRunning else { return }
        classifyRunning = true
        defer { classifyRunning = false }
        let result = await executePlaud(args: ["classify-undo", "--json"])
        if let value = try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any] {
            let status = value["status"] as? String
            if result.ok && (status == "ok" || status == "nothing") {
                lastClassifyApply = nil
            } else if let failed = value["failed"] as? [String], !failed.isEmpty {
                lastClassifyApply = (count: failed.count, at: Date())
                lastCommandError = "\(failed.count) recordings could not be restored. Their undo records were kept for retry."
            }
        }
        if !result.ok && lastCommandError == nil { lastCommandError = result.failureMessage }
        reload()
    }

    /// Background backfill of transcript/summary cache for every file.
    /// Long-running (15+ min for 1k files); UI stays responsive.
    func deepSync(showError: Bool = true) async {
        guard !deepSyncRunning else { return }
        if !showError, let retryAfter = cacheSyncRetryAfter, Date() < retryAfter { return }
        deepSyncRunning = true
        defer { deepSyncRunning = false }
        let result = await executePlaud(args: showError ? ["sync-content", "--force"] : ["sync-content"])
        if result.ok {
            let cache = await Task.detached(priority: .utility) {
                Database.shared.contentCacheStatus()
            }.value
            let waiting = cache.total - cache.cached
            cacheSyncRetryAfter = waiting > 0 ? Date().addingTimeInterval(300) : nil
            cacheSyncNotice = waiting > 0
                ? "\(waiting)개 녹음은 아직 받아올 본문이 없습니다. 준비된 본문은 계속 사용할 수 있으며, 대기 중인 파일은 나중에 다시 확인합니다."
                : nil
        } else {
            // The CLI preserves completed files. A failed background fetch
            // should retry remaining work later without interrupting reading.
            cacheSyncRetryAfter = Date().addingTimeInterval(300)
            cacheSyncNotice = "일부 본문을 아직 받지 못했습니다. 저장된 파일은 사용할 수 있고, 5분 후 남은 파일을 다시 시도합니다. 클릭하면 바로 재시도합니다."
            if showError { lastCommandError = cacheSyncNotice }
        }
        reload()
    }

    /// Export (download) the audio file. Like `exportContent`, we let the user
    /// choose the destination so they get clear feedback on where the file
    /// landed. The CLI names the file itself inside the chosen directory, so we
    /// pick a directory, capture the saved path it prints, and reveal it in
    /// Finder.
    func download(_ fileID: String) async {
        let panel = NSOpenPanel()
        panel.title = "Choose where to save the audio"
        panel.prompt = "Save Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let dir = panel.url else { return }

        let output = await runPlaudOutput(args: ["download", fileID, dir.path])
        reload()

        // CLI prints `ok <path>`. Reveal the saved file (or the directory) so
        // the user knows exactly where it landed.
        let savedPath = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .compactMap { line -> String? in
                guard let range = line.range(of: "ok ") else { return nil }
                return String(line[range.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .last
        let revealURL = savedPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) } ?? dir
        NSWorkspace.shared.activateFileViewerSelecting([revealURL])
    }

    func sendToObsidian(_ fileID: String) async {
        await runPlaud(args: ["obsidian", fileID])
    }

    func addTag(_ rawTag: String, to fileID: String) async {
        let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { return }
        await runPlaud(args: PlaudTagCommandArguments.add(fileID: fileID, tag: tag))
        noteMetadata = Database.shared.noteMetadata(for: fileID)
        // Refresh the sidebar tag counts + the file's chip set.
        reload()
    }

    func removeTag(_ tag: String, from fileID: String) async {
        await runPlaud(args: PlaudTagCommandArguments.remove(fileID: fileID, tag: tag))
        noteMetadata = Database.shared.noteMetadata(for: fileID)
        reload()
    }

    /// Pin a tag to the top of the sidebar Tags section (`plaud tag-pin`),
    /// then reload so the pinned list and counts converge.
    func pinTag(_ tag: String) async {
        await runPlaud(args: ["tag-pin", tag])
        pinnedTags = Database.shared.loadAppConfig().pinnedTags
        reload()
    }

    /// Unpin a tag (`plaud tag-pin <tag> --off`).
    func unpinTag(_ tag: String) async {
        await runPlaud(args: ["tag-pin", tag, "--off"])
        pinnedTags = Database.shared.loadAppConfig().pinnedTags
        reload()
    }

    @Published var metadataGeneratingIDs: Set<String> = []
    @Published var meetingNoteGeneratingIDs: Set<String> = []
    /// Recordings with a `plaud vault-send` in flight (drives send spinners).
    @Published var vaultSendingIDs: Set<String> = []
    /// Last successful vault-send (path + obsidian:// URL) for the feedback
    /// row in the Work Sidebar. Cleared when the selection changes.
    @Published var lastVaultSend: VaultSendOutcome?
    /// Non-nil while the compose sheet is open (`vault-compose`).
    @Published var composeRequest: VaultComposeRequest?
    /// A send or compose found an existing note; the root dialog asks.
    @Published var pendingVaultDuplicate: VaultDuplicatePrompt?
    /// The one signal that `templates/*.md` may have changed. Every view that
    /// reads templates (Settings viewer, AI inspector) reloads when it moves,
    /// so an edited `kind:` gates Generate before the CLI has to refuse it.
    @Published private(set) var templatesRevision = 0

    /// Settings › Reload, closing Settings, and returning to the app — after
    /// "Open templates folder" the edits happen in another app.
    func templatesMayHaveChanged() {
        templatesRevision &+= 1
    }

    /// Generate metadata + auto tags. By default no `--model` is passed so the
    /// CLI resolves the configured classify model (`plaud config-classify`) —
    /// single source of truth. Pass `model` only for a deliberate UI override.
    func generateMetadata(_ fileID: String, model: String = "",
                          modelID: String = "") async {
        metadataGeneratingIDs.insert(fileID)
        defer { metadataGeneratingIDs.remove(fileID) }
        var args = ["metadata-generate", fileID]
        if !model.isEmpty {
            args += ["--model", model]
        }
        if !modelID.isEmpty {
            args += ["--model-id", modelID]
        }
        await runPlaud(args: args)
        noteMetadata = Database.shared.noteMetadata(for: fileID)
        reload()
    }

    func writeMeetingNote(_ fileID: String, model: String = "claude",
                          modelID: String = "") async {
        meetingNoteGeneratingIDs.insert(fileID)
        defer { meetingNoteGeneratingIDs.remove(fileID) }
        var args = ["meeting-note", fileID, "--model", model]
        if !modelID.isEmpty {
            args += ["--model-id", modelID]
        }
        await runPlaud(args: args)
        noteMetadata = Database.shared.noteMetadata(for: fileID)
    }

    func setUsageStatus(_ fileID: String, status: String) async {
        guard await runPlaud(args: ["usage-status", fileID, status]) else { return }
        if selectedID == fileID {
            noteMetadata = Database.shared.noteMetadata(for: fileID)
        }
        reload()
    }

    /// Archive (사용 단계 → 사용 완료): the row leaves every list but Archive.
    /// When it was the open recording, open its neighbour instead so triage
    /// keeps going — the same row position, like archiving in Mail.
    func archive(_ fileID: String) async {
        let wasSelected = selectedID == fileID
        let neighbour = neighbourID(of: fileID)
        await setUsageStatus(fileID, status: UsageStage.archived.dbValue)
        guard wasSelected, selectedID == fileID, sidebar != .archive,
              !usageStages.contains(.archived) else { return }
        selectedID = neighbour
    }

    /// Back to Not Used — the same target the leading swipe has always used.
    func unarchive(_ fileID: String) async {
        await setUsageStatus(fileID, status: UsageStage.unused.dbValue)
    }

    func isArchived(_ fileID: String) -> Bool {
        ArchiveVisibility.isArchived(masterFiles.first { $0.id == fileID }?.file.usageStatus)
    }

    /// The row below `fileID` in the visible list, or the one above at the end.
    private func neighbourID(of fileID: String) -> String? {
        guard let index = files.firstIndex(where: { $0.id == fileID }) else { return nil }
        if index + 1 < files.count { return files[index + 1].id }
        return index > 0 ? files[index - 1].id : nil
    }

    // MARK: - Dual-transcribe pipeline

    /// Run (or resume) the dual pipeline. Long-running: ElevenLabs transcription
    /// plus one or two LLM calls — the ⚡ spinner is driven by dualRunningIDs and
    /// the stage badge refreshes from the DB row the CLI keeps updated.
    /// `speakerMap` carries names confirmed in the app's speaker sheet.
    func runDual(_ fileID: String, speakerMap: [String: String] = [:],
                 toVault: Bool = false) async {
        guard !dualRunningIDs.contains(fileID) else { return }
        dualRunningIDs.insert(fileID)
        defer { dualRunningIDs.remove(fileID) }
        var args = ["dual", fileID, "--continue-unmapped"]
        for (speaker, name) in speakerMap.sorted(by: { $0.key < $1.key })
        where !name.trimmingCharacters(in: .whitespaces).isEmpty {
            args += ["--map", "\(speaker)=\(name)"]
        }
        if toVault { args += ["--to-vault"] }
        await runPlaud(args: args)
        refreshDual(fileID)
        reload()
        // The transcribe stage spends ElevenLabs credits.
        await refreshElevenLabs(force: true)
    }

    /// Land the vault-ready note in the vault transcript inbox lane.
    func dualSend(_ fileID: String) async {
        guard !dualRunningIDs.contains(fileID) else { return }
        dualRunningIDs.insert(fileID)
        defer { dualRunningIDs.remove(fileID) }
        await runPlaud(args: ["dual-send", fileID])
        refreshDual(fileID)
        noteMetadata = Database.shared.noteMetadata(for: fileID)
    }

    func dualUnmark(_ fileID: String) async {
        await runPlaud(args: ["dual-unmark", fileID], showError: false)
        refreshDual(fileID)
    }

    private func refreshDual(_ fileID: String) {
        guard fileID == selectedID else { return }
        dualState = Database.shared.dualState(for: fileID)
        // The pipeline may have just produced/refreshed the final artifacts.
        integratedContent = Database.shared.integratedContent(for: fileID)
    }

    /// Open a Claude Code Terminal session preloaded with this recording's
    /// context (`plaud claude`) — the CLI/MCP bridge. Empty fileID is valid
    /// for library-wide tasks like digest.
    func launchClaude(_ fileID: String, task: String, prompt: String = "") async {
        var args = ["claude"]
        if !fileID.isEmpty { args.append(fileID) }
        args += ["--task", task]
        if !prompt.isEmpty { args += ["--prompt", prompt] }
        await runPlaud(args: args)
    }

    // MARK: - Content-reuse marks

    /// Chip tap: none → flagged → drafted → published → cleared.
    func cycleReuse(_ fileID: String, channel: String) async {
        let current = reuseMarks.first { $0.channel == channel }?.status
        switch current {
        case nil:
            await runPlaud(args: ["reuse", fileID, channel])
        case "flagged":
            await runPlaud(args: ["reuse", fileID, channel, "--status", "drafted"])
        case "drafted":
            await runPlaud(args: ["reuse", fileID, channel, "--status", "published"])
        default:
            await runPlaud(args: ["reuse", fileID, channel, "--clear"])
        }
        if fileID == selectedID {
            reuseMarks = Database.shared.reuseMarks(for: fileID)
        }
    }

    func setReuseNote(_ fileID: String, channel: String, note: String) async {
        let status = reuseMarks.first { $0.channel == channel }?.status ?? "flagged"
        await runPlaud(args: ["reuse", fileID, channel, "--status", status, "--note", note])
        if fileID == selectedID {
            reuseMarks = Database.shared.reuseMarks(for: fileID)
        }
    }

    /// Force a re-fetch of file detail (transcript + summary + folder ids)
    /// from Plaud, bypassing the local cache. Used by the title refresh button.
    func refetchDetail(_ fileID: String) async {
        await runPlaud(args: ["detail", fileID])
        if selectedID == fileID {
            content = Database.shared.content(for: fileID)
        }
    }

    func deleteFolder(_ folderID: String) async {
        await runPlaud(args: ["folder-delete", folderID])
        await sync(showError: false)
    }

    func createFolder(name: String) async {
        await runPlaud(args: ["folder-create", name])
        await sync(showError: false)
    }

    func updateFolder(_ folderID: String, name: String?, color: String?, icon: String?) async {
        var args = ["folder-rename", folderID]
        if let n = name { args += ["--name", n] }
        if let c = color { args += ["--color", c] }
        if let i = icon { args += ["--icon", i] }
        await runPlaud(args: args)
        await sync(showError: false)
    }

    /// Assign a file to at most one folder, replacing any existing assignment
    /// (`nil` = clear → Unfiled). Plaud Web supports only a single folder per
    /// file — multiple assignments break their UI — so the UI exposes radio
    /// semantics and this method is the only write path.
    /// Optimistic: writes locally + reloads UI immediately, then fires the
    /// API call in the background so the user never waits on the network.
    func assignFolder(_ fileID: String, folderID: String?) {
        let folderIDs = folderID.map { [$0] } ?? []
        if let error = Database.shared.writeFileFolders(fileID, folderIDs: folderIDs) {
            // Local write failed — surface it and reconcile the UI back to the
            // last persisted state instead of showing a phantom optimistic move.
            lastCommandError = "Could not update folder locally: \(error.localizedDescription)"
            reload()
            return
        }
        reload()
        Task.detached(priority: .userInitiated) { [weak self] in
            var args = ["move", fileID]
            if let folderID {
                args.append(folderID)
            }
            await self?.runPlaud(args: args)
        }
    }

    /// Folder ids the file currently belongs to, from the in-memory master
    /// list. Used by the "Move to folder" menus to place the radio checkmark.
    /// Files carry at most one folder going forward, but old data may briefly
    /// still hold several — hence a set.
    func folderIDs(for fileID: String) -> Set<String> {
        masterFiles.first { $0.id == fileID }?.folderIDs ?? []
    }

    /// Rename a recording. Optimistic: writes the new name locally + reloads
    /// the UI immediately, then fires `plaud rename` in the background.
    func renameFile(_ fileID: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let error = Database.shared.writeFileName(fileID, name: trimmed) {
            lastCommandError = "Could not rename locally: \(error.localizedDescription)"
            reload()
            return
        }
        reload()
        Task.detached(priority: .userInitiated) { [weak self] in
            await self?.runPlaud(args: ["rename", fileID, trimmed])
        }
    }

    /// Mark a recording as seen on open. Optimistic: writes `seen_at` locally
    /// (LOCAL-ONLY column, no server call) and flips the in-memory row so the
    /// unread dot goes green -> gray in the same render pass; the DB-watcher
    /// reload then converges on the same state.
    func markSeen(_ fileID: String) {
        guard let idx = masterFiles.firstIndex(where: { $0.id == fileID }),
              masterFiles[idx].file.seenAt == nil else { return }
        guard Database.shared.markSeen(fileID: fileID) == nil else { return }
        masterFiles[idx].file.seenAt = Int64(Date().timeIntervalSince1970)
        applyFilter()
        markReadOnPlaud(fileID)
    }

    /// Toggle the LOCAL-ONLY star flag. Optimistic: writes locally and flips
    /// the in-memory row + starred count immediately; no server call needed
    /// (mirrors `plaud star <id> [--off]` on the same SQLite rows).
    func toggleStar(_ fileID: String) {
        guard let idx = masterFiles.firstIndex(where: { $0.id == fileID }) else { return }
        let newValue = !masterFiles[idx].file.starred
        if let error = Database.shared.setStarred(fileID: fileID, starred: newValue) {
            lastCommandError = "Could not update star locally: \(error.localizedDescription)"
            reload()
            return
        }
        masterFiles[idx].file.starred = newValue
        if !masterFiles[idx].file.isTrash,
           !ArchiveVisibility.isArchived(masterFiles[idx].file.usageStatus) {
            categoryCounts.starred = max(0, categoryCounts.starred + (newValue ? 1 : -1))
        }
        if sidebar == .starred { refreshFilter(resetLimit: false) }
        else { applyFilter() }
    }

    func plaudWebURL(_ fileID: String) -> URL? {
        PlaudWebLink.url(for: fileID)
    }

    func openInPlaudWeb(_ fileID: String) {
        guard let url = plaudWebURL(fileID) else { return }
        NSWorkspace.shared.open(url)
    }

    func copyPlaudWebURL(_ fileID: String) {
        guard let url = plaudWebURL(fileID) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(url.absoluteString, forType: .string)
    }

    // MARK: - plaudnote:// links (Hookmark, Obsidian, other apps)

    /// Link + title of the selected recording — what AppleScript (and so
    /// Hookmark) reads. Looks in the full library, not just the visible rows.
    var selectedRecordingLink: (url: URL, title: String)? {
        guard let id = selectedID else { return nil }
        let title = masterFiles.first { $0.id == id }?.file.filename
        return (RecordingLink.url(forRecording: id), RecordingLink.displayTitle(title))
    }

    /// `plaudnote://open?id=…` only.
    func copyAppLink(_ fileID: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(RecordingLink.url(forRecording: fileID).absoluteString, forType: .string)
    }

    /// `[title](plaudnote://open?id=…)` as text, plus an HTML anchor so rich
    /// text apps (Notes, Mail) paste the title as a live link. The charset
    /// meta keeps Korean titles from turning into mojibake on paste.
    func copyMarkdownLink(_ fileID: String) {
        let title = masterFiles.first { $0.id == fileID }?.file.filename
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(RecordingLink.markdown(title: title, id: fileID), forType: .string)
        pb.setString("<meta charset=\"utf-8\">" + RecordingLink.html(title: title, id: fileID),
                     forType: .html)
    }

    /// Entry point for `onOpenURL`. Links that arrive before the first
    /// library load (the app was launched by the link) wait for it.
    func handleDeepLink(_ url: URL) {
        guard let link = RecordingLink.parse(url) else {
            deepLinkNotice = "이 링크를 열 수 없습니다: \(url.absoluteString)"
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        guard libraryLoaded else {
            pendingDeepLink = link
            return
        }
        open(link)
    }

    private func open(_ link: RecordingLink) {
        switch link {
        case .recording(let id): reveal(id)
        case .day(let day): showDay(day)
        }
    }

    /// Select a recording and bring it into view. If the current sidebar,
    /// search or 사용 단계 filter hides it, fall back to All Files (Trash or
    /// Archive for a trashed or archived one) — a link is an explicit "take
    /// me there".
    func reveal(_ fileID: String) {
        guard let item = masterFiles.first(where: { $0.id == fileID }) else {
            deepLinkNotice = "링크한 녹음을 라이브러리에서 찾지 못했습니다. 아직 동기화되지 않았거나 Plaud에서 지워졌을 수 있습니다.\n(\(fileID))"
            return
        }
        if !files.contains(where: { $0.id == fileID }) {
            if !search.isEmpty { search = "" }
            if !usageStages.isEmpty { usageStages = [] }
            sidebar = item.file.isTrash ? .trash
                : (ArchiveVisibility.isArchived(item.file.usageStatus) ? .archive : .allFiles)
        }
        if libraryMode == .calendar, let date = item.file.createdAt {
            let day = CalendarDay(date)
            calendarMonth = day.monthStart
            if !calendarSelection.contains(day) { calendarSelection = CalendarSelection() }
        }
        selectedID = fileID
        revealRequest = RevealRequest(id: fileID)
    }

    /// Open the calendar on one day across the whole library (all folders,
    /// no search, every 사용 단계) — what a daily-note link expects.
    func showDay(_ day: CalendarDay) {
        if !search.isEmpty { search = "" }
        if !usageStages.isEmpty { usageStages = [] }
        sidebar = .allFiles
        calendarMonth = day.monthStart
        calendarSelection = CalendarSelection(day: day)
        libraryMode = .calendar
    }

    /// On entering the calendar, page to the selected recording's month
    /// unless it is already on screen; with nothing selected, start on the
    /// newest visible recording (or today) the first time.
    private func alignCalendarWithSelection() {
        if let date = selectedFile?.createdAt {
            let day = CalendarDay(date)
            let onScreen = calendarSelection.isEmpty
                ? (calendarMonth.map { day.sameMonth(as: $0) } ?? false)
                : calendarSelection.contains(day)
            if !onScreen {
                calendarMonth = day.monthStart
                calendarSelection = CalendarSelection()
            }
        } else if calendarMonth == nil {
            let newest = files.compactMap(\.createdAt).max() ?? Date()
            calendarMonth = CalendarDay(newest).monthStart
        }
    }

    @Published var cmdsTranscript: String?
    @Published var transcribingIDs: Set<String> = []
    @Published var audioURL: URL?

    func reloadCmdsTranscript() {
        loadContent(for: selectedID)
    }

    func transcribeWithElevenLabs(_ fileID: String, numSpeakers: Int = 0) async {
        transcribingIDs.insert(fileID)
        defer { transcribingIDs.remove(fileID) }
        var args = ["cmds-transcribe", fileID]
        if numSpeakers > 0 {
            args += ["--num-speakers", String(numSpeakers)]
        }
        await runPlaud(args: args)
        reloadCmdsTranscript()
        // Transcription spends ElevenLabs credits — update the indicator.
        await refreshElevenLabs(force: true)
    }

    func relabelCmdsSpeakers(_ fileID: String, mapping: [String: String],
                             startSec: Double? = nil, endSec: Double? = nil) async {
        var args = ["cmds-relabel", fileID]
        for (k, v) in mapping where !v.isEmpty {
            args.append("\(k)=\(v)")
        }
        if let s = startSec { args += ["--start", String(s)] }
        if let e = endSec { args += ["--end", String(e)] }
        await runPlaud(args: args)
        reloadCmdsTranscript()
    }

    /// File IDs with an in-flight Plaud *server* speaker relabel. Drives the
    /// progress state in the rename-speakers sheet.
    @Published var plaudRelabelingIDs: Set<String> = []

    /// File IDs with an in-flight local rename (`plaud relabel`) — CMDS
    /// transcript plus every final transcript. See FileStore+Speakers.
    @Published var relabelingIDs: Set<String> = []

    /// File IDs waiting on a model speaker-name proposal.
    @Published var speakerProposingIDs: Set<String> = []

    /// Names Plaud suggests when naming a speaker (`speaker-names`); the
    /// rename sheet offers them next to the local roster. FileStore+Plaud4.
    @Published var plaudSpeakerNames: [String] = []

    func addSpeaker(name: String, isSelf: Bool) async {
        var args = ["speaker-add", name]
        if isSelf { args.append("--self") }
        await runPlaud(args: args)
    }

    func deleteSpeaker(_ id: Int64) async {
        await runPlaud(args: ["speaker-delete", String(id)])
    }

    @Published var summarizingKeys: Set<String> = []

    func summarize(fileID: String, model: String, modelID: String = "", template: String) async {
        let outputModel = modelID.isEmpty ? model : modelID
        let key = "\(fileID)::\(model)::\(outputModel)::\(template)"
        summarizingKeys.insert(key)
        defer { summarizingKeys.remove(key) }
        var args = [
            "cmds-summarize", fileID,
            "--model", model,
            "--template", template,
        ]
        if !modelID.isEmpty {
            args += ["--model-id", modelID]
        }
        await runPlaud(args: args)
    }

    /// Run the integrated pipeline (final transcript + summary) for one slot.
    func integrate(fileID: String, model: String, modelID: String = "", template: String) async {
        let outputModel = modelID.isEmpty ? model : modelID
        let key = "\(fileID)::\(model)::\(outputModel)::\(template)"
        summarizingKeys.insert(key)
        defer { summarizingKeys.remove(key) }
        var args = [
            "cmds-integrate", fileID,
            "--model", model,
            "--template", template,
        ]
        if !modelID.isEmpty {
            args += ["--model-id", modelID]
        }
        if await runPlaud(args: args) {
            harvestGlossary(fileID)
        }
        // The Final tab shows the newest final; this run may have made it.
        if selectedID == fileID {
            integratedContent = Database.shared.integratedContent(for: fileID)
        }
    }

    func addSlot(name: String, model: String, modelID: String = "", template: String) async {
        var args = ["slot-add", name, model, template]
        if !modelID.isEmpty {
            args += ["--model-id", modelID]
        }
        await runPlaud(args: args)
    }

    func deleteSlot(_ name: String) async {
        await runPlaud(args: ["slot-delete", name])
    }

    func openProjectFolder(_ subpath: String) {
        let path = NSString(string: "~/DEV/plaud-note-manager/\(subpath)")
            .expandingTildeInPath
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func openPath(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func setBackend(_ model: String, _ backend: String) async {
        await runPlaud(args: ["config-backend", model, backend])
    }

    func setModelId(_ model: String, _ id: String) async {
        await runPlaud(args: ["config-model", model, id])
    }

    func setPath(_ kind: String, _ path: String) async {
        await runPlaud(args: ["config-path", kind, path])
    }

    /// Set the default auto-classify / metadata-generate model. Routed through
    /// the CLI (`plaud config-classify`) so `data/config.json` is rewritten by
    /// the Python side, preserving unknown keys.
    func setClassifyModel(_ model: String) async {
        await runPlaud(args: ["config-classify", model])
    }

    /// Set the default metadata-generate model (codex = GPT via the Codex CLI
    /// subscription login). Same CLI-routed write as setClassifyModel.
    func setMetadataModel(_ model: String) async {
        await runPlaud(args: ["config-metadata-model", model])
    }

    func setDualModel(_ model: String) async {
        await runPlaud(args: ["config-dual-model", model])
    }

    /// Toggle automatic metadata generation after sync.
    func setAutoMetadata(_ enabled: Bool) async {
        await runPlaud(args: ["config-auto-metadata", enabled ? "on" : "off"])
    }

    /// Resolve a fresh signed audio URL via the CLI and stash it for AVPlayer.
    /// FileStore is already `@MainActor`, so we assign directly (no extra hop),
    /// and validate the CLI output before trusting it as a streamable URL.
    func loadAudioURL(_ fileID: String) async {
        let output = await runPlaudOutput(args: ["audio-url", fileID], showError: false)
        guard selectedID == fileID else { return }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            lastCommandError = "Could not load audio URL from Plaud."
            return
        }
        audioURL = url
    }

    /// Run the installed Python environment off-main with concurrently drained
    /// output and a bounded watchdog. Explicit timeouts override command defaults.
    func runPlaudOutput(
        args: [String],
        stdin: String? = nil,
        timeout: TimeInterval? = nil,
        showError: Bool = true
    ) async -> String {
        let result = await executePlaud(args: args, stdin: stdin, timeout: timeout)
        if !result.ok && showError {
            lastCommandError = result.failureMessage
        }
        return result.stdout
    }

    func copyToClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    func exportContent(_ fileID: String, kind: String) async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(fileID)-\(kind).md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        await runPlaud(args: ["export", fileID, kind, "--out", url.path])
    }

    /// Re-trigger the content load for the current selection — used by the
    /// detail pane's Retry button after a background `detail` fetch failed.
    func retryContentFetch() {
        loadContent(for: selectedID)
    }

    /// Everything the detail pane needs for one recording, fetched together
    /// off the main actor. Bundling avoids five separate hops and lets one
    /// generation check drop the whole stale set at once.
    private struct DetailBundle {
        let metadata: NoteMetadataVM?
        let dual: DualStateVM?
        let reuse: [ReuseMarkVM]
        let integrated: IntegratedContentVM?
        let content: FileContentVM?
        let transcript: String?
        let stage: PipelineStage
    }

    /// Load the detail pane for `id`.
    ///
    /// Everything here — five SQLite reads, a ~166KB transcript JSON decode,
    /// and a `data/integrated/` directory scan for the pipeline stage — used
    /// to run synchronously on the main actor on every selection change AND
    /// on every `reload()` (which the 1s DB watcher fires throughout a sync).
    /// It now runs on a detached task; only the decoded value types are
    /// published back. `contentGeneration` drops results from a selection the
    /// user has already moved off of.
    private func loadContent(for id: String?) {
        contentGeneration &+= 1
        let generation = contentGeneration
        if loadedContentID != id {
            loadedContentID = id
            content = nil
            noteMetadata = nil
            dualState = nil
            reuseMarks = []
            integratedContent = nil
            cmdsTranscript = nil
            selectedStage = .new
            audioURL = nil
        }
        guard let id else {
            content = nil
            noteMetadata = nil
            dualState = nil
            reuseMarks = []
            integratedContent = nil
            cmdsTranscript = nil
            selectedStage = .new
            return
        }
        let hasContent = masterFiles.first { $0.id == id }?.file.hasContent ?? false

        Task.detached(priority: .userInitiated) { [weak self] in
            let bundle = DetailBundle(
                metadata: Database.shared.noteMetadata(for: id),
                dual: Database.shared.dualState(for: id),
                reuse: Database.shared.reuseMarks(for: id),
                integrated: Database.shared.integratedContent(for: id),
                content: Database.shared.content(for: id),
                transcript: Database.shared.cmdsTranscript(for: id),
                stage: PipelineStage.derive(fileID: id, hasContent: hasContent)
            )
            guard let self else { return }
            await MainActor.run {
                guard generation == self.contentGeneration else { return }
                self.noteMetadata = bundle.metadata
                self.dualState = bundle.dual
                self.reuseMarks = bundle.reuse
                self.integratedContent = bundle.integrated
                self.content = bundle.content
                self.cmdsTranscript = bundle.transcript
                self.selectedStage = bundle.stage
                self.contentRevision &+= 1
                if bundle.content == nil && !self.pendingDetailFetch.contains(id) {
                    self.pendingDetailFetch.insert(id)
                    Task {
                        await self.runPlaud(args: ["detail", id], showError: false)
                        self.pendingDetailFetch.remove(id)
                        let fetched = await Task.detached(priority: .userInitiated) {
                            Database.shared.content(for: id)
                        }.value
                        guard generation == self.contentGeneration else { return }
                        self.content = fetched
                        self.contentRevision &+= 1
                    }
                }
            }
        }
    }

    private func executePlaud(args: [String], stdin: String? = nil,
                              timeout: TimeInterval? = nil) async -> CommandResult {
        await Task.detached(priority: .userInitiated) {
            do {
                let process = try PlaudCommand.makeProcess(args: args)
                let result = PlaudProcessRunner.run(process, stdin: stdin,
                    timeout: timeout ?? PlaudCommand.timeout(for: args))
                return CommandResult(exitCode: result.exitCode,
                                     stdout: result.stdout, stderr: result.stderr)
            } catch {
                return CommandResult(exitCode: -1, stdout: "",
                                     stderr: error.localizedDescription)
            }
        }.value
    }

    @discardableResult
    private func runPlaud(args: [String], showError: Bool = true) async -> Bool {
        let result = await executePlaud(args: args)
        if !result.ok && showError { lastCommandError = result.failureMessage }
        return result.ok
    }
}
