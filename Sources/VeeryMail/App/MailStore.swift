import AppKit
import Foundation
import Observation
import UserNotifications
import VeeryMailCore

enum ListSource: Hashable {
    case mailbox(String)
    case flagged
    case unread
    case search(String)
    case linkedMessage(String)
}

struct Toast: Identifiable {
    let id = UUID()
    let message: String
    /// Button shown next to the message ("Undo", "Edit", …).
    var actionTitle: String? = nil
    var action: (@MainActor () -> Void)? = nil

    init(message: String, undo: (@MainActor () -> Void)?) {
        self.message = message
        if let undo { actionTitle = "Undo"; action = undo }
    }

    init(message: String, actionTitle: String, action: @escaping @MainActor () -> Void) {
        self.message = message; self.actionTitle = actionTitle; self.action = action
    }
}

enum AuthMethod: String { case oauth, developerToken }

/// A reply being typed in the reader's reply box.
struct QuickReply: Equatable {
    var text = ""
    var replyAll = false
    /// The message being replied to.
    let email: EmailDetail

    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    static func == (a: QuickReply, b: QuickReply) -> Bool {
        a.text == b.text && a.replyAll == b.replyAll && a.email.id == b.email.id
    }
}

/// What signing out will leave behind, shown before the user confirms.
struct SignOutReview: Identifiable {
    let id = UUID()
    let unsent: Int
    let snoozed: Int
    let openDrafts: Int
}

/// Single source of truth for the UI. All network calls go through `client`.
///
/// Every signed-in session has a `generation`. Background work captures it and checks it after
/// each suspension point, so work started for a previous session (or account) can never write
/// into the current one.
@MainActor
@Observable
final class MailStore {
    enum Phase { case signedOut, connecting, ready }

    /// The app's single store, for the app delegate and web views.
    static weak var current: MailStore?

    // MARK: Session

    var phase: Phase = .signedOut
    var lastError: String?
    var isOnline = true
    private(set) var client: JMAPClient?
    private(set) var authMethod: AuthMethod?
    private(set) var accountKey: String?
    @ObservationIgnored private(set) var generation = 0

    func isLive(_ gen: Int) -> Bool { gen == generation }

    // MARK: Demo

    private(set) var isDemo = false
    @ObservationIgnored var demoMessages: [EmailSummary] = []

    // MARK: Data

    var mailboxes: [Mailbox] = []
    var identities: [Identity] = []
    private(set) var sourceStorage: ListSource = .mailbox("")
    /// Setting this switches the message list (computed so it works cleanly with @Observable).
    var source: ListSource {
        get { sourceStorage }
        set {
            guard newValue != sourceStorage else { return }
            sourceStorage = newValue
            sourceChanged()
        }
    }
    var messages: [EmailSummary] = []
    var totalInSource: Int?
    var isLoadingList = false
    var selection: Set<String> = []
    /// The message list's keyboard cursor (last row clicked or moved to) and whether the list has focus.
    var listCursorId: String?
    var listFocused = false
    var thread: [EmailDetail] = []
    /// Messages that were unread when the conversation was opened (shown expanded).
    var expandedOnOpen: Set<String> = []
    var isLoadingThread = false
    /// Addresses from the user's Fastmail contacts, for recipient autocomplete.
    private(set) var contacts: [EmailAddress] = []

    // MARK: UI state

    var toast: Toast?
    var showCommandPalette = false
    var showMaskedEmail = false
    var searchText = ""
    /// Where the user was before searching: Esc returns there, and "this mailbox" scope uses it.
    var searchOrigin: ListSource?
    /// Limit search to the mailbox the search started from (default: all mail).
    var searchInCurrentMailbox = false
    /// Highlighted subject/body excerpts for the current search results, by email id.
    var searchSnippets: [String: SearchSnippet] = [:]
    var workspace = MailWorkspace.mail
    var newContact: ContactDraft?
    var newEvent: EventDraft?
    private(set) var fastmailCalendar: FastmailCalendar?
    private var oauthCredentials: OAuthCredentials?
    private var calendarCredentials: OAuthCredentials?
    private var signingOut = false
    private var calendarLinks: [String: String] = [:]
    var pendingPermanentDelete: PendingPermanentDelete?
    var signOutReview: SignOutReview?
    /// What's typed in the reader's reply box, by conversation, so switching conversations
    /// doesn't lose it. Saved to Drafts on quit and sign-out.
    var quickReplies: [String: QuickReply] = [:]

    // MARK: Compose and send

    /// Open compose windows, by window id.
    var composeDrafts: [UUID: ComposeDraft] = [:]
    @ObservationIgnored var draftSavers: [UUID: DraftSaveCoordinator] = [:]
    /// Opens a compose window (set by the main window, which has `openWindow`).
    @ObservationIgnored var openComposeWindow: ((UUID) -> Void)?
    /// Compose windows requested before the main window was ready.
    var pendingComposeIds: [UUID] = []
    private(set) var outbox = OutboxController(storage: NullOutboxStorage())

    // MARK: AI

    let ai = AIService()

    // MARK: Internal state

    @ObservationIgnored var emailState: String?
    @ObservationIgnored var threadCache: [String: [EmailDetail]] = [:]
    @ObservationIgnored var threadCacheOrder: [String] = []
    @ObservationIgnored var pushTask: Task<Void, Never>?
    @ObservationIgnored var refreshTask: Task<Void, Never>?
    @ObservationIgnored var listTask: Task<Void, Never>?
    @ObservationIgnored var threadTask: Task<Void, Never>?
    @ObservationIgnored var markReadTask: Task<Void, Never>?
    /// Read/flag changes not yet confirmed by Fastmail, applied over late server answers.
    @ObservationIgnored var pendingKeywords = PendingKeywords()
    @ObservationIgnored var connectTask: Task<Void, Never>?
    @ObservationIgnored var snoozeTimer: Timer?
    @ObservationIgnored var cache = DiskCache(namespace: "signed-out")
    @ObservationIgnored var snoozeRecords: [SnoozeRecord] = []
    @ObservationIgnored var snoozeStorage: SnoozeStorage?
    @ObservationIgnored var notifiedIds: Set<String> = []
    @ObservationIgnored var launchedAt = Date()
    /// Increments for every list request; only the newest may apply results or clear the spinner.
    @ObservationIgnored var listRequest = 0
    /// When mail was last confirmed up to date (shown as "Updated …" in the sidebar).
    var lastSync = Date.distantPast
    /// Arrival times of Inbox mail in the last 24 hours, for the sidebar's activity graph.
    /// New mail per day for the summary card's two-week chart.
    var mailVolume: MailVolume?
    @ObservationIgnored var volumeRefreshedAt = Date.distantPast
    /// Inbox mail from the last 24 hours (headers only), for "Top senders today".
    var inboxRecent: [EmailSummary] = []
    /// Values for the optional stats on the sidebar card. Only the stats you've chosen are fetched.
    var cardStats = CardStatValues()
    @ObservationIgnored var statsRefreshedAt = Date.distantPast
    @ObservationIgnored var metaRefreshedAt = Date.distantPast
    @ObservationIgnored var recentMeta: [MailMeta] = []
    @ObservationIgnored var openedRowId: String?

    var defaults: UserDefaults { .standard }

    // MARK: Lifecycle

    init() {
        MailStore.current = self
        // `open "Veery Mail.app" --args -demo YES` shows fictional mail (for screenshots and design review).
        if UserDefaults.standard.bool(forKey: "demo") {
            DemoMail.install(in: self)
            return
        }
        if let saved = AuthStore.loadOAuth() {
            startOAuth(tokens: saved.tokens, metadata: saved.metadata)
        } else if let token = Keychain.token() {
            start(credentials: StaticTokenCredentials(token: token), method: .developerToken, persistToken: nil)
        }
    }

    func installDemo(mailboxes: [Mailbox], identities: [Identity], messages: [EmailSummary], threads: [[EmailDetail]]) {
        isDemo = true
        adoptAccount("demo", paintFromCache: false)
        self.mailboxes = mailboxes
        self.identities = identities
        demoMessages = messages
        for thread in threads {
            if let id = thread.first?.threadId { threadCache[id] = thread }
        }
        totalInSource = messages.count
        lastSync = Date().addingTimeInterval(-90)
        mailVolume = MailVolume.demo()
        inboxRecent = messages.filter { $0.receivedAt > Date().addingTimeInterval(-86_400) }
        cardStats = CardStatValues.demo(messages: messages)
        outbox.sender = DemoOutboxSender()
        if let inbox = mailbox(role: "inbox") { source = .mailbox(inbox.id) }
        phase = .ready
    }

    /// Developer path: a personal API token.
    func signIn(token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        start(credentials: StaticTokenCredentials(token: trimmed), method: .developerToken, persistToken: trimmed)
    }

    /// After "Sign in with Fastmail" completes.
    func startOAuth(tokens: OAuthTokens, metadata: OAuthServerMetadata) {
        let nextGeneration = generation + 1
        let credentials = OAuthCredentials(
            tokens: tokens, metadata: metadata, oauth: FastmailOAuth(), store: KeychainTokenStore(),
            onSignedOut: { [weak self] error in
                Task { @MainActor in
                    guard let self, self.isLive(nextGeneration) else { return }
                    self.authorizationExpired(error)
                }
            })
        start(credentials: credentials, method: .oauth, persistToken: nil)
        oauthCredentials = credentials
        fastmailCalendar = tokens.calendarResource.map { _ in FastmailCalendar(credentials: credentials) }
    }

    /// A calendar grant must authenticate to the exact mailbox already open in Veery.
    func authorizeCalendar(tokens: OAuthTokens, metadata: OAuthServerMetadata, generation expectedGeneration: Int,
                           account expectedAccount: String) async throws {
        let verification = JMAPClient(credentials: StaticTokenCredentials(token: tokens.accessToken),
                                      transport: NoRedirectTransport())
        try await verification.connect()
        guard verification.accountKey == expectedAccount else {
            throw JMAPError.unsupported("Choose the same Fastmail account you use for mail in Veery.")
        }
        // Confirm CalDAV accepts the grant before replacing working mail credentials.
        let candidate = OAuthCredentials(tokens: tokens, metadata: metadata, oauth: FastmailOAuth(),
                                         store: ValidationTokenStore(), onSignedOut: { _ in })
        _ = try await FastmailCalendar(credentials: candidate).calendars()
        let verifiedGrant = await candidate.current()
        try Task.checkCancellation()
        guard isLive(expectedGeneration), accountKey == expectedAccount, phase == .ready, !signingOut else {
            throw CancellationError()
        }

        if let oauthCredentials {
            try await oauthCredentials.replaceGrant(verifiedGrant, metadata: metadata)
            guard isLive(expectedGeneration), !signingOut else { return }
            AuthStore.saveMetadata(metadata)
            fastmailCalendar = FastmailCalendar(credentials: oauthCredentials)
        } else {
            if let calendarCredentials {
                try await calendarCredentials.replaceGrant(verifiedGrant, metadata: metadata)
                guard isLive(expectedGeneration), !signingOut else { return }
                AuthStore.saveMetadata(metadata, calendarOnly: true)
            } else {
                try AuthStore.saveOAuth(tokens: verifiedGrant, metadata: metadata, calendarOnly: true)
                defaults.set(expectedAccount, forKey: "oauth.calendar.accountKey")
                attachCalendar(tokens: verifiedGrant, metadata: metadata)
            }
        }
    }

    private func attachCalendar(tokens: OAuthTokens, metadata: OAuthServerMetadata) {
        let gen = generation
        let credentials = OAuthCredentials(
            tokens: tokens, metadata: metadata, oauth: FastmailOAuth(), store: AuthStore.calendarTokenStore,
            onSignedOut: { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isLive(gen), self.authMethod == .developerToken else { return }
                    self.calendarCredentials = nil
                    self.fastmailCalendar = nil
                }
            })
        calendarCredentials = credentials
        fastmailCalendar = FastmailCalendar(credentials: credentials)
    }

    private func start(credentials: CredentialProvider, method: AuthMethod, persistToken: String?) {
        generation += 1
        let gen = generation
        resetAccountState()
        let client = JMAPClient(credentials: credentials)
        self.client = client
        authMethod = method
        phase = .connecting
        lastError = nil
        // Paint instantly from the last account's cache. If the server reports a different
        // account, everything is cleared before anything from it is shown.
        if let last = defaults.string(forKey: "lastAccountKey") {
            adoptAccount(last, paintFromCache: true)
        }
        connect(client, gen: gen, persistToken: persistToken, attempt: 0)
    }

    /// Connects to Fastmail. With saved credentials it retries with backoff, so launching
    /// offline (or before Wi-Fi is up) recovers on its own.
    private func connect(_ client: JMAPClient, gen: Int, persistToken: String?, attempt: Int) {
        connectTask?.cancel()
        connectTask = Task {
            do {
                try await client.connect()
                guard isLive(gen) else { return }
                guard let key = client.accountKey else {
                    throw JMAPError.unsupported("This Fastmail sign-in doesn’t include access to mail.")
                }
                if key != accountKey {
                    // Don't cancel this task: it is the connection that just succeeded.
                    resetAccountState(keepConnection: true)
                    adoptAccount(key, paintFromCache: false)
                }
                defaults.set(key, forKey: "lastAccountKey")
                if authMethod == .developerToken, fastmailCalendar == nil,
                   defaults.string(forKey: "oauth.calendar.accountKey") == key,
                   let saved = AuthStore.loadOAuth(calendarOnly: true), saved.tokens.calendarResource != nil {
                    attachCalendar(tokens: saved.tokens, metadata: saved.metadata)
                }
                if let persistToken { try Keychain.save(token: persistToken) }
                async let boxes = client.mailboxes()
                async let ids = client.identities()
                let (mbs, _) = try await boxes
                let identityList = (try? await ids) ?? []
                guard isLive(gen) else { return }
                applyMailboxes(mbs)
                identities = identityList
                if case .mailbox(let id) = source, mailboxes.contains(where: { $0.id == id }) {
                    reloadList()
                } else if let inbox = mailbox(role: "inbox") {
                    source = .mailbox(inbox.id)
                }
                phase = .ready
                isOnline = true
                lastError = nil
                lastSync = Date()
                configureOutboxSender()
                outbox.resume()
                refreshArrivals(force: true)
                refreshStats(force: true)
                requestNotificationPermission()
                startPush(gen)
                startSnoozes(gen)
                loadContacts(gen)
            } catch {
                guard isLive(gen), !Task.isCancelled else { return }
                lastError = error.localizedDescription
                isOnline = false
                if case JMAPError.http(401, _) = error {
                    if authMethod == .developerToken { Keychain.delete() }
                    phase = .signedOut
                    return
                }
                if phase == .connecting { phase = mailboxes.isEmpty ? .signedOut : .ready }
                guard persistToken == nil else { return }   // a fresh sign-in shows its error instead of retrying
                let delay = min(5 * pow(2, Double(attempt)), 120)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                if isLive(gen), client.session == nil {
                    connect(client, gen: gen, persistToken: persistToken, attempt: attempt + 1)
                }
            }
        }
    }

    /// Switches local storage to an account: cache, outbox, snoozes, contacts.
    func adoptAccount(_ key: String, paintFromCache: Bool) {
        accountKey = key
        cache = DiskCache(namespace: AccountStorage.namespace(for: key))
        let records = AccountStorage.recordsDirectory(for: key)
        outbox = OutboxController(storage: isDemo ? NullOutboxStorage() : FileOutboxStorage(url: records.appendingPathComponent("outbox.json")))
        outbox.onEvent = { [weak self] event in self?.handleOutboxEvent(event) }
        if !isDemo { outbox.load() }
        let snoozeStore = FileSnoozeStorage(url: records.appendingPathComponent("snoozes.json"))
        snoozeStorage = isDemo ? nil : snoozeStore
        snoozeRecords = isDemo ? [] : snoozeStore.load()
        contacts = cache.load([EmailAddress].self, "contacts") ?? []
        calendarLinks = cache.load([String: String].self, "calendarLinks") ?? [:]
        guard paintFromCache, let cachedBoxes = cache.load([Mailbox].self, "mailboxes"), !cachedBoxes.isEmpty else { return }
        mailboxes = cachedBoxes
        if let inbox = mailbox(role: "inbox") {
            source = .mailbox(inbox.id)
            messages = cache.load([EmailSummary].self, "list-\(inbox.id)") ?? []
        }
        phase = .ready
    }

    /// Cancels all background work and forgets everything derived from the current account.
    private func resetAccountState(keepConnection: Bool = false) {
        for task in [pushTask, refreshTask, listTask, threadTask, markReadTask] { task?.cancel() }
        pendingKeywords = PendingKeywords()
        if !keepConnection {
            connectTask?.cancel()
            oauthCredentials = nil
            calendarCredentials = nil
            fastmailCalendar = nil
        }
        pushTask = nil; refreshTask = nil; listTask = nil; threadTask = nil
        snoozeTimer?.invalidate(); snoozeTimer = nil
        outbox.shutdown()
        mailboxes = []; identities = []; messages = []; thread = []; selection = []; contacts = []
        sourceStorage = .mailbox("")
        totalInSource = nil; isLoadingList = false; isLoadingThread = false
        emailState = nil; threadCache = [:]; threadCacheOrder = []; openedRowId = nil
        mailVolume = nil; volumeRefreshedAt = .distantPast; inboxRecent = []; cardStats = CardStatValues(); recentMeta = []
        statsRefreshedAt = .distantPast; metaRefreshedAt = .distantPast
        notifiedIds = []; snoozeRecords = []; snoozeStorage = nil
        pendingPermanentDelete = nil
        quickReplies = [:]
        newContact = nil
        newEvent = nil
        calendarLinks = [:]
        appointmentResults = [:]
        workspace = .mail
        accountKey = nil
        BodyCache.clear()
        ai.clearAccountState()
    }

    // MARK: Sign-out

    /// Asks first when signing out would leave unsent mail, snoozes or open drafts.
    func requestSignOut() {
        let unsent = outbox.items.filter {
            switch $0.state { case .sentWithProblem: return false; default: return true }
        }.count
        let snoozed = snoozeRecords.filter { !$0.isFinished }.count
        let open = composeDrafts.count + quickReplies.values.filter { !$0.isEmpty }.count
        if unsent == 0 && snoozed == 0 && open == 0 {
            Task { await performSignOut(sendUnsent: false, returnSnoozed: false) }
        } else {
            signOutReview = SignOutReview(unsent: unsent, snoozed: snoozed, openDrafts: open)
        }
    }

    /// - Unsent messages are either sent now or kept as drafts on Fastmail (never dropped).
    /// - Snoozed mail is either returned now or stays in Later; its records are kept on this
    ///   Mac so signing back in to the same account returns it on time.
    /// - Open compose windows are saved as drafts and closed.
    func performSignOut(sendUnsent: Bool, returnSnoozed: Bool) async {
        guard !signingOut else { return }
        signingOut = true
        defer { signingOut = false }
        let gen = generation
        if sendUnsent {
            for item in outbox.items where item.state == .held || item.isInUndoWindow { outbox.sendNow(item.id) }
            _ = await outbox.waitForInFlight(timeout: 20)
        }
        await keepUnsentAsDrafts()
        if returnSnoozed { await wakeAllSnoozesNow() }
        stageQuickRepliesAsDrafts()
        for id in Array(composeDrafts.keys) {
            _ = await saveDraft(id)
            closeComposer(id)
        }
        guard isLive(gen) else { return }
        if let oauthCredentials, let saved = AuthStore.loadOAuth() {
            let latest = await oauthCredentials.endSession()
            await FastmailOAuth().revoke(latest, metadata: saved.metadata)
        }
        if let calendarCredentials, let saved = AuthStore.loadOAuth(calendarOnly: true) {
            let latest = await calendarCredentials.endSession()
            await FastmailOAuth().revoke(latest, metadata: saved.metadata)
        }
        guard isLive(gen) else { return }
        AuthStore.clearOAuth()
        AuthStore.clearOAuth(calendarOnly: true)
        defaults.removeObject(forKey: "oauth.calendar.accountKey")
        Keychain.delete()
        cache.clear()
        if let key = accountKey {
            try? FileManager.default.removeItem(at: AccountStorage.recordsDirectory(for: key).appendingPathComponent("outbox.json"))
        }
        generation += 1
        resetAccountState()
        client = nil
        authMethod = nil
        defaults.removeObject(forKey: "lastAccountKey")
        phase = .signedOut
        signOutReview = nil
        NSApp.dockTile.badgeLabel = nil
    }

    /// Unsent outbox items without a server draft get one, so signing out never loses them.
    private func keepUnsentAsDrafts() async {
        guard let client, let drafts = mailbox(role: "drafts") else { return }
        for item in outbox.items {
            switch item.state {
            case .queued, .held, .failed:
                if item.serverDraftId == nil {
                    _ = try? await client.createDraft(item.message, draftsId: drafts.id)
                }
                _ = outbox.takeBack(item.id)
            default:
                break
            }
        }
    }

    private func authorizationExpired(_ error: OAuthError) {
        lastError = error.localizedDescription
        outbox.suspendForQuit()
        phase = .signedOut
    }

    // MARK: Mailboxes

    func mailbox(role: String) -> Mailbox? { mailboxes.first { $0.role == role } }
    func mailbox(id: String) -> Mailbox? { mailboxes.first { $0.id == id } }

    var currentMailboxId: String? {
        if case .mailbox(let id) = source { return id }
        return nil
    }

    var sourceTitle: String {
        switch source {
        case .mailbox(let id): return mailbox(id: id)?.name ?? "Mail"
        case .flagged: return "Flagged"
        case .unread: return "Unread"
        case .search: return "Search"
        case .linkedMessage: return "Conversation"
        }
    }

    /// Mailboxes as a depth-annotated tree, system folders first.
    var mailboxTree: [(mailbox: Mailbox, depth: Int)] {
        let children = Dictionary(grouping: mailboxes, by: { $0.parentId ?? "" })
        func sorted(_ list: [Mailbox]) -> [Mailbox] {
            list.sorted { ($0.roleRank, $0.sortOrder, $0.name.lowercased()) < ($1.roleRank, $1.sortOrder, $1.name.lowercased()) }
        }
        var out: [(mailbox: Mailbox, depth: Int)] = []
        func walk(_ parent: String, _ depth: Int) {
            for mb in sorted(children[parent] ?? []) {
                out.append((mailbox: mb, depth: depth))
                walk(mb.id, depth + 1)
            }
        }
        walk("", 0)
        return out
    }

    func applyMailboxes(_ list: [Mailbox]) {
        mailboxes = list
        cache.save(list, "mailboxes")
        let unread = mailbox(role: "inbox")?.unreadThreads ?? 0
        NSApp.dockTile.badgeLabel = unread > 0 ? "\(unread)" : nil
        if !isDemo, let inbox = mailbox(role: "inbox") { StreakLedger.record(inboxCount: inbox.totalThreads) }
        configureOutboxSender()
    }

    func configureOutboxSender() {
        guard !isDemo, let client, let drafts = mailbox(role: "drafts"), let sent = mailbox(role: "sent") else { return }
        outbox.sender = JMAPOutboxSender(client: client, draftsId: drafts.id, sentId: sent.id)
    }

    var supportsMaskedEmail: Bool { client?.session?.supportsMaskedEmail ?? false }

    // MARK: List loading

    private func sourceChanged() {
        if case .search = source {} else {
            // Leaving search (e.g. clicking a mailbox) empties the search field.
            searchSnippets = [:]
            if !searchText.isEmpty { searchText = "" }
            searchOrigin = nil
            searchInCurrentMailbox = false
        }
        selection = []
        openedRowId = nil
        thread = []
        if isDemo {
            if case .linkedMessage(let id) = source {
                messages = demoMessages.filter { $0.id == id }
                selection = Set(messages.map(\.id))
                selectionChanged()
            } else if case .search(let query) = source, !SearchQuery.parse(query).correspondents.isEmpty {
                let emails = Set(SearchQuery.parse(query).correspondents.map { $0.lowercased() })
                messages = demoMessages.filter {
                    (($0.from ?? []) + ($0.to ?? [])).contains { emails.contains($0.email.lowercased()) }
                }
            } else if case .search(let query) = source {
                (messages, searchSnippets) = Self.demoSearch(query, in: demoMessages)
                totalInSource = messages.count
            } else {
                messages = currentMailboxId == mailbox(role: "inbox")?.id ? demoMessages : []
            }
            return
        }
        if case .mailbox(let id) = source {
            messages = cache.load([EmailSummary].self, "list-\(id)") ?? []
        } else {
            messages = []
        }
        reloadList()
    }

    var excludedFromSearch: [String] {
        ["trash", "junk"].compactMap { mailbox(role: $0)?.id }
    }

    private func currentFilter() -> [String: Any] {
        switch source {
        case .mailbox(let id):
            return ["inMailbox": id]
        case .flagged:
            return ["hasKeyword": "$flagged", "inMailboxOtherThan": excludedFromSearch]
        case .unread:
            var f: [String: Any] = ["notKeyword": "$seen"]
            if let inbox = mailbox(role: "inbox") { f["inMailbox"] = inbox.id }
            return f
        case .linkedMessage: return [:]
        case .search(let text):
            let q = SearchQuery.parse(text)
            return q.filter(defaultMailboxId: searchScopeMailboxId, excludedMailboxIds: excludedFromSearch) { name in
                let lower = name.lowercased()
                return self.mailboxes.first { $0.role == lower || $0.name.lowercased() == lower }?.id
            }
        }
    }

    /// Reloads the visible list. A newer request (or another view) always wins: an older
    /// response can't replace the list or clear the newer request's spinner.
    func reloadList() {
        guard let client, client.session != nil else { return }
        listTask?.cancel()
        listRequest += 1
        let req = listRequest, gen = generation
        let filter = currentFilter()
        let src = source
        let limit = max(60, min(messages.count, 250))
        isLoadingList = true
        listTask = Task {
            defer { if self.listRequest == req { self.isLoadingList = false } }
            do {
                if case .linkedMessage(let id) = src {
                    let linked = try await client.summaries(ids: [id])
                    guard isLive(gen), listRequest == req, source == src, !Task.isCancelled else { return }
                    messages = linked
                    totalInSource = linked.count
                    if selection.isEmpty {
                        selection = Set(linked.map(\.id))
                        selectionChanged()
                    }
                    return
                }
                let issued = Date()
                let page = try await client.queryEmails(filter: filter, limit: limit)
                guard isLive(gen), listRequest == req, source == src, !Task.isCancelled else { return }
                pendingKeywords.prune(now: Date())
                messages = pendingKeywords.apply(to: page.emails, issuedAt: issued)
                totalInSource = page.total
                if case .search = src { loadSnippets(filter: filter, ids: page.emails.map(\.id), append: false) }
                if let s = page.emailState { emailState = s }
                lastSync = Date()
                if case .mailbox(let id) = src { cache.save(page.emails, "list-\(id)") }
                isOnline = true
                notifyNew(page.emails)
            } catch is CancellationError {
            } catch {
                if isLive(gen), listRequest == req, !Task.isCancelled { report(error) }
            }
        }
    }

    func loadMoreIfNeeded(current row: EmailSummary) {
        guard let client, !isLoadingList,
              row.id == messages.last?.id,
              messages.count < (totalInSource ?? Int.max) else { return }
        listRequest += 1
        let req = listRequest, gen = generation
        let filter = currentFilter()
        let src = source
        let position = messages.count
        isLoadingList = true
        listTask = Task {
            defer { if self.listRequest == req { self.isLoadingList = false } }
            do {
                let issued = Date()
                let page = try await client.queryEmails(filter: filter, position: position, limit: 80)
                // Only append to the exact list this page continues.
                guard isLive(gen), listRequest == req, source == src, messages.count == position else { return }
                let known = Set(messages.map(\.id))
                let added = pendingKeywords.apply(to: page.emails, issuedAt: issued).filter { !known.contains($0.id) }
                messages += added
                if case .search = src { loadSnippets(filter: filter, ids: added.map(\.id), append: true) }
            } catch {
                if isLive(gen), listRequest == req { report(error) }
            }
        }
    }

    // MARK: Push sync

    private func startPush(_ gen: Int) {
        pushTask?.cancel()
        guard let client else { return }
        pushTask = Task {
            for await types in client.pushEvents() {
                guard isLive(gen) else { break }
                if types.contains("Email") || types.contains("Mailbox") || types.contains("Thread") {
                    scheduleRefresh()
                }
            }
        }
    }

    /// Coalesces bursts of push events into a single round trip.
    func scheduleRefresh() {
        refreshTask?.cancel()
        let gen = generation
        refreshTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, isLive(gen) else { return }
            await syncNow()
        }
    }

    func syncNow() async {
        guard let client, client.session != nil else { return }
        let gen = generation
        lastSync = Date()
        do {
            async let boxes = client.mailboxes()   // runs alongside the delta sync
            if let state = emailState {
                var since = state
                var changedThreads = Set<String>()
                var more = true
                while more {
                    let issued = Date()
                    let changes = try await client.emailChanges(since: since)
                    let changed = pendingKeywords.apply(to: try await client.summaries(ids: changes.changed), issuedAt: issued)
                    guard isLive(gen) else { return }
                    changedThreads.formUnion(changed.map(\.threadId))
                    let destroyed = Set(changes.destroyed)
                    if !destroyed.isEmpty || !changed.isEmpty {
                        let byId = Dictionary(changed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                        messages = messages.compactMap { row in
                            if destroyed.contains(row.id) { return nil }
                            return byId[row.id] ?? row
                        }
                    }
                    notifyNew(changed)
                    since = changes.newState
                    more = changes.hasMoreChanges
                }
                emailState = since
                for t in changedThreads { threadCache[t] = nil }
                if let open = thread.first?.threadId, changedThreads.contains(open) {
                    refreshOpenThread()
                }
            }
            let (mbs, _) = try await boxes
            guard isLive(gen) else { return }
            applyMailboxes(mbs)
            isOnline = true
            lastSync = Date()
            reloadList()
            refreshArrivals()
            refreshStats()
        } catch JMAPError.method("cannotCalculateChanges", _) {
            guard isLive(gen) else { return }
            emailState = nil
            reloadList()
        } catch {
            if isLive(gen) { report(error) }
        }
    }

    /// Called when the app comes to the front: catch up if push has been quiet for a while.
    func refreshIfStale() {
        guard phase == .ready, !isDemo, Date().timeIntervalSince(lastSync) > 60 else { return }
        scheduleRefresh()
    }

    // MARK: Contacts

    func loadContacts(_ gen: Int) {
        guard let client, defaults.object(forKey: "contacts.enabled") as? Bool ?? true else { return }
        Task {
            guard let list = try? await client.contacts(), isLive(gen) else { return }
            contacts = list
            cache.save(list, "contacts")
        }
    }

    // MARK: Appointments in email

    /// Appointment found in each email (nil when there isn't one), computed once per message.
    @ObservationIgnored private var appointmentResults: [String: DetectedAppointment?] = [:]

    var suggestsAppointments: Bool { defaults.object(forKey: "appointments.suggest") as? Bool ?? true }

    func isAppointmentAdded(_ messageID: String) -> Bool { calendarLinks.values.contains(messageID) }

    func isAppointmentDismissed(_ messageID: String) -> Bool {
        (defaults.stringArray(forKey: "appointments.dismissed") ?? []).contains(messageID)
    }

    func dismissAppointment(_ messageID: String) {
        var list = defaults.stringArray(forKey: "appointments.dismissed") ?? []
        list.append(messageID)
        defaults.set(Array(list.suffix(500)), forKey: "appointments.dismissed")
    }

    /// Looks for an appointment: an attached invitation first, then booking markup, then the
    /// text. Runs on the Mac; only an attached .ics file is downloaded (from Fastmail).
    func appointment(in email: EmailDetail) async -> DetectedAppointment? {
        if let known = appointmentResults[email.id] { return known }
        var invitations: [String] = []
        if let client {
            for part in email.attachments ?? [] where Self.isCalendarFile(part) {
                guard let blob = part.blobId, (part.size ?? 0) < 512_000,
                      let data = try? await client.download(blobId: blob, name: part.name ?? "invite.ics", type: part.type),
                      let text = String(data: data, encoding: .utf8) else { continue }
                invitations.append(text)
            }
        }
        let found = await Task.detached(priority: .utility) {
            AppointmentDetector.detect(email, icsTexts: invitations)
        }.value
        appointmentResults[email.id] = found
        return found
    }

    static func isCalendarFile(_ part: EmailBodyPart) -> Bool {
        part.type.lowercased().hasPrefix("text/calendar") || part.type.lowercased() == "application/ics"
            || (part.name ?? "").lowercased().hasSuffix(".ics")
    }

    /// Message → Add to Calendar…: uses the appointment found in the open message, or starts
    /// an event titled with its subject if none was found.
    func addOpenMessageToCalendar() {
        guard let email = thread.last else { return }
        Task {
            if let found = await appointment(in: email) {
                addToCalendar(found, from: email)
            } else {
                newEvent = EventDraft(title: email.subject ?? "", mailID: email.id)
                workspace = .calendar
            }
        }
    }

    /// Opens the event editor in Calendar, filled in from the appointment.
    func addToCalendar(_ appointment: DetectedAppointment, from email: EmailDetail) {
        var notes = appointment.notes ?? ""
        if let number = appointment.confirmationNumber, !notes.contains(number) {
            notes += (notes.isEmpty ? "" : "\n") + "Confirmation: \(number)"
        }
        newEvent = EventDraft(title: appointment.title, start: appointment.start, mailID: email.id,
                              end: appointment.resolvedEnd(), allDay: appointment.allDay,
                              location: appointment.location ?? "", notes: notes)
        workspace = .calendar
    }

    func calendarMessage(for eventID: String) -> String? {
        calendarLinks[eventID]
    }

    func linkCalendarEvent(_ eventID: String, to messageID: String) {
        calendarLinks[eventID] = messageID
        cache.save(calendarLinks, "calendarLinks")
    }

    func showLinkedMessage(_ id: String) {
        source = .linkedMessage(id)
        workspace = .mail
    }

    func findCorrespondence(_ addresses: [EmailAddress]) {
        guard !addresses.isEmpty else { return }
        let query = addresses.map { "with:\($0.email)" }.joined(separator: " ")
        workspace = .mail
        runSearch(query)
    }

    func recentCorrespondence(_ addresses: [EmailAddress]) async throws -> [EmailSummary] {
        guard !addresses.isEmpty else { return [] }
        if isDemo {
            let emails = Set(addresses.map { $0.email.lowercased() })
            return Array(demoMessages.filter { message in
                ((message.from ?? []) + (message.to ?? [])).contains { emails.contains($0.email.lowercased()) }
            }.prefix(6))
        }
        guard let client else { throw JMAPError.notConnected }
        var query = SearchQuery()
        query.correspondents = addresses.map(\.email)
        let filter = query.filter(defaultMailboxId: nil, excludedMailboxIds: excludedFromSearch) { _ in nil }
        return try await client.queryEmails(filter: filter, limit: 6).emails
    }

    // MARK: Reading

    var selectedRows: [EmailSummary] { messages.filter { selection.contains($0.id) } }

    func selectionChanged() {
        guard selection.count == 1, let row = selectedRows.first else {
            openedRowId = nil
            if selection.isEmpty { thread = [] }
            return
        }
        // The list view and keyboard navigation can both report the same change;
        // opening twice would cancel and repeat the network request.
        guard row.id != openedRowId else { return }
        openedRowId = row.id
        open(row)
    }

    /// True in Sent and Drafts, where rows should show who the message is to.
    var showsRecipients: Bool {
        guard let id = currentMailboxId, let role = mailbox(id: id)?.role else { return false }
        return role == "sent" || role == "drafts"
    }

    func clearSearch() {
        searchText = ""
        searchSnippets = [:]
        if case .search = source {
            if let origin = searchOrigin, origin != source { source = origin }
            else if let inbox = mailbox(role: "inbox") { source = .mailbox(inbox.id) }
        }
        searchOrigin = nil
        searchInCurrentMailbox = false
    }

    // MARK: Search

    /// The mailbox a "this mailbox" search is limited to.
    var searchScopeMailboxId: String? {
        guard searchInCurrentMailbox, case .mailbox(let id)? = searchOrigin else { return nil }
        return id
    }

    var searchOriginMailboxName: String? {
        guard case .mailbox(let id)? = searchOrigin else { return nil }
        return mailbox(id: id)?.name
    }

    /// Runs (or refreshes) a search. `record` adds it to recent searches (on Return).
    func runSearch(_ raw: String, record: Bool = false) {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { clearSearch(); return }
        if case .search = source {} else { searchOrigin = source }
        if searchText != raw { searchText = raw }
        if record { rememberSearch(text) }
        if source == .search(text) { reloadList() } else { source = .search(text) }
    }

    /// Demo mode has no server: match words and senders locally and fake the highlights.
    static func demoSearch(_ text: String, in rows: [EmailSummary]) -> ([EmailSummary], [String: SearchSnippet]) {
        let q = SearchQuery.parse(text)
        let words = q.text.flatMap { $0.lowercased().split(separator: " ").map(String.init) }
        let froms = q.from.map { $0.lowercased() }
        var snippets: [String: SearchSnippet] = [:]
        let found = rows.filter { row in
            let sender = (row.from ?? []).map { ($0.name ?? "") + " " + $0.email }.joined(separator: " ").lowercased()
            let haystack = [row.subject ?? "", row.preview ?? "", sender].joined(separator: " ").lowercased()
            guard words.allSatisfy({ haystack.contains($0) }), froms.allSatisfy({ sender.contains($0) }) else { return false }
            if q.hasAttachment == true && !row.hasAttachment { return false }
            if q.unread == true && !row.isUnread { return false }
            func mark(_ s: String?) -> HighlightedText? {
                guard var html = s, !words.isEmpty else { return nil }
                for w in words {
                    if let r = html.range(of: w, options: .caseInsensitive) {
                        html.replaceSubrange(r, with: "<mark>" + html[r] + "</mark>")
                    }
                }
                return HighlightedText(snippetHTML: html)
            }
            snippets[row.id] = SearchSnippet(emailId: row.id, subject: mark(row.subject), preview: mark(row.preview))
            return true
        }
        return (found, snippets)
    }

    func setSearchScope(currentMailbox: Bool) {
        guard searchInCurrentMailbox != currentMailbox else { return }
        searchInCurrentMailbox = currentMailbox
        if case .search = source { reloadList() }
    }

    var recentSearches: [String] {
        (defaults.stringArray(forKey: "search.recents") ?? [])
    }

    func rememberSearch(_ text: String) {
        var list = recentSearches.filter { $0.caseInsensitiveCompare(text) != .orderedSame }
        list.insert(text, at: 0)
        defaults.set(Array(list.prefix(12)), forKey: "search.recents")
    }

    func clearRecentSearches() { defaults.removeObject(forKey: "search.recents") }

    /// Highlighted excerpts for results, fetched after the list so results appear immediately.
    func loadSnippets(filter: [String: Any], ids: [String], append: Bool) {
        guard let client, !ids.isEmpty, case .search = source else { return }
        let gen = generation, src = source
        Task {
            guard let found = try? await client.searchSnippets(filter: filter, emailIds: ids),
                  isLive(gen), source == src else { return }
            if append { searchSnippets.merge(found) { _, new in new } } else { searchSnippets = found }
        }
    }

    /// Names of the mailboxes a message is filed in, for search results across all mail.
    func mailboxNames(for row: EmailSummary) -> [String] {
        row.mailboxIds.filter(\.value).compactMap { mailbox(id: $0.key)?.name }.sorted()
    }

    func open(_ row: EmailSummary) {
        threadTask?.cancel()
        scheduleMarkRead(row)
        if let cached = threadCache[row.threadId] {
            showThread(cached)
        } else {
            thread = []
            isLoadingThread = true
        }
        let tid = row.threadId, gen = generation
        threadTask = Task {
            if threadCache[tid] == nil {
                do {
                    let issued = Date()
                    let emails = pendingKeywords.apply(to: try await client?.thread(tid) ?? [], issuedAt: issued)
                    guard !Task.isCancelled, isLive(gen) else { return }
                    remember(thread: emails, id: tid)
                    if selectedRows.first?.threadId == tid { showThread(emails) }
                    // The row shows the newest message; an older one in the conversation may be unread.
                    if !row.isUnread, emails.contains(where: \.isUnread) { scheduleMarkRead(row, force: true) }
                } catch {
                    if !Task.isCancelled, isLive(gen) {
                        openedRowId = nil   // allow a retry by selecting the row again
                        report(error)
                    }
                }
                if isLive(gen) { isLoadingThread = false }
            }
            prefetch(after: row, gen: gen)
        }
    }

    /// Marks the opened conversation read (after the delay set in Settings), independently of
    /// loading its messages, so a slow or failed load can't leave it unread.
    func scheduleMarkRead(_ row: EmailSummary, force: Bool = false) {
        markReadTask?.cancel()
        let delay = defaults.double(forKey: "markReadDelay")
        guard delay >= 0, row.isUnread || force else { return }
        let gen = generation, tid = row.threadId
        markReadTask = Task {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled, isLive(gen), isShowing(thread: tid) else { return }
            let current = messages.first { $0.threadId == tid } ?? row
            guard current.isUnread || force else { return }
            setRead(true, rows: [current], showToast: false)
        }
    }

    /// Clicking the message that's already open: if it shows unread, mark it read again.
    func markOpenRowRead(_ row: EmailSummary) {
        guard row.isUnread, defaults.double(forKey: "markReadDelay") >= 0 else { return }
        setRead(true, rows: [row], showToast: false)
    }

    private func isShowing(thread tid: String) -> Bool {
        selection.count == 1 && (selectedRows.first?.threadId == tid || thread.first?.threadId == tid)
    }

    private func showThread(_ emails: [EmailDetail]) {
        expandedOnOpen = Set(emails.filter(\.isUnread).map(\.id))
        thread = emails
    }

    func refreshOpenThread() {
        guard let tid = thread.first?.threadId, let client else { return }
        let gen = generation
        Task {
            let issued = Date()
            if let fetched = try? await client.thread(tid), isLive(gen) {
                let emails = pendingKeywords.apply(to: fetched, issuedAt: issued)
                remember(thread: emails, id: tid)
                if thread.first?.threadId == tid { thread = emails }
            }
        }
    }

    /// Warm the next two conversations so j/k feels instant.
    private func prefetch(after row: EmailSummary, gen: Int) {
        guard let idx = messages.firstIndex(where: { $0.id == row.id }), let client else { return }
        let next = messages.dropFirst(idx + 1).prefix(2).map(\.threadId).filter { threadCache[$0] == nil }
        for tid in next {
            Task(priority: .utility) {
                let issued = Date()
                if let emails = try? await client.thread(tid), isLive(gen) {
                    remember(thread: pendingKeywords.apply(to: emails, issuedAt: issued), id: tid)
                }
            }
        }
    }

    func remember(thread emails: [EmailDetail], id: String) {
        threadCache[id] = emails
        threadCacheOrder.removeAll { $0 == id }
        threadCacheOrder.append(id)
        while threadCacheOrder.count > 40 {
            threadCache[threadCacheOrder.removeFirst()] = nil
        }
    }

    func moveSelection(_ delta: Int) {
        guard !messages.isEmpty else { return }
        let current = messages.firstIndex { selection.contains($0.id) } ?? (delta > 0 ? -1 : messages.count)
        let next = min(max(current + delta, 0), messages.count - 1)
        selection = [messages[next].id]
        selectionChanged()
    }

    // MARK: Unsubscribe

    /// Only ever called from an explicit user action. One-click additionally asks for confirmation
    /// in the reader before calling `confirmOneClickUnsubscribe`.
    func unsubscribe(_ email: EmailDetail) {
        switch UnsubscribePolicy.option(for: email) {
        case .oneClick(let url):
            let alert = NSAlert()
            alert.messageText = "Unsubscribe from \(email.from?.first?.displayName ?? url.host ?? "this list")?"
            alert.informativeText = "Veery Mail will send one unsubscribe request to \(url.host ?? "the sender"). "
                + "No cookies, account details or other information are sent with it."
            alert.addButton(withTitle: "Unsubscribe")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { confirmOneClickUnsubscribe(url) }
        case .browser(let url):
            NSWorkspace.shared.open(url)
        case .mailto(let url):
            composeMailto(url, defaultSubject: "unsubscribe")
        case .none:
            showToast("This message has no unsubscribe link.", undo: nil)
        }
    }

    func confirmOneClickUnsubscribe(_ url: URL) {
        Task {
            do {
                try await OneClickUnsubscriber().post(url)
                showToast("Unsubscribed", undo: nil)
            } catch {
                report(error)
            }
        }
    }

    /// "Top senders today" → unsubscribe using that sender's newest message.
    func unsubscribeFromSender(_ rows: [EmailSummary]) {
        guard let latest = rows.max(by: { $0.receivedAt < $1.receivedAt }), let client else { return }
        let gen = generation
        Task {
            guard let detail = try? await client.details(ids: [latest.id]).first, isLive(gen) else {
                return report(JMAPError.notConnected)
            }
            unsubscribe(detail)
        }
    }

    // MARK: Notifications

    var notificationsAvailable: Bool { Bundle.main.bundleIdentifier != nil }

    private func requestNotificationPermission() {
        guard notificationsAvailable else { return }
        UNUserNotificationCenter.current().setNotificationCategories([MailNotification.category])
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func notifyNew(_ emails: [EmailSummary]) {
        guard notificationsAvailable, defaults.object(forKey: "notifications") as? Bool ?? true,
              let inbox = mailbox(role: "inbox") else { return }
        let fresh = emails.filter {
            $0.mailboxIds[inbox.id] == true && $0.isUnread && $0.receivedAt > launchedAt
                && !notifiedIds.contains($0.id)
        }
        guard !fresh.isEmpty else { return }
        notifiedIds.formUnion(fresh.map(\.id))
        if NSApp.isActive { return }
        let showPreview = defaults.object(forKey: "notifications.preview") as? Bool ?? true
        for email in fresh.prefix(3) {
            let content = UNMutableNotificationContent()
            content.title = email.from?.first?.cleaned.name ?? email.sender
            if showPreview {
                content.subtitle = email.displaySubject
                content.body = email.preview ?? ""
            } else {
                content.body = "New message"
            }
            content.threadIdentifier = email.threadId
            content.categoryIdentifier = MailNotification.categoryId
            content.userInfo = [MailNotification.threadKey: email.threadId]
            content.sound = .default
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: email.id, content: content, trigger: nil))
        }
    }

    // MARK: Feedback

    func showToast(_ message: String, undo: (@MainActor () -> Void)?) {
        present(Toast(message: message, undo: undo))
    }

    func present(_ t: Toast) {
        toast = t
        Task {
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            if toast?.id == t.id { toast = nil }
        }
    }

    func report(_ error: Error) {
        if error is CancellationError { return }
        if let url = error as? URLError, [.notConnectedToInternet, .networkConnectionLost, .timedOut].contains(url.code) {
            isOnline = false
        }
        lastError = error.localizedDescription
        showToast(error.localizedDescription, undo: nil)
    }
}

/// Used before an account is known (and in demo mode): keeps nothing on disk.
struct NullOutboxStorage: OutboxStorage {
    func load() -> [OutboxItem] { [] }
    func save(_ items: [OutboxItem]) throws {}
}

/// Candidate grants stay in memory until both Fastmail endpoints verify them.
private struct ValidationTokenStore: TokenStore {
    func load() -> OAuthTokens? { nil }
    func save(_ tokens: OAuthTokens) throws {}
    func clear() {}
}

/// Saved OAuth sign-in: tokens in the Keychain, server metadata (not secret) in preferences.
enum AuthStore {
    static let calendarTokenStore = KeychainTokenStore(account: "oauth.fastmail.calendar")

    static func loadOAuth(calendarOnly: Bool = false) -> (tokens: OAuthTokens, metadata: OAuthServerMetadata)? {
        guard let tokens = tokenStore(calendarOnly).load(),
              let data = UserDefaults.standard.data(forKey: metadataKey(calendarOnly)),
              let metadata = try? JSONDecoder().decode(OAuthServerMetadata.self, from: data) else { return nil }
        return (tokens, metadata)
    }

    static func saveOAuth(tokens: OAuthTokens, metadata: OAuthServerMetadata, calendarOnly: Bool = false) throws {
        try tokenStore(calendarOnly).save(tokens)
        saveMetadata(metadata, calendarOnly: calendarOnly)
    }

    static func saveMetadata(_ metadata: OAuthServerMetadata, calendarOnly: Bool = false) {
        UserDefaults.standard.set(try? JSONEncoder().encode(metadata), forKey: metadataKey(calendarOnly))
    }

    static func clearOAuth(calendarOnly: Bool = false) {
        tokenStore(calendarOnly).clear()
        UserDefaults.standard.removeObject(forKey: metadataKey(calendarOnly))
    }

    private static func metadataKey(_ calendarOnly: Bool) -> String {
        calendarOnly ? "oauth.calendar.metadata" : "oauth.metadata"
    }

    private static func tokenStore(_ calendarOnly: Bool) -> KeychainTokenStore {
        calendarOnly ? calendarTokenStore : KeychainTokenStore()
    }
}

extension EmailDetail {
    /// Plain text for quoting and drafts: the text part, or the HTML with tags removed.
    /// Deliberately avoids NSAttributedString's HTML import, which can load remote images.
    var plainTextFallback: String { plainTextFallbackForAI }
}
