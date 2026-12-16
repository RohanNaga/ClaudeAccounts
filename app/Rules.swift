// The decisions behind the menu and switching, kept free of AppKit, files and the network so the
// tests in tests/RulesTests.swift drive them directly: which account a Claude identity belongs to,
// how rows are labelled, which meters a row shows, the menu's settings, what Claude's log says,
// when auto-switch moves and to which account, how a quit request is followed to its end, and
// which stopped chats get a new message after a switch.

import Foundation

// MARK: - Accounts and identities

/// The account Claude is signed in to and the organization whose Code sessions it shows.
struct Identity: Hashable, Codable, Sendable {
    let account: String
    let org: String

    /// A row saved before organizations were tracked, whose organization no saved login names
    /// (13a.4). It needs sign-in, and Set Up learns its organization from the pair Claude holds.
    var orgUnknown: Bool { org.isEmpty }

    /// The pair Claude holds stands for this seat: the same pair, or, for a seat whose
    /// organization is not known yet, the same account in any organization.
    func matches(_ held: Identity) -> Bool { held == self || (orgUnknown && held.account == account) }
}

/// One row in the menu: one Claude login for one account in one organization.
/// An account that belongs to two organizations has two rows, one per organization.
struct AccountRecord: Codable, Identifiable, Equatable {
    let id: String
    /// The account's name, the same on every row of the account.
    var name: String
    /// The account's colour in the menu; empty shows the first colour no other account uses.
    var color: String
    var configDir: String
    var keychainService: String
    let email: String?
    let accountUuid: String?
    var orgName: String?
    /// The organization this row stands for. Older rows lack it until it is filled in on load.
    var orgUuid: String?
    /// A name someone gave this row's organization; nil shows the organization's own name.
    var orgLabel: String? = nil
    /// What the app calls this row: the account's name, then " · " and the organization when the
    /// account has more than one row. Set on load, never saved.
    var label = ""

    private enum CodingKeys: String, CodingKey {
        case id, name, color, configDir, keychainService, email, accountUuid, orgName, orgUuid, orgLabel
    }

    var configURL: URL { URL(fileURLWithPath: (configDir as NSString).expandingTildeInPath) }

    /// The organization's name as the app shows it: the name someone gave it, else its own name,
    /// with "Individual" for the one Claude names after the account's email.
    var organization: String { shownName(orgLabel) ?? defaultOrganizationName(orgName) }

    /// The account and organization this row stands for, once both are known.
    var identity: Identity? { accountUuid.flatMap { account in orgUuid.map { Identity(account: account, org: $0) } } }

    /// The key of this row's seat in the menu: its pair, or, while its organization is unknown,
    /// its account with an empty organization (13a.4).
    var seat: Identity { identity ?? Identity(account: accountUuid ?? id, org: "") }

    /// This row is the account's own personal organization, which Claude names after its email.
    var isPersonal: Bool { isPersonalOrganization(orgName) }
}

/// Claude names an account's own personal organization "<email>'s Organization".
func isPersonalOrganization(_ orgName: String?) -> Bool {
    guard let orgName else { return false }
    return orgName.contains("@") || orgName.hasSuffix("'s Organization") || orgName.hasSuffix("\u{2019}s Organization")
}

/// The app calls an account's personal organization "Individual". A team organization keeps its
/// name.
func defaultOrganizationName(_ orgName: String?) -> String {
    guard let orgName, !orgName.isEmpty else { return "Organization" }
    return isPersonalOrganization(orgName) ? "Individual" : orgName
}

/// An organization name that can name an account, which a team's name can and "Individual" can't.
func teamName(_ orgName: String?) -> String? {
    let name = defaultOrganizationName(orgName)
    return name == "Individual" || name == "Organization" ? nil : name
}

/// A name the app may show, or nil when it holds an email address or part of one. Claude names a
/// personal organization after its email, so no label, row, message or notification shows a name
/// with "@" in it.
func shownName(_ name: String?) -> String? {
    guard let name, !name.isEmpty, !name.contains("@") else { return nil }
    return name
}

extension Array where Element == AccountRecord {
    /// The row a Claude identity belongs to: the row for that account and organization, else the
    /// account's only row that names no organization yet.
    func row(for id: Identity?) -> AccountRecord? {
        guard let id else { return nil }
        if let exact = first(where: { $0.accountUuid == id.account && $0.orgUuid == id.org }) { return exact }
        let unnamed = filter { $0.accountUuid == id.account && $0.orgUuid == nil }
        return unnamed.count == 1 ? unnamed[0] : nil
    }

    /// The rows grouped by account, in the order each account first appears, so the menu shows
    /// one entry per account with its organizations beneath. A row with no account id stands alone.
    func groupedByAccount() -> [[AccountRecord]] {
        var groups: [[AccountRecord]] = []
        for row in self {
            if let uuid = row.accountUuid, let i = groups.firstIndex(where: { $0.first?.accountUuid == uuid }) {
                groups[i].append(row)
            } else {
                groups.append([row])
            }
        }
        return groups
    }

    /// The rows as the menu lists them: each account where it first appears, its organizations
    /// beneath it. This is also the order auto-switch tries them in.
    var inMenuOrder: [AccountRecord] { groupedByAccount().flatMap { $0 } }

    /// The rows after moving `row` one place up (`step` -1) or down (`step` 1) in the menu, or nil
    /// when it is already at that end. An organization entry moves among its account's
    /// organizations; any other row moves its whole account past the neighbouring account. The
    /// account keeps its name whichever organization comes first.
    func moved(_ row: AccountRecord, by step: Int, organization: Bool) -> [AccountRecord]? {
        var groups = groupedByAccount()
        guard let g = groups.firstIndex(where: { $0.contains { $0.id == row.id } }) else { return nil }
        if organization {
            guard let i = groups[g].firstIndex(where: { $0.id == row.id }), groups[g].indices.contains(i + step) else { return nil }
            let account = accountName(for: row)
            for k in groups[g].indices { groups[g][k].name = account }
            groups[g].swapAt(i, i + step)
        } else {
            guard groups.indices.contains(g + step) else { return nil }
            groups.swapAt(g, g + step)
        }
        return groups.flatMap { $0 }.labelled()
    }

    /// The organizations of `account` that Claude has opened (`opened`, with how many chats
    /// each holds) but no row stands for yet, most used first.
    func organizationsToAdd(account: String, opened: [(org: String, chats: Int)]) -> [String] {
        let added = Set(filter { $0.accountUuid == account }.compactMap(\.orgUuid))
        return opened.filter { !added.contains($0.org) }.sorted { $0.chats > $1.chats }.map(\.org)
    }

    /// The name of the account `row` belongs to, never an email: the name its first row was
    /// given, else its first organization's team name, else "Account N".
    func accountName(for row: AccountRecord) -> String {
        let groups = groupedByAccount()
        guard let g = groups.firstIndex(where: { $0.contains { $0.id == row.id } }) else {
            return shownName(row.name) ?? teamName(row.orgName) ?? "Account \(groups.count + 1)"
        }
        let first = groups[g][0]
        return shownName(first.name) ?? teamName(first.orgName) ?? "Account \(g + 1)"
    }

    /// The rows with their labels set: an account with one row is called by its name, and each
    /// row of an account with several is "<account> · <organization>". Names used to default to
    /// the email, so a name with one becomes the account's name; every other saved name is kept.
    func labelled() -> [AccountRecord] {
        var rows = self
        for group in groupedByAccount() {
            let account = rows.accountName(for: group[0])
            for (k, member) in group.enumerated() {
                guard let i = rows.firstIndex(where: { $0.id == member.id }) else { continue }
                // Before organizations had names of their own, a further row's name was its whole label;
                // one that isn't the old "<account> · <organization>" default was chosen for that organization.
                if k > 0, rows[i].orgLabel == nil, let saved = shownName(rows[i].name), saved != account,
                   !saved.hasSuffix(" · " + (rows[i].orgName ?? "")) { rows[i].orgLabel = saved }
                if shownName(rows[i].name) == nil { rows[i].name = account }
                rows[i].label = group.count > 1 ? "\(account) · \(rows[i].organization)" : account
            }
        }
        return rows
    }

    /// The rows after renaming `row`: an organization entry renames only its organization, and
    /// anything else renames the account on every one of its rows. An empty name, or one with an
    /// email in it, puts the default name back.
    func renamed(_ row: AccountRecord, to text: String, organization: Bool) -> [AccountRecord] {
        var rows = self
        let name = shownName(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if organization {
            guard let i = rows.firstIndex(where: { $0.id == row.id }) else { return rows }
            rows[i].orgLabel = name == defaultOrganizationName(rows[i].orgName) ? nil : name
            rows[i].name = rows.accountName(for: rows[i])
        } else {
            let ids = Set(rows.filter { $0.id == row.id || ($0.accountUuid != nil && $0.accountUuid == row.accountUuid) }.map(\.id))
            for i in rows.indices where ids.contains(rows[i].id) { rows[i].name = "" }
            let fallback = rows.accountName(for: row)
            for i in rows.indices where ids.contains(rows[i].id) { rows[i].name = name ?? fallback }
        }
        return rows.labelled()
    }
}

/// The app's accounts.json, the rows in menu order. Its format has not changed since rows gained
/// organizations, so a file an earlier version saved reads back as it was saved.
enum AccountsFile {
    private struct File: Codable { var accounts: [AccountRecord] }

    static func decode(_ data: Data) -> [AccountRecord]? { (try? JSONDecoder().decode(File.self, from: data))?.accounts }

    static func encode(_ accounts: [AccountRecord]) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(File(accounts: accounts))
    }
}

// MARK: - Usage

/// One usage window from Claude's usage service: how much of it is used and when it resets.
struct UsageWindow: Equatable {
    /// Percent used as the usage service reports it, unrounded; "out" is decided on this.
    let utilization: Double
    let resetsAt: Date?

    init(utilization: Double, resetsAt: Date?) {
        self.utilization = utilization
        self.resetsAt = resetsAt
    }

    /// One window of the usage response, such as its `five_hour` object. Nil when the response has
    /// no such window: the object is missing or null, or its utilization is null. Claude's own
    /// usage panels leave such a window out in exactly this case.
    init?(_ raw: Any?) {
        guard let dict = raw as? [String: Any], let util = dict["utilization"] as? Double else { return nil }
        utilization = util
        resetsAt = (dict["resets_at"] as? String).flatMap(Self.parseDate)
    }

    private static func parseDate(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }
}

/// A seat's Claude Code sign-in, the login its meters are read with, as its keychain item holds it.
/// Claude Code renews the access token with the refresh token until the refresh token's own fixed
/// deadline, a month or so after the sign-in; past it, or once Claude Code has cleared the tokens
/// after a refused renewal, only signing in again reads the seat.
enum UsageSignIn: Equatable {
    /// The access token has time left: ask the usage service with it.
    case usable
    /// The access token is out or nearly so, and the refresh token can still renew it.
    case renewable
    /// Neither token can read the seat: it needs signing in again.
    case signedOut

    /// `margin` is how much time the access token must have left to be used as it is.
    static func of(accessToken: String, expiresAt: Date, refreshToken: String?, refreshDeadline: Date?,
                   now: Date, margin: TimeInterval) -> UsageSignIn {
        let access = !accessToken.isEmpty
        if access, expiresAt.timeIntervalSince(now) > margin { return .usable }
        if let refresh = refreshToken, !refresh.isEmpty, refreshDeadline.map({ $0 > now }) ?? true { return .renewable }
        // No renewal left: the access token serves out whatever time it still has.
        return access && expiresAt > now ? .usable : .signedOut
    }
}

// MARK: - Settings

/// What the menu bar item shows next to its gauge.
enum MenuBarDisplay: String, Codable, CaseIterable, Identifiable {
    case gauge, gaugePercent, gaugeNamePercent
    var id: String { rawValue }
    var title: String {
        switch self {
        case .gauge: return "Gauge Only"
        case .gaugePercent: return "Gauge and Percentage"
        case .gaugeNamePercent: return "Gauge, Name and Percentage"
        }
    }
}

/// Which limit the gauge and percentage follow.
enum UsageMetric: String, Codable, CaseIterable, Identifiable {
    case fiveHour, weekly
    var id: String { rawValue }
    var title: String { self == .fiveHour ? "5-Hour Limit" : "Weekly Limit" }
}

/// Which seats the automatic switch tries first. Within each group, the menu's order decides.
enum SwitchOrder: String, Codable, CaseIterable, Identifiable {
    case topToBottom, personalFirst, organizationsFirst
    var id: String { rawValue }
    var title: String {
        switch self {
        case .topToBottom: return "Top to Bottom"
        case .personalFirst: return "Personal First"
        case .organizationsFirst: return "Organizations First"
        }
    }
}

/// Menu preferences, kept in settings.json in the app's state folder.
struct AppSettings: Codable, Equatable {
    var display: MenuBarDisplay = .gaugeNamePercent
    var metric: UsageMetric = .fiveHour
    /// Switch by itself when the account in use runs out of usage.
    var autoSwitch = true
    var switchOrder: SwitchOrder = .topToBottom
    /// Reopen Claude when it has been closed a while (KeepOpen). Off until the person turns it on.
    var keepClaudeOpen = false
    /// Accounts whose organizations the menu folds under the account's name. Empty at first, so
    /// every organization shows.
    var collapsed: Set<String> = []
    /// Seats whose row the person opened to both meters. Empty at first, so a new seat is one line.
    var expanded: Set<Identity> = []

    init() {}

    /// Each key is optional, so a settings file from an older version keeps what it has.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        display = try c.decodeIfPresent(MenuBarDisplay.self, forKey: .display) ?? .gaugeNamePercent
        metric = try c.decodeIfPresent(UsageMetric.self, forKey: .metric) ?? .fiveHour
        autoSwitch = try c.decodeIfPresent(Bool.self, forKey: .autoSwitch) ?? true
        switchOrder = try c.decodeIfPresent(SwitchOrder.self, forKey: .switchOrder) ?? .topToBottom
        keepClaudeOpen = try c.decodeIfPresent(Bool.self, forKey: .keepClaudeOpen) ?? false
        collapsed = try c.decodeIfPresent(Set<String>.self, forKey: .collapsed) ?? []
        expanded = try c.decodeIfPresent(Set<Identity>.self, forKey: .expanded) ?? []
    }

    /// Whether the menu shows the organizations of `account`.
    func showsOrganizations(of account: String) -> Bool { !collapsed.contains(account) }

    /// Show or fold away the organizations of `account`.
    mutating func setShowsOrganizations(of account: String, _ shown: Bool) {
        if shown { collapsed.remove(account) } else { collapsed.insert(account) }
    }

    /// Whether the menu opens `seat`'s row to both meters.
    func showsMeters(of seat: Identity) -> Bool { expanded.contains(seat) }

    /// Open `seat`'s row to both meters, or close it to one line.
    mutating func setShowsMeters(of seat: Identity, _ shown: Bool) {
        if shown { expanded.insert(seat) } else { expanded.remove(seat) }
    }

    /// Forget what the menu kept for seats and accounts no longer in it, so one added again
    /// starts as a new one does. No seats is a read of accounts.json that failed or found none, so
    /// it forgets nothing.
    mutating func keepMenuState(for seats: [Identity]) {
        guard !seats.isEmpty else { return }
        expanded.formIntersection(seats)
        collapsed.formIntersection(seats.map(\.account))
    }
}

// MARK: - Following a quit request

/// What the switch sees each time it looks while Claude decides whether to quit: the process and
/// its windows only. Claude's log is not read here; it was once silent through a whole prompt.
struct QuitObservation: Equatable {
    var claudeRunning: Bool
    /// One of Claude's alerts or sheets is on screen, found through Accessibility or as a new window.
    var promptOpen: Bool
}

/// What Accessibility showed of Claude's windows at one look during a quit. It holds no chat
/// content: each window's role and subrole, and the button titles on each alert or sheet.
struct QuitSurvey: Equatable {
    /// Each window as "role/subrole", and each sheet on one as its role.
    var windows: [String] = []
    /// The button titles on each alert window or sheet.
    var prompts: [[String]] = []
    /// A prompt with the Quit anyway button is open.
    var quitAnyway: Bool { prompts.contains { $0.contains(ClaudeUI.quitAnyway) } }
    /// An alert or sheet with buttons, none of them Quit anyway: a prompt the app can't answer.
    var promptWithoutQuitAnyway: Bool { !quitAnyway && prompts.contains { !$0.isEmpty } }
}

/// Follows one quit request to its end (model, section 6, step 2). A manual switch waits for the
/// person to answer Claude's prompt. An automatic one presses Quit anyway, looking for it again
/// at every look until Claude quits, and after `Limits.autoQuitWait` cancels the prompt and stops.
/// A prompt that closed while Claude still runs is the person's Cancel.
struct QuitWatch {
    enum Outcome: Equatable { case quit, declined, failed }
    enum Step: Equatable {
        case wait(String)
        /// Press Quit anyway on the open prompt.
        case answer
        /// Press Cancel on the open prompt: an automatic switch gives up.
        case cancel
        case done(Outcome)
    }

    /// Answer the prompt with Quit anyway instead of waiting for a person.
    let unattended: Bool
    /// Accessibility access, needed to press the prompt's button.
    let canAnswer: Bool
    let started: Date

    /// With no prompt, Claude has ignored the request after this long.
    static let noPromptTimeout: TimeInterval = 90
    /// A prompt that closed with Claude still running this long was cancelled. Quit anyway ends
    /// the process within a few seconds, so this leaves it room.
    static let cancelSettle: TimeInterval = 10
    /// While Claude's prompt is open and the app has not pressed it: what the person can do, as the
    /// notice's one line. Its full sentence on hover is `answerPromptDetail`.
    static let answerPrompt = "Answer Claude: Quit anyway to switch, Cancel to stay."
    static let answerPromptDetail = "Answer Claude's prompt: Quit anyway to switch, Cancel to stay."
    /// An automatic switch that has not been able to press the prompt this long posts
    /// `answerPrompt` once, since nobody may be looking at the menu.
    static let askAfter: TimeInterval = 10

    private(set) var promptSeen = false
    private(set) var promptClosedAt: Date?
    private(set) var answeredAt: Date?

    init(unattended: Bool, canAnswer: Bool, started: Date) {
        self.unattended = unattended
        self.canAnswer = canAnswer
        self.started = started
    }

    /// Record that Quit anyway was pressed.
    mutating func answered(at date: Date) { answeredAt = date }

    mutating func step(_ o: QuitObservation, now: Date) -> Step {
        if !o.claudeRunning { return .done(.quit) }
        if unattended, now.timeIntervalSince(started) >= Limits.autoQuitWait {
            return o.promptOpen ? .cancel : .done(.failed)
        }
        if o.promptOpen {
            promptSeen = true
            promptClosedAt = nil
            // Still open after a press means the press didn't land: press again.
            if unattended && canAnswer { return .answer }
            return .wait(Self.answerPrompt)
        }
        if answeredAt != nil { return .wait("Claude is quitting…") }
        if promptSeen {
            let closed = promptClosedAt ?? now
            promptClosedAt = closed
            return now.timeIntervalSince(closed) >= Self.cancelSettle ? .done(.declined) : .wait("Claude is quitting…")
        }
        return now.timeIntervalSince(started) >= Self.noPromptTimeout ? .done(.failed) : .wait("Waiting for Claude to quit…")
    }
}

// MARK: - After the switch

/// A moved chat as the resume step sees it. Claude marks a chat whose reply a quit cut off
/// (`interruptedByQuitAt`) and resumes it itself, a few at once at launch and the rest when each
/// is opened. A chat a usage limit stopped has no mark: its turn already ended, so it waits for a
/// new message.
struct MovedChat: Equatable {
    let id: String
    let title: String
    let interrupted: Bool
    let lastActivity: Double
}

/// What the resume step sees of one chat in Claude's window, through Accessibility. Nil when no
/// window shows that chat.
struct ChatScreen: Equatable {
    /// The chat's page hasn't finished loading.
    var loading = false
    /// Its composer shows Stop: a turn is running.
    var busy: Bool
    /// Its message box was found. Claude shows Send only once the box holds text, so the box,
    /// not a send control, is what has to be there before the message is typed.
    var composer: Bool
    /// Its message box holds text someone typed and hasn't sent.
    var draft: Bool
}

enum ResumeRule {
    /// The new message each stopped chat gets.
    static let message = "resume"
    /// How long an opened chat may take to show in Claude's window, finish loading and show its
    /// message box. Claude reopening with many sessions and long transcripts can take minutes.
    static let readyWait: TimeInterval = 120
    /// Claude resumes a chat a quit cut off when it is opened; this long after it shows, the app
    /// sends the message itself.
    static let resumeOnOpenWait: TimeInterval = 10
    /// How long a sent message may take to show a turn running.
    static let startWait: TimeInterval = 30
    /// A chat that isn't running after a pass is tried again this often, while nobody is using
    /// the Mac,
    static let retryEvery = Limits.resumeEvery
    /// for this long after the switch; then the notification names it.
    static let retryFor = Limits.resumeFor

    enum Result: Equatable {
        /// Running without a message from the app, as its Stop control shows in the opened chat.
        /// Nothing in Claude's record is taken for it: Claude moves a chat's last-activity time
        /// without a turn, and clears its quit mark on a chat it leaves waiting for the person.
        case running
        /// The app sent the message and Claude showed the turn start.
        case sent
        /// Someone has typed in its message box and not sent it: left to them.
        case draft
        /// Not running yet, for this reason; tried again until `retryFor` has passed.
        case notResumed(String)

        /// Running, or left to the person at the Mac: nothing more to try.
        var settled: Bool {
            if case .notResumed = self { return false }
            return true
        }

        var runningAgain: Bool { self == .running || self == .sent }
    }

    enum Step: Equatable {
        case wait
        case send
        case done(Result)
    }

    /// The chats to get running again: every moved chat that had work in flight when the switch
    /// quit Claude, by Claude's own record. That is each one Claude marked as cut off by the quit,
    /// and each one in `working`: stopped for usage, cut off by the quit as its log says, or with
    /// background tasks still running as this switch quit Claude (`workingAtQuit`), whose own turn
    /// may have ended long before. Each once, most recently active first. A chat that was idle with
    /// no work in flight is left alone.
    static func toResume(_ chats: [MovedChat], working: Set<String>) -> [MovedChat] {
        var seen = Set<String>()
        return chats.filter { chat in
            (chat.interrupted || working.contains(chat.id)) && seen.insert(chat.id).inserted
        }
        .sorted { $0.lastActivity > $1.lastActivity }
    }

    /// A chat's record says background tasks were still running when Claude quit for this switch:
    /// Claude wrote `armedWorkAtQuit` at a plain quit (`exitKind` "quit", not an update restart),
    /// at or after `quitFrom`, the moment the switch began its quit (both epoch ms on this Mac's
    /// clock). The quit stopped those tasks, and only a new turn, which "resume" starts, picks their
    /// work up. A mark from any earlier quit is refused here, however Claude handles its own marks.
    static func workingAtQuit(_ record: [String: Any], since quitFrom: Double) -> Bool {
        guard let armed = record[ClaudeFiles.armedWorkAtQuit] as? [String: Any],
              armed[ClaudeFiles.exitKind] as? String == ClaudeFiles.exitKindQuit,
              let at = armed[ClaudeFiles.armedAt] as? Double, at >= quitFrom else { return false }
        return (armed[ClaudeFiles.backgroundTaskCount] as? Int ?? 0) > 0
    }

    /// A record whose background-task mark this switch refuses: work was armed at a quit, but not
    /// at the quit this switch made. Counted in the diagnostics file, so a chat left off the list
    /// can be explained.
    static func workingBefore(_ record: [String: Any], since quitFrom: Double) -> Bool {
        guard let armed = record[ClaudeFiles.armedWorkAtQuit] as? [String: Any],
              (armed[ClaudeFiles.backgroundTaskCount] as? Int ?? 0) > 0 else { return false }
        return !workingAtQuit(record, since: quitFrom)
    }

    /// What to do with one opened chat. `waited` counts from the open, `shownFor` from the moment
    /// its message box was first ready. Only an idle chat with an empty message box gets the
    /// message, so a running chat, a chat whose message box has someone's unsent text, and a chat
    /// Claude didn't show are never sent to.
    static func step(_ screen: ChatScreen?, interrupted: Bool, waited: TimeInterval, shownFor: TimeInterval?) -> Step {
        guard let screen else {
            return waited >= readyWait ? .done(.notResumed("Claude didn't show it")) : .wait
        }
        if screen.busy { return .done(.running) }
        guard screen.composer, !screen.loading else {
            let why = screen.loading ? "it was still loading" : "its message box wasn't found"
            return waited >= readyWait ? .done(.notResumed(why)) : .wait
        }
        if screen.draft { return .done(.draft) }
        if interrupted, (shownFor ?? 0) < resumeOnOpenWait { return .wait }
        return .send
    }

    /// Whether to make another pass at the chats still not running, `elapsed` after the first:
    /// while some are left and the pass would start within `retryFor`.
    static func tryAgain(left: Int, elapsed: TimeInterval) -> Bool {
        left > 0 && elapsed + retryEvery <= retryFor
    }

    /// Whether a pass after the first may open chats in Claude's window: only while nobody is
    /// using the Mac, so a person working in another chat isn't pulled away from it every minute.
    static func mayRetry(secondsSinceInput: TimeInterval) -> Bool {
        secondsSinceInput >= retryEvery
    }

    /// The line for the chats a resume couldn't get running: counted, as the menu's one line shows
    /// it, or `named`, as its hover and the notification do. The instruction comes before the
    /// titles, so a notification cut after two lines still says what to do.
    static func couldNotResume(_ titles: [String], named: Bool) -> String {
        let n = titles.count
        let count = "\(n) chat\(n == 1 ? "" : "s")", them = n == 1 ? "it" : "them"
        guard named else { return "Couldn't resume \(count): send \(them) a message." }
        let quoted = titles.map { "\u{201C}\($0)\u{201D}" }
        let list = n == 1 ? quoted[0] : quoted.dropLast().joined(separator: ", ") + " and " + quoted[n - 1]
        return "Couldn't resume \(count), send \(them) a message: \(list)."
    }
}

/// Telling a chat's message box apart from the other editable text boxes on its page, such as a
/// side panel's address field. The box is found by what it is, not by one layout.
enum ComposerRule {
    /// One editable text box, as Accessibility describes it.
    struct Box: Equatable {
        /// Its name, description or placeholder is "Prompt", as Claude names its message box.
        var named: Bool
        /// A text area rather than a one-line field: a message box takes several lines.
        var multiline: Bool
        /// It has keyboard focus.
        var focused: Bool
    }

    enum FoundBy: String, Equatable {
        case name = "the text box named Prompt"
        case multiline = "the only multi-line text box"
        case focus = "the multi-line text box with keyboard focus"
    }

    /// The message box among `boxes`: the one named Prompt; else the only multi-line one; else
    /// the multi-line one with keyboard focus. When some are named Prompt, only those are
    /// weighed. A one-line field without that name, such as a side panel's address bar, is never
    /// the message box. Nil when there is none or no single one stands out, so the app never
    /// types into a box it isn't sure of.
    static func pick(_ boxes: [Box]) -> (index: Int, by: FoundBy)? {
        let named = boxes.indices.filter { boxes[$0].named }
        if named.count == 1 { return (named[0], .name) }
        let pool = (named.isEmpty ? Array(boxes.indices) : named).filter { boxes[$0].multiline }
        if pool.count == 1 { return (pool[0], named.isEmpty ? .multiline : .name) }
        let focused = pool.filter { boxes[$0].focused }
        if focused.count == 1 { return (focused[0], .focus) }
        return nil
    }
}

// MARK: - The model
//
// One seat is one Claude account in one organization, keyed by the pair (Identity). Every state
// the menu shows comes from `seatState` and `AppState`, which read the facts below fresh and
// store no guesses. The only stored memories are facts: saved logins, meter readings, a target
// whose switch failed, the switch journal, and the three marks in `SwitchMemory`. A seat is out
// only on a reading: a stop in Claude's log never marks a seat out by itself, because Claude may
// stop a chat for a limit the seat's meters don't show, and a guessed reset would keep a seat with
// room out for hours. The automatic switch acts only on Claude's current hold of the seat in use
// and current readings, so nothing from before Claude last opened on that seat ever counts.

/// Every time and length the model waits on, each with its reason.
enum Limits {
    /// Claude refuses a too-old sign-in 4 to 21 s after naming the organization, then falls back
    /// to the personal one; three times the slowest fall-back seen. A hold this old is settled:
    /// its login may be saved, and a usage stop counts against it.
    static let settle: TimeInterval = 60
    /// An older reading can't choose an automatic target.
    static let freshness: TimeInterval = 15 * 60
    /// At most one usage read per seat per minute after a stop or a turn that ended.
    static let meterOnTurnEnd: TimeInterval = 60
    /// Background meter refresh.
    static let meterEvery: TimeInterval = 5 * 60
    /// Every reset time schedules a read this long after it.
    static let meterAfterReset: TimeInterval = 60
    /// A target whose switch failed is skipped this long, so a failure never repeats in a loop.
    static let coolDown: TimeInterval = 10 * 60
    /// The next automatic switch waits this long after one that didn't fail, so switches that
    /// succeed can't follow each other in a loop either: at most four quits of Claude an hour. A
    /// seat that read with room when it was chosen rarely runs out sooner; if it does, its chats
    /// wait out the rest.
    static let autoSwitchSpacing: TimeInterval = 15 * 60
    /// A limit stop counts against the seat in use when the seat began reading 100 no later than
    /// this after it: the usage service can show room for a few minutes after a real stop.
    static let stopBeforeFull: TimeInterval = 15 * 60
    /// An unattended switch that can't get Claude to quit this long cancels and stops. A manual
    /// switch has no limit: the person answers Claude's prompt.
    static let autoQuitWait: TimeInterval = 3 * 60
    /// Time for a relaunched Claude to name the target, and for an automatic switch to settle on it.
    static let confirmWait: TimeInterval = 3 * 60
    /// A chat not on screen, or still running, is retried this often for this long, then named.
    static let resumeEvery: TimeInterval = 60
    static let resumeFor: TimeInterval = 30 * 60
    /// A meter at or above this is out.
    static let full: Double = 100
}

/// One usage meter as read from the usage service.
struct MeterReading: Equatable, Codable {
    var percent: Double
    var resetsAt: Date?

    /// When this meter resets, as its meter line says it: its time while that is ahead; "not
    /// started" for a window with no reset, which the usage service opens at the seat's first
    /// message (it answers `"resets_at": null` until then); nil once the reset has passed, until
    /// the read that follows every reset replaces the reading.
    func resetText(now: Date) -> String? {
        guard let resetsAt else { return "not started" }
        return resetsAt > now ? "resets \(ClockText.time(resetsAt, now: now))" : nil
    }
}

/// A seat's meters; nil readAt means not read yet.
struct SeatMeters: Equatable, Codable {
    var fiveHour: MeterReading?
    var weekly: MeterReading?
    var readAt: Date?
    /// Set when the Mac wakes: the reading stays on the row but is no longer fresh, so it can't
    /// choose or rule out an automatic target until the next reading replaces it.
    var wokeSince: Date?
    /// When the seat began reading the way this reading does, full or with room: the first of its
    /// readings in a row that all did. A reading from an earlier build has none, and is its own first.
    var since: Date?
    /// The read at `readAt` found the seat's Claude Code sign-in gone (`UsageSignIn.signedOut`): no
    /// meter is kept, since an old percent would read as current, and nothing decides on the seat
    /// until signing in again brings a reading.
    var signedOut = false

    init(fiveHour: MeterReading? = nil, weekly: MeterReading? = nil, readAt: Date? = nil, wokeSince: Date? = nil,
         since: Date? = nil, signedOut: Bool = false) {
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.readAt = readAt
        self.wokeSince = wokeSince
        self.since = since
        self.signedOut = signedOut
    }

    /// A file from an earlier build has no `signedOut`.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fiveHour = try c.decodeIfPresent(MeterReading.self, forKey: .fiveHour)
        weekly = try c.decodeIfPresent(MeterReading.self, forKey: .weekly)
        readAt = try c.decodeIfPresent(Date.self, forKey: .readAt)
        wokeSince = try c.decodeIfPresent(Date.self, forKey: .wokeSince)
        since = try c.decodeIfPresent(Date.self, forKey: .since)
        signedOut = try c.decodeIfPresent(Bool.self, forKey: .signedOut) ?? false
    }

    /// When this run of readings, full or with room, began.
    var runSince: Date? { since ?? readAt }

    /// The fuller of the two meters: the one a compact row and the menu bar show.
    var fuller: MeterReading? { [fiveHour, weekly].compactMap { $0 }.max { $0.percent < $1.percent } }
    /// A reading from the last `Limits.freshness`, since the Mac last woke, that read the meters.
    func isFresh(at now: Date) -> Bool {
        !signedOut && wokeSince == nil && (readAt.map { now.timeIntervalSince($0) < Limits.freshness } ?? false)
    }
    func isStale(at now: Date) -> Bool { readAt != nil && !signedOut && !isFresh(at: now) }

    /// Fresh, and no reset of its own has passed since it was read: the only reading the automatic
    /// switch acts on. Once a reset passes, the seat is read again before anything is decided on it
    /// (model, section 7: reset time passes, read the meter, then resume in place or switch).
    func isCurrent(at now: Date) -> Bool {
        guard isFresh(at: now), let readAt else { return false }
        return ![fiveHour, weekly].contains { m in m?.resetsAt.map { $0 > readAt && $0 <= now } ?? false }
    }

    /// "not read yet", "read 40 min ago", "signed out", or nil while fresh.
    func readText(at now: Date) -> String? {
        guard let readAt else { return "not read yet" }
        if signedOut { return "signed out" }
        guard !isFresh(at: now) else { return nil }
        let minutes = Int(now.timeIntervalSince(readAt) / 60)
        return minutes < 120 ? "read \(minutes) min ago" : "read \(minutes / 60) h ago"
    }

    /// A fresh reading with a full meter whose reset is still ahead: out until that reset.
    func fullUntil(at now: Date) -> Date? { isFresh(at: now) ? fullResets(after: now) : nil }

    /// The latest reset still ahead of this reading's full meters, fresh or not.
    func fullResets(after now: Date) -> Date? {
        [fiveHour, weekly].compactMap { $0 }
            .filter { $0.percent >= Limits.full }
            .compactMap { m in m.resetsAt.flatMap { $0 > now ? $0 : nil } }.max()
    }

    /// Any meter at or above full on this reading, fresh or not.
    var showsFull: Bool { [fiveHour, weekly].contains { ($0?.percent ?? 0) >= Limits.full } }
}

// MARK: Claude's log as events

/// The facts Claude's main.log states, in order, each line by its own time.
enum LogEvent: Equatable {
    case named(Identity), refused(Identity), newRun, signedOut
    case turnEnded(chat: String), limitStop(chat: String), cutByQuit(chat: String)
}

/// One event, with the seat Claude held when it was logged.
struct StampedEvent: Equatable {
    let event: LogEvent
    let held: Identity?
    /// When the app read this line as it arrived, on its own clock: set only for a line Claude
    /// appended after the app's first read of the log since it launched.
    var seen: Date? = nil
    /// Seen arriving, and logged at least `Limits.settle` after the line that began its hold: a
    /// usage stop here counts against `held`.
    var settled = false
}

/// Claude holds a seat from the line in its log that names that pair: Claude opened on it, or was
/// switched to it. A refusal of the pair starts the hold over, and Claude closing ends it. `start`
/// is that line's place among the events, and `key` names the hold by its seat and that place.
/// `printed` is that line's own time, set only against Claude's later lines. `seen` is when the app
/// read that line, on its own clock: the hold settles by it, and a hold read with no clock never does.
struct Hold: Equatable {
    let seat: Identity
    let printed: Date
    var start = 0
    var key = ""
    var seen: Date? = nil
    func settled(at now: Date) -> Bool { seen.map { now.timeIntervalSince($0) >= Limits.settle } ?? false }
}

/// Claude's log read in order into events and the seat it holds.
struct ClaudeEvents {
    private(set) var events: [StampedEvent] = []
    private(set) var hold: Hold?
    /// The pairs whose last word in the log is a refusal: refused, and not named since.
    private(set) var refusedLast: Set<Identity> = []
    /// The printed time of the last line read, whatever it says.
    private(set) var lastPrinted: Date?

    /// Reads `text`, lines of Claude's log in order. `readAt` is the app's clock at this read, and
    /// `arrived` says Claude appended these lines since the app's last read: only those are timed
    /// by it (`StampedEvent.seen`), so nothing Claude logged before the app launched can count.
    /// Claude prints its local time with no zone. A printed time is only ever set against another
    /// line's, how long Claude held a seat before a line, so each is read as if in UTC: the Mac's
    /// zone plays no part, and no printed time meets the app's clock. Only the lines an event can
    /// come from are looked at, and the last line for its time: a log holds tens of megabytes of
    /// other lines.
    mutating func read(_ text: String, readAt: Date? = nil, arrived: Bool = false) {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = ClaudeLog.timeFormat
        let printedAt = { (line: String) in format.date(from: String(line.prefix(19))) }
        let (lines, last) = Self.scan(text, printedAt)
        if let last { lastPrinted = last }
        for line in lines {
            guard let event = Self.event(line, held: hold?.seat), let printed = printedAt(line) else { continue }
            let seen = arrived ? readAt : nil
            let settled = seen != nil && hold.map { printed.timeIntervalSince($0.printed) >= Limits.settle } ?? false
            events.append(StampedEvent(event: event, held: hold?.seat, seen: seen, settled: settled))
            let start = events.count - 1
            let begins = { (seat: Identity) in Hold(seat: seat, printed: printed, start: start, key: "\(seat.account) \(seat.org) #\(start)", seen: readAt) }
            switch event {
            case .named(let seat):
                refusedLast.remove(seat)
                if hold?.seat != seat { hold = begins(seat) }
            case .refused(let seat):
                refusedLast.insert(seat)
                if hold?.seat == seat { hold = begins(seat) }
            case .newRun, .signedOut: hold = nil
            case .turnEnded, .limitStop, .cutByQuit: break
            }
        }
    }

    /// For saving the held seat's login only: its hold settled on the app's clock, or Claude has
    /// since logged a line printed `Limits.settle` or more after the line that began it. That sets
    /// two printed times against each other, never against the app's clock, and no automatic
    /// decision reads it: a stop still counts only once the app saw the hold settle.
    func holdSettledForSaving(at now: Date) -> Bool {
        guard let hold else { return false }
        return hold.settled(at: now) || lastPrinted.map { $0.timeIntervalSince(hold.printed) >= Limits.settle } ?? false
    }

    /// Chats in the current run (since the last NewRun) whose last word was a usage stop or a cut
    /// by quit: the chats a switch resumes. A healthy turn after either clears it.
    var stoppedChats: (byLimit: Set<String>, byQuit: Set<String>) {
        var limit = Set<String>(), quit = Set<String>()
        for e in events {
            switch e.event {
            case .newRun, .signedOut: limit = []; quit = []
            case .named(let s) where e.held != s: limit = []; quit = []
            case .limitStop(let c): limit.insert(c)
            case .cutByQuit(let c): quit.insert(c)
            case .turnEnded(let c): limit.remove(c); quit.remove(c)
            default: break
            }
        }
        return (limit, quit)
    }

    /// The chats Claude stopped for a limit in `hold` and has not served since, each with the stop's
    /// place among the events: each chat whose last word in the hold is a usage stop the app saw
    /// arrive, logged once the hold had settled, with no turn on the seat ended normally after it. A
    /// turn that ends normally shows Claude still serves the seat, so it clears every stop before it.
    /// A stop before the hold settled counts against no seat: Claude may still be falling back from
    /// a refused sign-in. A stop already in the log when the app launched never counts.
    func limitStops(in hold: Hold) -> [String: Int] {
        var stops: [String: Int] = [:]
        for (i, e) in events.enumerated().dropFirst(hold.start) {
            switch e.event {
            case .limitStop(let c): stops[c] = e.settled ? i : nil
            case .cutByQuit(let c): stops[c] = nil
            case .turnEnded: stops = [:]
            default: break
            }
        }
        return stops
    }

    /// Whether the limit stop at `index` is still its chat's last word: no turn of that chat ended,
    /// was cut off or was stopped again after it.
    func stillStopped(_ chat: String, at index: Int) -> Bool {
        index < events.count && !events.dropFirst(index + 1).contains { e in
            switch e.event {
            case .limitStop(let c), .turnEnded(let c), .cutByQuit(let c): return c == chat
            default: return false
            }
        }
    }

    /// Claude's last word that `seat` may be near its limit, logged on a settled hold of it and seen
    /// arriving: a usage stop or a turn that ended. Each asks for a reading soon after it, by when it
    /// arrived; neither decides anything.
    func lastSignal(on seat: Identity) -> StampedEvent? {
        events.last { e in
            switch e.event {
            case .limitStop, .turnEnded: return e.held == seat && e.settled
            default: return false
            }
        }
    }

    /// Every event's line holds one of these.
    private static let markers = [ClaudeLog.identity, ClaudeLog.refusal, ClaudeLog.appStart, ClaudeLog.cycle] + ClaudeLog.signOut

    /// The lines of `text` that hold a marker, in order, each marker found across the whole text at
    /// once; and the time of its last line that has one.
    private static func scan(_ text: String, _ printedAt: (String) -> Date?) -> (lines: [String], last: Date?) {
        var text = text
        return text.withUTF8 { buf in
            guard let base = buf.baseAddress else { return ([], nil) }
            let newline = UInt8(ascii: "\n")
            func start(_ i: Int) -> Int { var s = i; while s > 0, buf[s - 1] != newline { s -= 1 }; return s }
            func end(_ i: Int) -> Int { var e = i; while e < buf.count, buf[e] != newline { e += 1 }; return e }
            func line(_ s: Int) -> String { String(decoding: UnsafeBufferPointer(rebasing: buf[s..<end(s)]), as: UTF8.self) }
            var starts = Set<Int>()
            for marker in markers {
                let bytes = Array(marker.utf8)
                var from = 0
                while from < buf.count, let hit = memmem(base + from, buf.count - from, bytes, bytes.count) {
                    let at = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                    starts.insert(start(at))
                    from = end(at)
                }
            }
            var last: Date?, s = buf.count
            while last == nil, s > 0 { s = start(s - 1); last = printedAt(line(s)) }
            return (starts.sorted().map(line), last)
        }
    }

    static func event<S: StringProtocol>(_ line: S, held: Identity?) -> LogEvent? {
        if line.contains(ClaudeLog.identity), let a = field(line, ClaudeLog.accountField), let o = field(line, ClaudeLog.orgField) {
            return .named(Identity(account: a, org: o))
        }
        if line.contains(ClaudeLog.refusal), let held {
            let org = field(line, ClaudeLog.orgField) ?? held.org
            return .refused(Identity(account: held.account, org: org))
        }
        if line.contains(ClaudeLog.appStart) { return .newRun }
        if ClaudeLog.signOut.contains(where: { line.contains($0) }) { return .signedOut }
        guard line.contains(ClaudeLog.cycle) else { return nil }
        if let c = session(after: ClaudeLog.healthyCycle, in: line) { return .turnEnded(chat: c) }
        if let c = session(after: ClaudeLog.unhealthyCycle, in: line), line.contains(ClaudeLog.quitReason) { return .cutByQuit(chat: c) }
        if let c = session(after: ClaudeLog.cycle, in: line), line.contains(ClaudeLog.apiError),
           ClaudeLog.limitTexts.contains(where: { line.contains($0) }) { return .limitStop(chat: c) }
        return nil
    }

    private static func field<S: StringProtocol>(_ line: S, _ key: String) -> String? {
        guard let r = line.range(of: key) else { return nil }
        let value = line[r.upperBound...].prefix { $0.isHexDigit || $0 == "-" }
        return value.count == 36 ? String(value) : nil
    }

    private static func session<S: StringProtocol>(after marker: String, in line: S) -> String? {
        guard let r = line.range(of: marker) else { return nil }
        let id = line[r.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        return id.hasPrefix(ClaudeLog.sessionPrefix) ? String(id) : nil
    }
}

// MARK: Facts

/// A shape of Claude's that the app checks each time it relies on it (model, section 8). A missing
/// shape is never acted on, and switching on its own pauses until that shape is seen whole again.
/// Claude's version plays no part: an update that changes nothing the app reads changes nothing.
enum ClaudeShape: String, Codable, CaseIterable, Comparable {
    /// A Named line in Claude's log after a launch the app made.
    case namedLine
    /// The Quit anyway button on Claude's quit prompt.
    case quitButton
    /// The schema of Claude's cookie database.
    case cookieSchema

    /// Why switching on its own is paused, as the person reads it.
    var why: String {
        switch self {
        case .namedLine: return "Claude opened without saying which account it's on"
        case .quitButton: return "Claude's quit prompt has no Quit anyway button"
        case .cookieSchema: return "Claude's sign-in file is in a format this app doesn't know"
        }
    }

    static func < (a: ClaudeShape, b: ClaudeShape) -> Bool {
        allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
    }
}

/// Claude as a process: installed (F1), running (F1), and the shapes the app found missing and
/// has not seen whole since.
struct ClaudeFacts: Equatable {
    var installed = true
    var running = false
    var missing: Set<ClaudeShape> = []
}

/// The switch in progress, from its journal (F7).
struct SwitchFacts: Equatable {
    var target: Identity
    var step: String
    /// A line that replaces the step for a moment, such as a second request refused.
    var note: String? = nil
}

/// Everything the model reads, read fresh. Nothing in here is inferred.
struct Facts {
    /// F9: the seats, in the person's order.
    var rows: [AccountRecord] = []
    var claude = ClaudeFacts()
    /// F3.
    var log = ClaudeEvents()
    /// F4: the pairs with a saved login that Claude has not refused since the app saw it saved.
    var saved: Set<Identity> = []
    /// F5, per seat: each seat reads usage through its own Claude Code sign-in.
    var meters: [Identity: SeatMeters] = [:]
    /// When an automatic switch to each pair last failed.
    var failedTargets: [Identity: Date] = [:]
    /// F7.
    var switching: SwitchFacts?
    /// F8.
    var trusted = false
    /// The person's Auto-Switch choice.
    var autoChosen = true
    /// The person's order for the automatic switch.
    var order: SwitchOrder = .topToBottom
    /// When the last automatic switch began, whether or not it worked.
    var lastAutoSwitch: Date?
    /// The wait the app is in, in memory only: its chats resume in place once, and it is told once.
    var wait: AutoSwitch.Wait?
    /// The hold in which an automatic switch failed without moving Claude: no automatic switch runs
    /// in it again (in memory only).
    var pausedHold: String?

    /// The seat Claude holds, while it runs.
    var hold: Hold? { claude.running ? log.hold : nil }
}

// MARK: One function: state of a seat

enum SeatState: Equatable {
    case switching(step: String), inUse, needsSignIn, out(resetsAt: Date?), ready
}

/// The one function that decides what a row shows and does (model, section 3).
func seatState(_ seat: Identity, _ f: Facts, now: Date) -> SeatState {
    if let s = f.switching, s.target == seat { return .switching(step: s.step) }
    if f.hold?.seat == seat { return .inUse }
    guard f.saved.contains(seat) else { return .needsSignIn }
    if let until = f.meters[seat]?.fullUntil(at: now) { return .out(resetsAt: until) }
    return .ready
}

// MARK: The automatic switch

enum AutoSwitch {
    enum Status: Equatable {
        case on, offAccessibility, offShapeMissing(ClaudeShape), offByPerson

        /// A wait still ends in place unless the person turned automatic switching off. A pause
        /// (a shape miss, or no Accessibility) stops switching on its own, not that end: the
        /// resume step then names the chats instead of typing into them (sections 8 B and 12).
        var endsWaits: Bool { self != .offByPerson }
    }

    static func status(_ f: Facts) -> Status {
        if !f.autoChosen { return .offByPerson }
        if let shape = f.claude.missing.min() { return .offShapeMissing(shape) }
        if !f.trusted { return .offAccessibility }
        return .on
    }

    enum Decision: Equatable {
        case none
        case switchTo(Identity)
        /// Every seat is read out or needs sign-in; `resumesAt` is the earliest reset, at `seat`.
        case wait(seat: Identity?, resumesAt: Date?)
        case resumeInPlace
        /// The seat in use is done and `to` can take it, but the last automatic switch was less
        /// than `Limits.autoSwitchSpacing` ago: the switch starts `at`.
        case brake(to: Identity, at: Date)
    }

    /// A wait the app is in: Claude's hold, the stopped chats it covers (each by its stop's place
    /// in the log), and whether "Every seat is out" was told for it. Kept in memory: it ends at the
    /// first current reading of the seat in use with room, whether or not anything resumes, when
    /// Claude leaves the hold, or when the app quits.
    struct Wait: Equatable {
        var hold: String
        var stops: [String: Int]
        var told = false
    }

    /// What still works after an automatic switch that failed and reopened Claude on its seat: that
    /// began a new hold, so the stop it was for no longer counts. The short form ends the notice's
    /// one line; the full one ends its sentence on hover and the notification.
    static let afterFailure = "Switch by hand, or it tries again when Claude next stops a chat."
    static let afterFailureShort = "Switch by hand."
    /// What still works after an automatic switch that failed with Claude still running on its seat:
    /// automatic switching pauses for the rest of that hold, so it never asks Claude to quit again.
    static let afterQuitFailure = "Switch by hand. \(pausedUntil)"
    static let pausedUntil = "It won't try again until Claude reopens or Auto-Switch is turned off and on."
    static let waitsUntilReopen = "Auto-Switch waits until Claude reopens."

    /// The one rule for a chat stopped for the limit of the seat in use: its last word in Claude's
    /// current hold is a limit stop Claude has not served past (`ClaudeEvents.limitStops`), that the
    /// app saw arrive no more than `Limits.stopBeforeFull` before the seat began reading 100 at
    /// `fullSince`. Each with the stop's place in the log. A stop on a seat the person chose by
    /// hand counts the same: Claude refusing a chat there is its own word that the seat is out.
    static func stopped(_ f: Facts, fullSince: Date) -> [String: Int] {
        guard let hold = f.hold else { return [:] }
        return f.log.limitStops(in: hold).filter { _, i in
            f.log.events[i].seen.map { $0 >= fullSince.addingTimeInterval(-Limits.stopBeforeFull) } ?? false
        }
    }

    /// While a current reading shows the seat in use out: when it began reading 100.
    static func fullSince(_ f: Facts, now: Date) -> Date? {
        guard let seat = f.hold?.seat, let m = f.meters[seat], m.isCurrent(at: now), m.fullUntil(at: now) != nil else { return nil }
        return m.runSince
    }

    /// The chats stopped for the limit of the seat in use while a current reading shows it out. A
    /// meter at 100 with no chat stopped quits nothing: the row shows the full meter, and the
    /// switch comes when Claude stops a chat.
    static func stoppedNow(_ f: Facts, now: Date) -> [String: Int] {
        fullSince(f, now: now).map { stopped(f, fullSince: $0) } ?? [:]
    }

    /// The seat in use is done: a current reading shows it out, and Claude stopped a chat for that.
    static func isDone(_ f: Facts, now: Date) -> Bool { !stoppedNow(f, now: now).isEmpty }

    /// A current reading shows the seat in use with room: the reading that ends a wait.
    static func hasRoom(_ f: Facts, now: Date) -> Bool {
        guard let seat = f.hold?.seat, let m = f.meters[seat] else { return false }
        return m.isCurrent(at: now) && !m.showsFull
    }

    /// The chats of the wait the app is in, at the first current reading of the seat in use with
    /// room: each one whose last word is still the stop the wait covered. They resume in place once.
    static func resumable(_ f: Facts, now: Date) -> Set<String> {
        guard let hold = f.hold, let wait = f.wait, wait.hold == hold.key, hasRoom(f, now: now) else { return [] }
        return Set(wait.stops.filter { f.log.stillStopped($0.key, at: $0.value) }.keys)
    }

    /// The order the automatic switch tries the other seats in: down the menu from the top, the
    /// seat in use `from` left out, with the personal seats or the organization seats first when
    /// the person chose so. This is the only place that order is decided.
    static func order(from: Identity, _ f: Facts) -> [Identity] {
        guard f.rows.contains(where: { $0.identity == from }) else { return [] }
        let others = f.rows.filter { $0.identity != nil && $0.identity != from }
        let ordered: [AccountRecord]
        switch f.order {
        case .topToBottom: ordered = others
        case .personalFirst: ordered = others.filter(\.isPersonal) + others.filter { !$0.isPersonal }
        case .organizationsFirst: ordered = others.filter { !$0.isPersonal } + others.filter(\.isPersonal)
        }
        return ordered.compactMap(\.identity)
    }

    /// In that order, the first Ready seat with a current reading that has not failed as a target
    /// within coolDown, and whose last word in Claude's log is not a refusal. That guard only keeps
    /// the automatic switch off the seat: a hand Switch to it runs at once.
    static func target(from: Identity, _ f: Facts, now: Date) -> Identity? {
        order(from: from, f).first { s in
            seatState(s, f, now: now) == .ready && (f.meters[s]?.isCurrent(at: now) ?? false) && !f.log.refusedLast.contains(s)
                && !(f.failedTargets[s].map { now.timeIntervalSince($0) < Limits.coolDown } ?? false)
        }
    }

    /// The seat the automatic switch would move to if the seat Claude holds ran out now; the
    /// menu marks it Next. Nil while automatic switching is off or paused on this hold, or Claude
    /// holds no seat.
    static func next(_ f: Facts, now: Date) -> Identity? {
        guard status(f) == .on, f.switching == nil, let hold = f.hold, f.pausedHold != hold.key else { return nil }
        return target(from: hold.seat, f, now: now)
    }

    /// While the last automatic switch is less than `Limits.autoSwitchSpacing` old: when the next
    /// one may start.
    static func brakeEnds(_ f: Facts, now: Date) -> Date? {
        guard let last = f.lastAutoSwitch else { return nil }
        let ends = last.addingTimeInterval(Limits.autoSwitchSpacing)
        return ends > now ? ends : nil
    }

    static func decide(_ f: Facts, now: Date) -> Decision {
        let status = status(f)
        guard status.endsWaits, f.switching == nil, let hold = f.hold, hold.settled(at: now),
              f.rows.contains(where: { $0.identity == hold.seat }) else { return .none }
        guard isDone(f, now: now) else { return resumable(f, now: now).isEmpty ? .none : .resumeInPlace }
        guard status == .on, f.pausedHold != hold.key else { return .none }
        if let t = target(from: hold.seat, f, now: now) {
            return brakeEnds(f, now: now).map { .brake(to: t, at: $0) } ?? .switchTo(t)
        }
        // A wait says every seat is out, so it needs every other seat read out or unusable. A seat
        // not read yet, stale or cooling down after a failed switch is read again on its schedule,
        // and the decision runs again then.
        let others = order(from: hold.seat, f)
        guard others.allSatisfy({ s in
            switch seatState(s, f, now: now) { case .out, .needsSignIn: return true; default: return false }
        }) else { return .none }
        let resets = f.rows.compactMap(\.identity).compactMap { s in f.meters[s]?.fullUntil(at: now).map { (s, $0) } }
        let first = resets.min { $0.1 < $1.1 }
        return .wait(seat: first?.0, resumesAt: first?.1)
    }
}

// MARK: Seats and the notice, as the menu reads them

enum SeatAction: Equatable { case switchTo, setUp }

struct Seat: Equatable, Identifiable {
    let id: Identity
    /// Unique label: the name, then " · <organization>", then " (2)".
    let name: String
    let accountName: String
    let organization: String
    let state: SeatState
    let meters: SeatMeters
    let action: SeatAction?
    /// The automatic switch would move here next (AutoSwitch.next).
    let isNext: Bool
}

enum Seats {
    static func build(_ f: Facts, now: Date) -> [Seat] {
        let rows = f.rows
        let labels = names(rows)
        let next = AutoSwitch.next(f, now: now)
        return zip(rows, labels).map { row, label in
            let id = row.seat
            let state = seatState(id, f, now: now)
            let action: SeatAction?
            switch state {
            case .switching, .inUse: action = nil
            case .needsSignIn: action = f.claude.installed && f.switching == nil ? .setUp : nil
            case .out, .ready: action = f.claude.installed && f.switching == nil ? .switchTo : nil
            }
            return Seat(id: id, name: label, accountName: f.rows.accountName(for: row), organization: row.organization,
                        state: state, meters: f.meters[id] ?? SeatMeters(), action: action, isNext: id == next)
        }
    }

    /// Each row's unique label, in row order: the name every line, notification and accessibility
    /// label gives the seat.
    static func names(_ rows: [AccountRecord]) -> [String] {
        unique(rows.map { ($0.label.isEmpty ? $0.name : $0.label, $0.organization) })
    }

    /// Equal names get " · <organization>"; still equal, " (2)", " (3)". Never an email.
    static func unique(_ named: [(name: String, org: String)]) -> [String] {
        let counts = Dictionary(named.map { ($0.name, 1) }, uniquingKeysWith: +)
        var labels = named.map { counts[$0.name]! > 1 ? "\($0.name) · \($0.org)" : $0.name }
        var seen: [String: Int] = [:]
        for i in labels.indices {
            seen[labels[i], default: 0] += 1
            if seen[labels[i]]! > 1 { labels[i] += " (\(seen[labels[i]]!))" }
        }
        return labels
    }
}

enum NoticeAction: Equatable { case openAccessibility, addSeat }

struct Notice: Equatable {
    /// Lower is more important; the menu shows only the first.
    enum Kind: Int, Comparable {
        case switching, failure, waiting, accessibility, shapeMissing, signedOut, claude, success
        static func < (a: Kind, b: Kind) -> Bool { a.rawValue < b.rawValue }
    }
    let kind: Kind
    let text: String
    var detail: String? = nil
    var action: NoticeAction? = nil
}

/// What the first-run screen says. Shown exactly while there are no rows.
enum FirstRun {
    static let title = "Claude Accounts"
    static let lines = [
        "Shows each of your Claude seats and how much usage it has left.",
        "Switches Claude to another seat when you ask, or on its own when the one in use runs out, then resumes your chats.",
        "It reads Claude's log and chat list, and keeps a copy of each seat's sign-in in its own folder on this Mac.",
        "Nothing leaves this Mac. Its one network call reads each seat's usage from Anthropic.",
    ]
    static let waiting = "Open Claude and sign in. Your seat appears here a minute later."
}

enum AppState {
    /// The one notice: the most important of every line that applies (model, section 11).
    /// `failure` and `success` are the last switch's outcome; `finishing` is the line of a journal
    /// that waits for Claude to open or to close.
    static func notice(_ f: Facts, now: Date, failure: String? = nil, failureDetail: String? = nil, success: String? = nil,
                       finishing: String? = nil) -> Notice? {
        var all: [Notice] = []
        let labels = Dictionary(zip(f.rows.map(\.seat), Seats.names(f.rows)), uniquingKeysWith: { a, _ in a })
        let name = { (s: Identity?) in s.flatMap { labels[$0] } }
        if let s = f.switching {
            let to = name(s.target) ?? "a seat"
            all.append(finishing.map { Notice(kind: .switching, text: $0) }
                       ?? (s.note == nil && s.step == QuitWatch.answerPrompt
                           ? Notice(kind: .switching, text: s.step, detail: "Switching to \(to). \(QuitWatch.answerPromptDetail)")
                           : Notice(kind: .switching, text: s.note ?? "Switching to \(to)… \(s.step)")))
        }
        if let failure { all.append(Notice(kind: .failure, text: failure, detail: failureDetail)) }
        let status = AutoSwitch.status(f), decision = AutoSwitch.decide(f, now: now)
        // A told wait stays told while its readings go stale, until the seat in use reads with room,
        // Claude leaves the hold, another seat reads with room, or no chat is stopped for it any
        // more. It says nothing while Auto-Switch is off: nothing resumes then.
        if status.endsWaits, let wait = f.wait, wait.told, let hold = f.hold, wait.hold == hold.key,
           let m = f.meters[hold.seat], m.showsFull, AutoSwitch.target(from: hold.seat, f, now: now) == nil,
           wait.stops.contains(where: { f.log.stillStopped($0.key, at: $0.value) }) {
            let (seat, at) = f.rows.compactMap(\.identity).compactMap { s in f.meters[s]?.fullResets(after: now).map { (s, $0) } }
                .min { $0.1 < $1.1 } ?? (hold.seat, nil)
            let when = at.map { " at \(ClockText.time($0, now: now))" } ?? ""
            if f.rows.compactMap(\.identity).count == 1 {
                all.append(Notice(kind: .waiting, text: "\(name(seat) ?? "Your seat") is out. Chats resume when it resets\(when)."))
            } else {
                all.append(Notice(kind: .waiting, text: "Every seat is out. Chats resume\(when).",
                                  detail: "Every seat is out. Chats resume when \(name(seat) ?? "a seat") resets\(when)."))
            }
        }
        // Each line below names a stretch where the app holds still on purpose, so a stopped chat
        // and a Next mark never sit side by side unexplained. The seat in use is not named on the
        // line itself: its row says In use, and a long name would push the line past one line.
        if case .brake(let to, let at) = decision, let held = f.hold?.seat {
            let when = ClockText.time(at, now: now)
            all.append(Notice(kind: .waiting, text: "Switching to \(name(to) ?? "the next seat") at \(when).",
                              detail: "\(name(held) ?? "The seat in use") is out. Switching to \(name(to) ?? "the next seat") at \(when): automatic switches are at least \(Int(Limits.autoSwitchSpacing / 60)) minutes apart."))
        } else if status == .on, f.switching == nil, let hold = f.hold, hold.settled(at: now),
                  let m = f.meters[hold.seat], m.isCurrent(at: now), m.fullUntil(at: now) != nil,
                  !AutoSwitch.isDone(f, now: now), AutoSwitch.target(from: hold.seat, f, now: now) != nil {
            let percent = Int((m.fuller?.percent ?? Limits.full).rounded())
            all.append(Notice(kind: .waiting, text: "In use reads \(percent)%. It switches when Claude stops a chat.",
                              detail: "\(name(hold.seat) ?? "The seat in use") reads \(percent)%. It switches when Claude next stops a chat there for its limit."))
        } else if status == .on, f.switching == nil, let hold = f.hold, f.pausedHold != hold.key,
                  AutoSwitch.isDone(f, now: now), AutoSwitch.target(from: hold.seat, f, now: now) == nil,
                  let refused = AutoSwitch.order(from: hold.seat, f).first(where: { f.log.refusedLast.contains($0) && seatState($0, f, now: now) == .ready }) {
            // A seat whose last word is a refusal is never switched to by itself (AutoSwitch.target).
            all.append(Notice(kind: .waiting, text: "\(name(refused) ?? "A seat") asked for a new sign-in.",
                              detail: "It isn't switched to by itself. Switch by hand to try it."))
        }
        if !f.trusted {
            all.append(Notice(kind: .accessibility, text: "Allow Accessibility to switch on its own.",
                              detail: "Allow Accessibility so Claude Accounts can switch on its own and resume chats.",
                              action: .openAccessibility))
        }
        if let shape = f.claude.missing.min() {
            all.append(Notice(kind: .shapeMissing, text: "Switching on its own is paused. \(shape.why).",
                              detail: "Switching on its own is paused. \(shape.why). It turns back on by itself once that changes."))
        }
        // The automatic switch acts only on a current reading of the seat in use, so a seat in use
        // that can't be read is never switched from: the person is told, since nothing else shows it.
        if status == .on, f.switching == nil, let hold = f.hold, f.meters[hold.seat]?.signedOut == true {
            let seat = name(hold.seat) ?? "The seat in use"
            all.append(Notice(kind: .signedOut, text: "Auto-Switch can't read \(seat). Sign in for usage.",
                              detail: "\(seat)'s usage sign-in has expired, so Auto-Switch can't tell when it runs out. Sign in for usage on its row."))
        }
        if !f.claude.installed { all.append(Notice(kind: .claude, text: "Claude isn't installed.")) }
        else if !f.claude.running { all.append(Notice(kind: .claude, text: "Claude isn't running.")) }
        else if let hold = f.hold, hold.settled(at: now), !f.rows.contains(where: { $0.identity == hold.seat }), !f.rows.isEmpty {
            all.append(Notice(kind: .claude, text: "Claude is on an account not in the list.", action: .addSeat))
        }
        if let success { all.append(Notice(kind: .success, text: success)) }
        return all.min { $0.kind < $1.kind }
    }
}

/// A time as the menu says it, in the person's own format, as short as it reads: "3:40 PM" today,
/// "Thu 3:40 PM" within the week, "Dec 2" later. A reset on another day never reads as today's hour.
/// Keep Claude open: on a Mac nobody watches, a Claude that quit or crashed stops every chat, and
/// nothing opens it again. With the setting on, the app reopens Claude, without taking focus, once
/// it has been closed for `closedFor`. A switch closes Claude on purpose, so the wait starts again
/// when a switch ends. A Claude that keeps closing is reopened at most `maxReopens` times in any
/// `window`, then left closed until the oldest of those reopens is a `window` old.
enum KeepOpen {
    /// Longer than a switch's own quit-to-launch gap and Claude's update restart.
    static let closedFor: TimeInterval = 60
    static let maxReopens = 5
    static let window: TimeInterval = 60 * 60

    /// What the app knows when it decides, all read fresh each tick.
    struct Facts: Equatable {
        var on = false
        var installed = true
        var running = false
        /// A switch is running, or its journal waits for Claude to stay closed. A journal parked
        /// until Claude opens does not count: opening Claude is what it waits for.
        var switching = false
        /// Since when the app has seen Claude closed with no switch running; nil when it saw it
        /// running or switching last, which counts as closed from now.
        var closedSince: Date?
        /// When the app reopened Claude, oldest first.
        var reopens: [Date] = []
    }

    enum Decision: Equatable {
        /// The setting is off, Claude is not on this Mac, or Claude runs: nothing to do.
        case idle
        /// A switch owns Claude's process.
        case switching
        /// Claude is closed but not yet for `closedFor`; reopen at the date if it stays closed.
        case waiting(until: Date)
        case reopen
        /// The crash-loop guard: `maxReopens` in the last `window`. Reopens again from the date.
        case paused(until: Date)
    }

    static func decide(_ k: Facts, now: Date) -> Decision {
        guard k.on, k.installed, !k.running else { return .idle }
        guard !k.switching else { return .switching }
        let due = (k.closedSince ?? now).addingTimeInterval(closedFor)
        let recent = kept(k.reopens, now: now)
        if recent.count >= maxReopens, let oldest = recent.min() {
            return .paused(until: max(due, oldest.addingTimeInterval(window)))
        }
        return now > due ? .reopen : .waiting(until: due)
    }

    /// The reopens still inside the guard's window, so the list on disk never grows.
    static func kept(_ reopens: [Date], now: Date) -> [Date] {
        reopens.filter { now.timeIntervalSince($0) < window && $0 <= now }
    }

    /// The menu's line under the setting: the guard when it holds, else the last reopen.
    static func status(on: Bool, paused: Date?, lastReopen: Date?, now: Date) -> String? {
        guard on else { return nil }
        if let until = paused {
            return "Stopped: Claude closed \(maxReopens) times in an hour. Tries again at \(ClockText.time(until, now: now))."
        }
        return lastReopen.map { "Last reopened Claude: \(ClockText.time($0, now: now))" }
    }
}

enum ClockText {
    static func time(_ date: Date, now: Date) -> String {
        let hour = DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
        if Calendar.current.isDate(date, inSameDayAs: now) { return hour }
        if date > now, date.timeIntervalSince(now) < 6 * 86400 { return "\(date.formatted(.dateTime.weekday(.abbreviated))) \(hour)" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}
