import AppKit
import Foundation
import SwiftUI // ObservableObject + @Published only
import os

/// Backs the Monitoring tab. While enabled it checks the configured volumes
/// on a timer, raises a macOS notification when one drops to or below the
/// threshold, and — if the user filled in Slack — posts a report to their
/// channel. Owned by `AppDelegate`, so it runs whether or not a window is
/// open. Report logic lives in `DiskMonitorReport`, delivery in
/// `SlackClient` / `DiskMonitorNotifier`; I/O is injected for tests.
@MainActor
final class DiskMonitorViewModel: ObservableObject {

    /// Side effects, swappable in tests.
    struct Dependencies {
        var readAll: ([String]) async -> [DiskMonitorReport.Reading] = { await DiskMonitorReport.readAll($0) }
        var scanTopFolders: () async -> DiskMonitorReport.TopFolders? = { await DiskMonitorReport.scanTopFolders() }
        var post: (SlackClient.Message, _ token: String, _ channel: String) async throws -> SlackClient.PostedMessage? = { message, token, channel in
            try await SlackClient(token: token).post(message, to: channel)
        }
        var deleteMessage: (SlackClient.PostedMessage, _ token: String) async throws -> Void = { posted, token in
            try await SlackClient(token: token).delete(posted)
        }
        var replyCount: (SlackClient.PostedMessage, _ token: String) async throws -> Int = { posted, token in
            try await SlackClient(token: token).replyCount(of: posted)
        }
        /// Asks for notification permission (may show the system prompt);
        /// true when banners may be shown.
        var authorize: () async -> Bool = { await DiskMonitorNotifier.authorize() }
        /// Reads, without prompting, whether the user turned notifications off.
        var notificationsDenied: () async -> Bool = { await DiskMonitorNotifier.isDenied() }
        var now: () -> Date = { Date() }
        /// Shows the low-disk notification; true when it was delivered.
        var notify: ([DiskMonitorReport.Reading], Double) async -> Bool = { await DiskMonitorNotifier.notify($0, threshold: $1) }
    }

    private let logger = Logger(subsystem: "fun.burrow", category: "DiskMonitorViewModel")
    private let defaults: UserDefaults
    private let keychain: Keychain
    private let deps: Dependencies
    private let recheckDelay: UInt64
    /// Longest single sleep of the timer. It waits for `nextCheck` by wall
    /// clock in slices, since `Task.sleep`'s clock stops while the Mac sleeps.
    private let timerSlice: TimeInterval
    private static let tokenAccount = "bot-token"
    /// How long a top-folder list is reused while a disk stays low, so each
    /// check doesn't walk the whole home folder again.
    private static let topFoldersMaxAge: TimeInterval = 3600
    /// When the daily schedule last ran (or was set up), so a run missed
    /// while Burrow wasn't running is caught up at launch.
    private static let lastDailyRunKey = "diskMonitorLastDailyRun"
    /// The last low-disk alert in Slack, deleted once a newer alert is up.
    /// Kept across launches, while the monitor is off and across token changes.
    private static let lastAlertKey = "diskMonitorLastSlackAlert"
    /// Old alerts still to delete: saved before the delete starts, so a quit
    /// mid-delete doesn't lose them. Transient failures stay for the next alert.
    private static let pendingDeletesKey = "diskMonitorSlackAlertsToDelete"
    private static let maxPendingDeletes = 20

    @Published var settings: DiskMonitorSettings {
        didSet {
            guard settings != oldValue else { return }
            settings.save(to: defaults)
            if settings.enabled != oldValue.enabled || settings.intervalMinutes != oldValue.intervalMinutes
                || settings.schedule != oldValue.schedule || settings.dailyMinute != oldValue.dailyMinute {
                // A schedule set up now has nothing to catch up on yet.
                if settings.schedule == .daily { recordDailyRun() }
                reschedule()
            } else if settings.enabled,
                      settings.thresholdPercent != oldValue.thresholdPercent || settings.paths != oldValue.paths {
                if settings.schedule == .interval {
                    recheckSoon()
                } else {
                    // Daily: the user chose when checks (and Slack posts)
                    // happen, so only refresh what the tab shows.
                    refreshReadingsSoon()
                }
            }
        }
    }
    @Published private(set) var hasSlackToken = false
    @Published private(set) var lastReadings: [DiskMonitorReport.Reading] = []
    @Published private(set) var lastChecked: Date?
    /// When the timer fires next; nil while the monitor is off.
    @Published private(set) var nextCheck: Date?
    @Published private(set) var isChecking = false
    @Published private(set) var slackStatus: String?
    /// The user declined notifications; the tab says so.
    @Published private(set) var notificationsDenied = false

    private var loop: Task<Void, Never>?
    private var pendingRecheck: Task<Void, Never>?
    /// Bumped by every reschedule (enable, disable, interval change). A check
    /// started under an older generation stops at its next await, so it
    /// can't post after the monitor was turned off or overwrite reset state.
    private var generation = 0
    /// A check was asked for while one was running; run once more after it.
    private var recheckQueued = false
    /// Paths whose low state the user has already been notified about. A
    /// notification fires when this set grows; a path is only added once
    /// the notification was actually delivered.
    private var alertingPaths: Set<String> = []
    /// When each currently unreadable path was first found unreadable, so a
    /// long outage doesn't keep the low hold.
    private var unreadableSince: [String: Date] = [:]
    /// Unreadable paths already reported to Slack in this outage. Only set
    /// once a post succeeded, so a failed post (or Slack set up later) still
    /// reports it.
    private var postedOutages: Set<String> = []
    /// A path that was alerted as low and then unreadable for longer than
    /// this is alerted again if it comes back still low. With a few minutes'
    /// slack, so on a daily schedule "unreadable at one run, back at the
    /// next" always counts, whatever the run's exact second.
    static let unreadableHoldLimit: TimeInterval = 24 * 60 * 60
    private static let holdLimitSlack: TimeInterval = 5 * 60
    /// A low-disk notification couldn't be delivered yet (permission still
    /// undetermined); granting permission re-checks right away.
    private var notificationPending = false
    private var topFoldersCache: (date: Date, alerting: Set<String>, top: DiskMonitorReport.TopFolders)?
    private var wakeObserver: NSObjectProtocol?
    private var timeZoneObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard, keychain: Keychain = .slack,
         dependencies: Dependencies = Dependencies(), recheckDelay: UInt64 = 1_000_000_000,
         timerSlice: TimeInterval = 60) {
        self.defaults = defaults
        self.keychain = keychain
        self.deps = dependencies
        self.recheckDelay = recheckDelay
        self.timerSlice = timerSlice
        self.settings = DiskMonitorSettings.load(from: defaults)
        // The Keychain is read lazily (`refreshSlackToken`), not here: this
        // object is created at launch, including as the XCTest host.
    }

    // MARK: - Scheduling

    /// Starts the timer if enabled and catches up after sleep, after a time
    /// zone change, and on launch for a daily run missed while Burrow wasn't
    /// running. Called once from `AppDelegate`; safe to call again.
    func start() {
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleWake() }
            }
        }
        if timeZoneObserver == nil {
            timeZoneObserver = NotificationCenter.default.addObserver(
                forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleTimeZoneChange() }
            }
        }
        guard loop == nil else { return }
        reschedule(checkNow: settings.schedule == .daily ? missedDailyRun() : nil)
    }

    /// The daily time is local time; after travel, recompute it.
    func handleTimeZoneChange() {
        // Make sure Calendar.current picks up the new zone.
        NSTimeZone.resetSystemTimeZone()
        guard settings.enabled, settings.schedule == .daily else { return }
        reschedule(checkNow: false)
    }

    /// A daily run was due since the last one (or since the schedule was set
    /// up) and didn't happen, e.g. the Mac was off at that time.
    func missedDailyRun(now: Date? = nil) -> Bool {
        guard settings.schedule == .daily,
              let last = defaults.object(forKey: Self.lastDailyRunKey) as? Date
        else { return false }
        return last < settings.lastScheduledRun(atOrBefore: now ?? deps.now())
    }

    private func recordDailyRun() {
        defaults.set(deps.now(), forKey: Self.lastDailyRunKey)
    }

    func setLastDailyRunForTesting(_ date: Date) {
        defaults.set(date, forKey: Self.lastDailyRunKey)
    }

    /// The timer notices an overdue check within one slice; on wake, run it
    /// right away (also a daily check missed while asleep) and restart the
    /// schedule from here.
    func handleWake(now: Date = Date()) {
        guard settings.enabled, let next = nextCheck, now >= next else { return }
        reschedule(checkNow: true)
    }

    /// Restarts the timer. By default an interval schedule checks at once and
    /// a daily one waits for its time, so enabling it at noon doesn't post.
    private func reschedule(checkNow: Bool? = nil) {
        let checkFirst = checkNow ?? (settings.schedule == .interval)
        generation += 1
        loop?.cancel()
        loop = nil
        pendingRecheck?.cancel()
        pendingRecheck = nil
        nextCheck = nil
        guard settings.enabled else {
            // Start fresh next time: a disk still low on re-enable notifies again.
            alertingPaths = []
            unreadableSince = [:]
            postedOutages = []
            notificationPending = false
            lastReadings = []
            topFoldersCache = nil
            recheckQueued = false
            return
        }
        // Only while monitoring: no Keychain access on launch when it's off.
        refreshSlackToken()
        // Daily and not checking now: still show current numbers in the tab.
        if !checkFirst { refreshReadingsSoon(delay: 0) }
        // Ask in parallel, never awaited by the timer: the system prompt only
        // returns once the user answers, and an ignored prompt must not stop
        // monitoring. A first alert sent before the answer isn't delivered,
        // so it is retried on the next check.
        Task { [weak self] in
            guard let self else { return }
            let granted = await self.deps.authorize()
            // The hint reflects the real setting, not a failed request.
            await self.refreshNotificationStatus()
            // Not on a daily schedule: a re-check there would post outside
            // the chosen time; the held-back alert waits for the next run.
            if granted && self.notificationPending && self.settings.enabled && self.settings.schedule == .interval {
                self.recheckSoon()
            }
        }
        loop = Task { [weak self] in
            var runNow = checkFirst
            while !Task.isCancelled {
                let slice: TimeInterval
                do {
                    guard let self else { return }
                    // Unstructured, so cancelling the loop (interval change)
                    // never cancels a Slack post that's already in flight.
                    if runNow {
                        if self.settings.schedule == .daily { self.recordDailyRun() }
                        Task { await self.check() }
                    }
                    runNow = true
                    self.nextCheck = self.settings.nextRun(after: self.deps.now())
                    slice = self.timerSlice
                }
                // Wait until `nextCheck` by wall clock, in short slices: one
                // long Task.sleep would not count time the Mac spent asleep.
                while !Task.isCancelled {
                    let remaining: TimeInterval
                    do {
                        guard let self, let next = self.nextCheck else { return }
                        remaining = next.timeIntervalSince(self.deps.now())
                    }
                    if remaining <= 0 { break }
                    try? await Task.sleep(nanoseconds: UInt64(min(remaining, slice) * 1_000_000_000))
                }
            }
        }
    }

    /// Read-only refresh of the volume readings for the tab and menu bar: no
    /// notification, no Slack, alert state untouched. Debounced like
    /// `recheckSoon`.
    private func refreshReadingsSoon(delay: UInt64? = nil) {
        pendingRecheck?.cancel()
        let gen = generation
        pendingRecheck = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay ?? self?.recheckDelay ?? 0)
            guard !Task.isCancelled, let self, self.settings.enabled else { return }
            let readings = await self.deps.readAll(self.settings.paths)
            guard gen == self.generation, !self.isChecking else { return }
            self.lastReadings = readings
        }
    }

    /// A new threshold or volume list takes effect right away instead of at
    /// the next timer tick — otherwise the tab shows "Low disk space" while
    /// notifications and Slack still reflect the old values for up to an
    /// interval. Debounced so a burst of edits sends one report.
    private func recheckSoon() {
        pendingRecheck?.cancel()
        pendingRecheck = Task { [weak self] in
            try? await Task.sleep(nanoseconds: self?.recheckDelay ?? 0)
            guard !Task.isCancelled, let self, self.settings.enabled else { return }
            // Unstructured, like the timer's: cancelling this debounce later
            // must not cancel the check (and its Slack post) once started.
            Task { await self.check() }
        }
    }

    /// Re-reads the notification permission (no prompt), e.g. when the
    /// user comes back from System Settings.
    func refreshNotificationStatus() async {
        notificationsDenied = await deps.notificationsDenied()
    }

    // MARK: - Checking

    var isSlackConfigured: Bool { hasSlackToken && !settings.slackChannel.isEmpty }

    /// The last readings of paths still in the settings, for the tab and the
    /// menu bar: a removed path disappears at once, not at the next reading.
    var visibleReadings: [DiskMonitorReport.Reading] {
        lastReadings.filter { settings.paths.contains($0.path) }
    }

    var isAlert: Bool {
        DiskMonitorReport.isAlert(visibleReadings, threshold: settings.thresholdPercent)
    }

    /// Watched paths the last reading couldn't read (not mounted, a typo, or
    /// a mount that didn't answer in time).
    var unreadablePaths: [String] { visibleReadings.filter(\.failed).map(\.path) }

    /// Reads every path, notifies on a new alert and posts to Slack when
    /// configured. Called by the timer, re-checks and "Check Now". If a check
    /// is already running, this one is queued to run right after it.
    func check() async {
        guard !isChecking else {
            recheckQueued = true
            return
        }
        isChecking = true
        defer {
            isChecking = false
            if recheckQueued {
                recheckQueued = false
                if settings.enabled { Task { await self.check() } }
            }
        }

        let gen = generation
        let s = settings
        // Outages are timed from when the check started, not how long the read took.
        let now = deps.now()
        let readings = await deps.readAll(s.paths)
        guard gen == generation else { return }
        lastReadings = readings
        lastChecked = Date()

        let low = Set(readings.filter { $0.isLow(threshold: s.thresholdPercent) }.map(\.path))
        let failed = Set(readings.filter(\.failed).map(\.path))
        // Outages: a path that's back after more than a day is alerted again
        // if still low; one not yet reported is posted once (below).
        for (path, since) in unreadableSince where !failed.contains(path) {
            if now.timeIntervalSince(since) > Self.unreadableHoldLimit - Self.holdLimitSlack {
                alertingPaths.remove(path)
            }
            unreadableSince[path] = nil
        }
        for path in failed where unreadableSince[path] == nil { unreadableSince[path] = now }
        postedOutages.formIntersection(failed)
        let unreportedOutages = failed.subtracting(postedOutages)
        // A path that was low and now can't be read (a NAS timing out, a
        // drive unplugged) stays counted, so it doesn't notify again when
        // it's back and still low — unless it was gone for over a day.
        let alerting = low.union(alertingPaths.intersection(failed))
        if alerting.isSubset(of: alertingPaths) {
            alertingPaths = alerting
            notificationPending = false
        } else {
            let delivered = await deps.notify(readings, s.thresholdPercent)
            guard gen == generation else {
                // Rescheduled meanwhile (e.g. interval change): the user did
                // see this alert, so don't repeat it on the next check.
                if delivered && settings.enabled { alertingPaths.formUnion(alerting) }
                return
            }
            // Undelivered (e.g. permission not granted yet): keep the new
            // paths out, so the next check tries again.
            alertingPaths = delivered ? alerting : alerting.intersection(alertingPaths)
            notificationPending = !delivered
            if !delivered {
                await refreshNotificationStatus()
                guard gen == generation else { return }
            }
        }

        let alert = !low.isEmpty
        // Alert-only still posts a path that became unreadable, once per outage.
        guard alert || !unreportedOutages.isEmpty || !s.alertOnly else { return }

        // The report only goes to Slack. Without a token and a channel there is
        // nothing to send, so don't walk the home folder either: it's slow, and
        // without Full Disk Access it can raise macOS privacy prompts.
        let token = keychain.read(Self.tokenAccount)
        hasSlackToken = token != nil
        guard let token, !settings.slackChannel.isEmpty else { return }

        let wantTop = alert && s.includeTopFolders
        let top = wantTop ? await topFolders(alerting: low, generation: gen) : nil
        guard gen == generation else { return }
        // Token removed (Remove Token) or channel cleared during the scan: no post.
        guard hasSlackToken, !settings.slackChannel.isEmpty else { return }
        let message = DiskMonitorReport.message(
            host: s.displayName, readings: readings, threshold: s.thresholdPercent,
            topFolders: top, includeTopSection: wantTop, mentions: settings.slackMentions
        )
        let sent = await post(message, token: token, channel: settings.slackChannel, success: "Report sent to Slack.")
        guard sent.ok else { return }
        // Any report listing an unreadable path reports its outage.
        if gen == generation { postedOutages.formUnion(failed) }
        // Only an alert replaces the previous alert; OK and outage-only
        // reports leave it. Even if rescheduled meanwhile: the alert is up.
        if alert, let ref = sent.ref { replaceLastAlert(with: ref, token: token) }
    }

    // MARK: - Replacing the previous alert

    private(set) var lastAlert: SlackClient.PostedMessage? {
        get { stored(Self.lastAlertKey) }
        set { store(newValue, Self.lastAlertKey) }
    }

    private(set) var pendingAlertDeletes: [SlackClient.PostedMessage] {
        get { stored(Self.pendingDeletesKey) ?? [] }
        set { store(newValue.isEmpty ? nil : newValue, Self.pendingDeletesKey) }
    }

    /// Deletes in flight, so overlapping alerts don't delete the same message twice.
    private var deletingAlerts: Set<SlackClient.PostedMessage> = []

    /// Records the new alert and deletes the previous one (plus any whose
    /// delete failed before) in the background, so a slow delete doesn't
    /// hold up the next check.
    private func replaceLastAlert(with posted: SlackClient.PostedMessage, token: String) {
        var pending = pendingAlertDeletes
        if let previous = lastAlert, previous != posted, !pending.contains(previous) { pending.append(previous) }
        pendingAlertDeletes = Self.capped(pending, keeping: deletingAlerts, max: Self.maxPendingDeletes)
        lastAlert = posted
        let targets = pendingAlertDeletes.filter { !deletingAlerts.contains($0) }
        guard !targets.isEmpty else { return }
        deletingAlerts.formUnion(targets)
        Task { [weak self] in await self?.deleteAlerts(targets, token: token) }
    }

    private func deleteAlerts(_ targets: [SlackClient.PostedMessage], token: String) async {
        for target in targets {
            var done = true
            do {
                if try await hasReplies(target, token: token) {
                    // Deleting it would leave "This message was deleted" over the discussion.
                    logger.info("Keeping an old Slack alert: people replied in its thread")
                } else {
                    try await deps.deleteMessage(target, token)
                }
            } catch {
                logger.error("Replacing an old Slack alert failed: \(error.localizedDescription, privacy: .public)")
                // Retry only transient failures; others (already gone, another app's message) are dropped.
                done = !Self.isTransient(error)
            }
            deletingAlerts.remove(target)
            if done { pendingAlertDeletes.removeAll { $0 == target } }
        }
    }

    /// Only a transient lookup failure is thrown (retried with the next alert).
    /// Any other (no `channels:history` scope, bot not in the channel, message
    /// already gone) counts as no replies, so the alert is deleted as before.
    private func hasReplies(_ posted: SlackClient.PostedMessage, token: String) async throws -> Bool {
        do {
            return try await deps.replyCount(posted, token) > 0
        } catch where !Self.isTransient(error) {
            return false
        }
    }

    /// Drops the oldest entries over `max`, but never one being deleted: its
    /// delete may still fail transiently and must stay to be retried.
    nonisolated static func capped(_ list: [SlackClient.PostedMessage], keeping inFlight: Set<SlackClient.PostedMessage>,
                                   max: Int) -> [SlackClient.PostedMessage] {
        var overflow = list.count - max
        return list.filter { item in
            guard overflow > 0, !inFlight.contains(item) else { return true }
            overflow -= 1
            return false
        }
    }

    /// A delete that failed this way may work later.
    nonisolated static func isTransient(_ error: Error) -> Bool {
        switch error {
        case SlackClient.SlackError.api(let code):
            return ["ratelimited", "internal_error", "fatal_error", "request_timeout", "service_unavailable"].contains(code)
        case SlackClient.SlackError.http(let status):
            return status == 429 || status >= 500
        case is URLError, is DecodingError:   // DecodingError: a non-JSON reply, e.g. from a proxy
            return true
        default:
            return false   // e.g. cancellation
        }
    }

    private func stored<T: Decodable>(_ key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private func store<T: Encodable>(_ value: T?, _ key: String) {
        if let value, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    /// The cached list while it's fresh and no new path became low;
    /// otherwise a new (time-bounded) scan.
    private func topFolders(alerting: Set<String>, generation gen: Int) async -> DiskMonitorReport.TopFolders? {
        if let cache = topFoldersCache,
           deps.now().timeIntervalSince(cache.date) < Self.topFoldersMaxAge,
           alerting.isSubset(of: cache.alerting) {
            return cache.top
        }
        let top = await deps.scanTopFolders()
        // A stale check (monitor reset meanwhile) must not refill the cache,
        // and a partial list (walk hit its time limit) isn't worth keeping:
        // the next check should try the full walk again.
        if let top, !top.partial, gen == generation { topFoldersCache = (deps.now(), alerting, top) }
        return top
    }

    /// "Send Test Message" — verifies token, channel and bot membership.
    func sendTestMessage() async {
        guard let token = keychain.read(Self.tokenAccount), !settings.slackChannel.isEmpty else {
            slackStatus = "Fill in the bot token and channel, then Save."
            return
        }
        let message = DiskMonitorReport.testMessage(host: settings.displayName)
        await post(message, token: token, channel: settings.slackChannel, success: "Test message sent.")
    }

    /// `ref` is where the message landed, when Slack said.
    @discardableResult
    private func post(_ message: SlackClient.Message, token: String, channel: String,
                      success: String) async -> (ok: Bool, ref: SlackClient.PostedMessage?) {
        do {
            let ref = try await deps.post(message, token, channel)
            slackStatus = success
            return (true, ref)
        } catch {
            logger.error("Slack post failed: \(error.localizedDescription, privacy: .public)")
            slackStatus = Self.explain(error)
            return (false, nil)
        }
    }

    /// Turns the common Slack error codes into something actionable.
    nonisolated static func explain(_ error: Error) -> String {
        guard case SlackClient.SlackError.api(let code) = error else {
            return error.localizedDescription
        }
        switch code {
        case "not_in_channel": return "The bot isn't in that channel. Run /invite @your-bot in Slack."
        case "channel_not_found": return "Channel not found. Check the channel link."
        case "invalid_auth", "not_authed", "token_revoked": return "The bot token was rejected. Check it and save again."
        case "missing_scope": return "The Slack app needs the chat:write scope."
        default: return "Slack error: \(code)."
        }
    }

    /// "Reset to Defaults…": options back to defaults, keeping monitoring
    /// on/off and the Slack connection (see `resetToDefaults`).
    func resetSettings() {
        settings = settings.resetToDefaults()
    }

    // MARK: - Slack token (Keychain)

    /// Re-reads whether a token is stored. Cheap enough for the Slack
    /// section's `onAppear`; kept off the launch path.
    func refreshSlackToken() {
        hasSlackToken = keychain.read(Self.tokenAccount) != nil
    }

    /// Stores a new token; true when it was written. Blank input is ignored —
    /// removing the token is the explicit "Remove Token" button, never a side
    /// effect of saving.
    @discardableResult
    func saveSlackToken(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if keychain.write(trimmed, for: Self.tokenAccount) {
            hasSlackToken = true
            slackStatus = "Token saved to the Keychain."
            return true
        }
        slackStatus = "Couldn't save the token to the Keychain."
        return false
    }

    /// Status line after the Slack channel or tags were saved.
    func noteSlackSettingsSaved() {
        slackStatus = "Slack settings saved."
    }

    func removeSlackToken() {
        if keychain.delete(Self.tokenAccount) {
            hasSlackToken = false
            slackStatus = "Token removed."
        } else {
            slackStatus = "Couldn't remove the token from the Keychain."
        }
    }
}
