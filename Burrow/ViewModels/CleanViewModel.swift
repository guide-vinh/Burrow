import AppKit               // NSWorkspace.activateFileViewerSelecting
import Foundation
import SwiftUI // ObservableObject + @Published only — no Color/Font/Image
import os

/// Drives the Clean tab. Loads the catalog from the bundle, runs scans
/// against `RuleEngine`, tracks selection state, and forwards apply
/// actions. Pure data; views map data → visuals.
@MainActor
final class CleanViewModel: ObservableObject {

    // MARK: - Logger

    private let logger = Logger(subsystem: "fun.burrow", category: "CleanViewModel")

    // MARK: - Published state

    @Published private(set) var categories: [CleanCategory] = []
    @Published private(set) var scanResults: [String: ScanResult] = [:]
    @Published var selectedCategoryIds: Set<String> = []
    @Published var dryRun: Bool = false
    @Published private(set) var isScanning: Bool = false
    @Published private(set) var isApplying: Bool = false
    @Published private(set) var lastError: String? = nil
    @Published private(set) var previewBanner: PreviewSummary? = nil

    // node_modules section
    @Published private(set) var nodeModulesEntries: [NodeModulesEntry] = []
    @Published var nodeModulesSelection: Set<URL> = []
    @Published private(set) var isScanningNodeModules: Bool = false
    @Published var nodeModulesSort: NodeModulesSort = .parentMtime

    // Flutter section
    @Published private(set) var flutterProjects: [FlutterProjectEntry] = []
    @Published var flutterSelection: Set<URL> = []  // keyed by projectURL
    @Published private(set) var isScanningFlutterProjects: Bool = false
    @Published var flutterSort: FlutterSort = .pubspecMtime

    // Git worktrees section. Never part of "Select all": a worktree can
    // hold uncommitted work, so each one is ticked on purpose (or via
    // `selectSuggestedWorktrees()`).
    @Published private(set) var worktreeEntries: [GitWorktreeEntry] = []
    @Published var worktreeSelection: Set<URL> = []
    @Published private(set) var isScanningWorktrees: Bool = false
    /// A worktree scan has finished at least once.
    @Published private(set) var hasScannedWorktrees: Bool = false
    @Published var worktreeSort: WorktreeSort = .size

    // Docker section (IRREVERSIBLE — runs `docker … prune`, never trash)
    @Published private(set) var dockerCacheEntries: [DockerCacheEntry] = []
    @Published var dockerSelection: Set<DockerCacheEntry.Kind> = []
    @Published private(set) var isScanningDockerCache: Bool = false
    @Published private(set) var isPruningDocker: Bool = false

    // MARK: - Dependencies

    private var engine: RuleEngine?
    private let log: OperationLog
    private let isAppRunning: (String) -> Bool
    private var bannerDismissTask: Task<Void, Never>?

    // MARK: - Init

    /// Production initializer. Catalog is loaded asynchronously by
    /// `loadCatalog()` (typically from `View.task { await vm.loadCatalog() }`).
    init(log: OperationLog = .shared, isAppRunning: @escaping (String) -> Bool = CleanViewModel.isRunning) {
        self.log = log
        self.isAppRunning = isAppRunning
    }

    /// Test convenience: pre-built catalog, no Bundle.main lookup. Defaults
    /// the selection to every category whose `defaultEnabled == true`.
    init(
        catalog: CleanCatalog,
        log: OperationLog = .shared,
        isAppRunning: @escaping (String) -> Bool = CleanViewModel.isRunning
    ) {
        self.log = log
        self.isAppRunning = isAppRunning
        self.categories = catalog.categories
        self.engine = RuleEngine(catalog: catalog, log: log)
        self.selectedCategoryIds = Set(catalog.categories.filter { $0.defaultEnabled }.map(\.id))
    }

    // MARK: - Catalog

    /// Loads `CleanRules.json` from `Bundle.main`, builds the engine,
    /// and pre-selects categories where `defaultEnabled == true`. Sets
    /// `lastError` (and leaves state empty) on failure.
    /// Idempotent — once a catalog is loaded, repeated calls are no-ops
    /// so re-mounting the view via tab-switch preserves selection + scan.
    func loadCatalog() async {
        guard categories.isEmpty else { return }

        // Prefer a downloaded catalog when one is cached, valid, and newer;
        // otherwise this returns the bundled resource.
        let url = CatalogStore.shared.url(for: .cleanRules)

        let catalog: CleanCatalog
        do {
            catalog = try RuleEngine.loadCatalog(from: url)
        } catch {
            lastError = "Failed to load catalog: \(error.localizedDescription)"
            logger.error("Failed to decode CleanRules.json: \(error.localizedDescription, privacy: .public)")
            return
        }

        let installed = Self.filterInstalled(catalog.categories)
        let installedCatalog = CleanCatalog(
            schemaVersion: catalog.schemaVersion,
            catalogVersion: catalog.catalogVersion,
            categories: installed
        )

        self.categories = installed
        self.engine = RuleEngine(catalog: installedCatalog, log: log)
        self.selectedCategoryIds = Set(installed.filter { $0.defaultEnabled }.map(\.id))
        self.lastError = nil

        logger.info(
            "Catalog loaded: \(installed.count, privacy: .public) of \(catalog.categories.count, privacy: .public) categories present on disk"
        )
    }

    /// Drops categories whose every rule resolves to nothing on disk.
    /// Keeps categories with at least one existing path. Command-only
    /// rules are always kept (we can't probe whether the executable
    /// will succeed without running it).
    static func filterInstalled(_ categories: [CleanCategory]) -> [CleanCategory] {
        categories.filter { category in
            category.rules.contains { rule in
                switch rule {
                case let .directoryContents(path, _, _, _),
                     let .glob(path, _, _, _):
                    return !PathResolver.resolve(path).isEmpty
                case .command:
                    return true
                }
            }
        }
    }

    // MARK: - Scan

    /// Scans every loaded category and stores results in `scanResults`
    /// keyed by category id. Toggles `isScanning` for the duration.
    func scan() async {
        guard let engine else {
            lastError = "Catalog not loaded"
            logger.warning("scan() called before catalog was loaded")
            return
        }

        isScanning = true
        defer { isScanning = false }

        let results = await engine.scanAll(categories)

        var dict: [String: ScanResult] = [:]
        dict.reserveCapacity(results.count)
        for result in results {
            dict[result.categoryId] = result
        }
        self.scanResults = dict
        self.lastError = nil
        dismissPreviewBanner()  // a fresh scan invalidates any prior preview

        let totalBytes = dict.values.reduce(0) { $0 + $1.totalBytes }
        logger.info(
            "Scan complete: \(dict.count, privacy: .public) categories, \(totalBytes, privacy: .public) bytes total"
        )
    }

    // MARK: - Apply

    /// Trashes (or dry-runs) every ScanResult belonging to a selected
    /// category. A failed item never aborts the batch; failures are
    /// summed into one plain-language `lastError`.
    /// Categories whose app is open are skipped and stay selected, so the
    /// user can quit it and clean again.
    /// On a real (non-dry) apply, removes the categories that cleaned
    /// without a single failure from `scanResults` and
    /// `selectedCategoryIds`, even if another category failed. A category
    /// with failures stays listed and selected, shrunk to the items that
    /// are still on disk. (Previously this wiped the entire scan dict,
    /// which made the header "Found N reclaimable" total jump to zero
    /// after a partial cleanup.)
    func apply(permanently: Bool = false) async {
        lastError = nil
        let tally = await runApply(permanently: permanently)
        if dryRun && (tally.failures == 0 || tally.items > 0) {
            previewBanner = PreviewSummary(items: tally.items, bytes: tally.bytes)
            scheduleBannerDismiss()
        }
        reportFailures(tally)
    }

    /// Category half of `apply`: does the work and returns what happened,
    /// leaving `lastError` (other than "Catalog not loaded") to the caller.
    private func runApply(permanently: Bool) async -> RunTally {
        var tally = RunTally()
        guard let engine else {
            lastError = "Catalog not loaded"
            logger.warning("apply() called before catalog was loaded")
            return tally
        }

        isApplying = true
        defer { isApplying = false }

        var appliedIds: Set<String> = []
        var remaining: [String: ScanResult] = [:]
        let blockedIds = Set(categoriesBlockedByRunningApps.map(\.id))

        for id in selectedCategoryIds.subtracting(blockedIds) {
            guard let result = scanResults[id] else { continue }

            let outcome: RuleEngine.ApplyOutcome
            do {
                outcome = try await engine.apply(result, dryRun: dryRun, permanently: permanently)
            } catch {
                // Only cancellation throws; stop and keep what already ran.
                logger.info("Apply cancelled before \(id, privacy: .public)")
                break
            }

            tally.items += outcome.succeededCount
            tally.bytes += outcome.bytes
            tally.failures += outcome.failedItems.count
            if let reason = outcome.firstFailure { tally.noteFailure(reason) }

            if outcome.failedItems.isEmpty {
                appliedIds.insert(id)
                logger.info(
                    "Apply succeeded for \(id, privacy: .public) (dryRun=\(self.dryRun, privacy: .public))"
                )
            } else {
                // Keep only the items that failed so sizes aren't stale.
                remaining[id] = ScanResult(categoryId: id, items: outcome.failedItems)
                logger.error(
                    "Apply left \(outcome.failedItems.count, privacy: .public) items in \(id, privacy: .public)"
                )
            }
        }

        if !dryRun {
            // Drop only the categories we fully emptied; leave the rest
            // of the scan visible so the header still shows the
            // remaining reclaimable total.
            for id in appliedIds {
                scanResults.removeValue(forKey: id)
            }
            for (id, result) in remaining {
                scanResults[id] = result
            }
            selectedCategoryIds.subtract(appliedIds)
            if !appliedIds.isEmpty { dismissPreviewBanner() }
            logger.info("Real apply finished; \(appliedIds.count, privacy: .public) categories cleared")
        }
        return tally
    }

    /// Whether an app with `bundleId` is open right now.
    nonisolated static func isRunning(_ bundleId: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).isEmpty
    }

    /// Selected, scanned categories whose `requiresAppQuit` app is open.
    /// Clearing a cache under a running app can break it or lose its state.
    private var categoriesBlockedByRunningApps: [CleanCategory] {
        categories.filter { category in
            guard let bundleId = category.requiresAppQuit,
                  selectedCategoryIds.contains(category.id),
                  scanResults[category.id] != nil else { return false }
            return isAppRunning(bundleId)
        }
    }

    // MARK: - Errors

    /// What one stage of a run (categories, node_modules, Flutter) did.
    private struct RunTally {
        var items = 0
        var bytes: Int64 = 0
        var failures = 0
        var firstFailure: String?

        mutating func noteFailure(_ reason: String) {
            if firstFailure == nil { firstFailure = reason }
        }

        mutating func add(_ other: RunTally) {
            items += other.items
            bytes += other.bytes
            failures += other.failures
            if let reason = other.firstFailure { noteFailure(reason) }
        }
    }

    /// Sets one plain-language `lastError` for the run when anything failed.
    private func reportFailures(_ tally: RunTally) {
        guard tally.failures > 0 else { return }
        let noun = tally.failures == 1 ? "item" : "items"
        var message = "Couldn't clean \(tally.failures) \(noun)."
        if let reason = tally.firstFailure { message += " \(reason)" }
        lastError = message
    }

    /// User taps the × on the error banner.
    func dismissError() {
        lastError = nil
    }

    // MARK: - Banner

    /// Banner wording for the current run: dry-run → preview, real
    /// trash → trashed, real permanent delete → deleted.
    private func bannerKind(permanently: Bool) -> PreviewSummary.Kind {
        if dryRun { return .preview }
        return permanently ? .deleted : .trashed
    }

    /// User taps the × on the banner.
    func dismissPreviewBanner() {
        bannerDismissTask?.cancel()
        bannerDismissTask = nil
        previewBanner = nil
    }

    /// URL of the operations log file, exposed so the view can hand it
    /// to `Environment(\.openURL)` or `NSWorkspace.open(_:)`.
    var operationsLogURL: URL {
        log.logURL
    }

    /// Auto-dismiss the banner after a short delay so it doesn't sit
    /// indefinitely. Cancellable — repeated previews reset the timer.
    private func scheduleBannerDismiss() {
        bannerDismissTask?.cancel()
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.previewBanner = nil }
        }
    }

    // MARK: - Computed

    /// Total bytes across all scanned items belonging to selected
    /// categories. Drives the footer total.
    var selectedTotalBytes: Int64 {
        selectedCategoryIds
            .compactMap { scanResults[$0]?.totalBytes }
            .reduce(0, +)
    }

    /// Total bytes across the entire scan. Drives the header subtitle
    /// "Found N GB reclaimable".
    var totalReclaimable: Int64 {
        scanResults.values.reduce(0) { $0 + $1.totalBytes }
    }

    /// True iff any scan (categories + node_modules + Flutter + Docker)
    /// is in flight. Drives the unified header Scan button's spinner.
    var isScanningAny: Bool {
        isScanning
            || isScanningNodeModules
            || isScanningFlutterProjects
            || isScanningDockerCache
            || isScanningWorktrees
    }

    /// Combined item count for the footer label — categories + project caches.
    var combinedSelectedItemCount: Int {
        selectedItemCount + nodeModulesSelection.count + flutterSelection.count + worktreeSelection.count
    }

    /// Combined byte total for the footer label.
    var combinedSelectedBytes: Int64 {
        selectedTotalBytes + worktreeSelectedBytes
            + projectCacheBytes(selectedOnly: true, outside: selectedWorktreeURLs)
    }

    /// Combined reclaimable across all lists — drives the header
    /// subtitle. Includes Docker's reclaimable purely as an informational
    /// total; Docker is NOT part of the trash footer (see
    /// `pruneSelectedDocker`).
    var combinedReclaimable: Int64 {
        totalReclaimable
            + projectCacheBytes(selectedOnly: false, outside: worktreeEntries.map(\.url))
            + dockerCacheEntries.reduce(0) { $0 + $1.reclaimableBytes }
            + worktreeEntries.reduce(0) { $0 + $1.totalBytes }
    }

    /// True iff there's at least one selection across categories, node_modules,
    /// or Flutter projects.
    var hasAnySelection: Bool {
        selectedItemCount > 0
            || !nodeModulesSelection.isEmpty
            || !flutterSelection.isEmpty
            || !worktreeSelection.isEmpty
    }

    /// Number of selected categories — i.e. how many checkboxes the
    /// user ticked. Drives the footer's "N categories" label.
    var selectedCategoryCount: Int {
        selectedCategoryIds.count
    }

    /// Number of underlying ScanItems (filesystem paths) across all
    /// selected categories. Drives the footer's "M paths" label.
    var selectedItemCount: Int {
        selectedCategoryIds
            .compactMap { scanResults[$0]?.items.count }
            .reduce(0, +)
    }

    /// Reveal the first existing path of `category` in Finder.
    /// Walks rules in declaration order, resolves each via PathResolver,
    /// and opens whichever URL exists first. No-op if nothing resolves
    /// (which shouldn't happen post-`filterInstalled`, but harmless).
    func revealInFinder(_ category: CleanCategory) {
        for rule in category.rules {
            let path: String
            switch rule {
            case let .directoryContents(p, _, _, _),
                 let .glob(p, _, _, _):
                path = p
            case .command:
                continue
            }
            if let url = PathResolver.resolve(path).first {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                return
            }
        }
        logger.warning("revealInFinder: no resolvable path for \(category.id, privacy: .public)")
    }

    /// True iff every non-empty list (categories + node_modules + Flutter)
    /// is fully selected. Drives the global "Select all" header checkbox.
    var allItemsSelected: Bool {
        var hasAny = false
        if !categories.isEmpty {
            hasAny = true
            if selectedCategoryIds.count != categories.count { return false }
        }
        if !nodeModulesEntries.isEmpty {
            hasAny = true
            if nodeModulesSelection.count != nodeModulesEntries.count { return false }
        }
        if !flutterProjects.isEmpty {
            hasAny = true
            if flutterSelection.count != flutterProjects.count { return false }
        }
        return hasAny
    }

    /// True iff every category in `group` is currently selected. Drives a
    /// group's "select all" checkbox.
    func isGroupSelected(_ group: [CleanCategory]) -> Bool {
        !group.isEmpty && group.allSatisfy { selectedCategoryIds.contains($0.id) }
    }

    /// Select all categories in `group`, or clear them if they're already all
    /// selected. A partial selection counts as not-all → selects the rest.
    func toggleGroup(_ group: [CleanCategory]) {
        let ids = group.map(\.id)
        if isGroupSelected(group) {
            selectedCategoryIds.subtract(ids)
        } else {
            selectedCategoryIds.formUnion(ids)
        }
    }

    /// Toggle every item across all three lists on (any → all) or off
    /// (all → none). Empty lists are no-ops.
    func toggleSelectAll() {
        if allItemsSelected {
            selectedCategoryIds = []
            nodeModulesSelection = []
            flutterSelection = []
            // Worktrees are never selected by "Select all", but clearing
            // means clearing: nothing may stay ticked out of sight.
            worktreeSelection = []
        } else {
            selectedCategoryIds = Set(categories.map(\.id))
            nodeModulesSelection = Set(nodeModulesEntries.map(\.url))
            flutterSelection = Set(flutterProjects.map(\.projectURL))
        }
    }

    /// Categories grouped by `CategoryGroup`, sorted alphabetically by
    /// the group's raw value for stable UI ordering. Categories that were
    /// scanned and found empty (0 bytes) are hidden — only meaningful
    /// results stay in the list. Un-scanned categories are always shown.
    var categoriesByGroup: [(group: CategoryGroup, categories: [CleanCategory])] {
        let visible = categories.filter { category in
            guard let result = scanResults[category.id] else { return true }
            return result.totalBytes > 0
        }
        let grouped = Dictionary(grouping: visible, by: \.group)
        return grouped
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { (group: $0.key, categories: $0.value) }
    }

    // MARK: - node_modules

    /// Sort key for the node_modules list.
    enum NodeModulesSort: String, CaseIterable, Identifiable {
        case parentMtime  // last project edit (excluding node_modules)
        case nodeModulesMtime  // last `npm install` / build
        case size  // descending size

        var id: String { rawValue }
        var label: String {
            switch self {
            case .parentMtime:      return "Project last edited"
            case .nodeModulesMtime: return "node_modules last touched"
            case .size:             return "Size"
            }
        }
    }

    /// Entries sorted per `nodeModulesSort`. View binds to this so the list
    /// re-orders without re-scanning.
    var sortedNodeModules: [NodeModulesEntry] {
        switch nodeModulesSort {
        case .parentMtime:
            return nodeModulesEntries.sorted { $0.parentMtime < $1.parentMtime }
        case .nodeModulesMtime:
            return nodeModulesEntries.sorted { $0.nodeModulesMtime < $1.nodeModulesMtime }
        case .size:
            return nodeModulesEntries.sorted { $0.totalBytes > $1.totalBytes }
        }
    }

    /// Total bytes of currently-selected entries — drives the footer label.
    var nodeModulesSelectedBytes: Int64 {
        nodeModulesEntries
            .filter { nodeModulesSelection.contains($0.url) }
            .reduce(0) { $0 + $1.totalBytes }
    }

    /// Run every scan concurrently — categories + node_modules +
    /// Flutter + Docker. Used by the unified Scan button so the user
    /// gets one progress affordance instead of four.
    func scanAll() async {
        async let a: () = scan()
        async let b: () = scanNodeModules()
        async let c: () = scanFlutterProjects()
        async let d: () = scanDockerCache()
        async let e: () = scanWorktrees()
        _ = await (a, b, c, d, e)
    }

    /// Apply every selection — categories + node_modules + Flutter caches.
    /// The banner totals what actually succeeded (not the selection), and
    /// one `lastError` covers every failure in the run. `permanently`
    /// bypasses the Trash (callers must confirm with the user first).
    func applyAll(permanently: Bool = false) async {
        let hasCategories = selectedItemCount > 0
        let hasNodeModules = !nodeModulesSelection.isEmpty
        let hasFlutter = !flutterSelection.isEmpty
        let hasWorktrees = !worktreeSelection.isEmpty
        guard hasCategories || hasNodeModules || hasFlutter || hasWorktrees else { return }

        lastError = nil
        let blocked = categoriesBlockedByRunningApps

        var tally = RunTally()
        worktreesHandledThisRun = []
        defer { worktreesHandledThisRun = [] }
        if hasCategories { tally.add(await runApply(permanently: permanently)) }
        // Worktrees before project caches: a selected node_modules or Flutter
        // project inside a trashed worktree then counts as already gone.
        if hasWorktrees { tally.add(await runTrashWorktrees(permanently: permanently)) }
        if hasNodeModules { tally.add(await runTrashNodeModules(permanently: permanently)) }
        if hasFlutter { tally.add(await runTrashFlutterProjects(permanently: permanently)) }

        if tally.items > 0 || !blocked.isEmpty {
            previewBanner = PreviewSummary(
                items: tally.items,
                bytes: tally.bytes,
                kind: bannerKind(permanently: permanently),
                skippedApps: blocked.map(\.title)
            )
            if dryRun { scheduleBannerDismiss() }
        } else {
            dismissPreviewBanner()
        }
        reportFailures(tally)
    }

    /// Walk `~/` looking for node_modules directories. Long-running on
    /// large home dirs; toggles `isScanningNodeModules` for the duration.
    func scanNodeModules() async {
        isScanningNodeModules = true
        defer { isScanningNodeModules = false }

        let scanner = NodeModulesScanner()
        let entries = await scanner.scanHomeDirectory()
        nodeModulesEntries = entries
        // Drop any prior selections that no longer exist on disk.
        nodeModulesSelection.formIntersection(Set(entries.map(\.url)))

        logger.info("node_modules scan: \(entries.count, privacy: .public) dirs")
    }

    /// Trash every selected node_modules dir. Honors `dryRun`. Removes
    /// successfully-trashed entries from the list; failures land in
    /// `lastError`. `permanently` bypasses the Trash (callers must
    /// confirm with the user first).
    func trashSelectedNodeModules(permanently: Bool = false) async {
        guard !nodeModulesSelection.isEmpty else { return }
        lastError = nil
        let tally = await runTrashNodeModules(permanently: permanently)
        if tally.failures == 0 || tally.items > 0 {
            previewBanner = PreviewSummary(
                items: tally.items,
                bytes: tally.bytes,
                kind: bannerKind(permanently: permanently)
            )
        }
        reportFailures(tally)
    }

    private func runTrashNodeModules(permanently: Bool) async -> RunTally {
        var tally = RunTally()
        let targets = nodeModulesEntries.filter { nodeModulesSelection.contains($0.url) }
        var removed: Set<URL> = []   // acted on
        var vanished: Set<URL> = []  // already gone: not work done, not a failure
        var bytesReclaimed: Int64 = 0

        for entry in targets {
            // Went with its worktree earlier in this run (or would have, in a dry run).
            if Self.isInside(entry.url, anyOf: worktreesHandledThisRun) {
                vanished.insert(entry.url)
                continue
            }
            do {
                let bytes = permanently
                    ? try await SafeFileOps.permanentlyDelete(entry.url, dryRun: dryRun)
                    : try await SafeFileOps.trash(entry.url, dryRun: dryRun)
                bytesReclaimed += bytes
                removed.insert(entry.url)
                try? await log.append(OperationLogEntry(
                    timestamp: Date(),
                    action: permanently ? .permanentDelete : .trash,
                    target: entry.url.path,
                    bytes: bytes,
                    dryRun: dryRun
                ))
            } catch SafeFileError.doesNotExist {
                vanished.insert(entry.url)
            } catch {
                tally.failures += 1
                tally.noteFailure(RuleEngine.failureMessage(for: error, url: entry.url))
                logger.error(
                    "trash failed for \(entry.url.path, privacy: .private): \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        if !dryRun {
            let gone = removed.union(vanished)
            nodeModulesEntries.removeAll { gone.contains($0.url) }
            nodeModulesSelection.subtract(gone)
        }
        tally.items = removed.count
        tally.bytes = bytesReclaimed
        return tally
    }

    // MARK: - Git worktrees

    /// Sort key for the worktree list.
    enum WorktreeSort: String, CaseIterable, Identifiable {
        case size          // descending size
        case lastActivity  // oldest first
        case repository    // grouped by repository, then name

        var id: String { rawValue }
        var label: String {
            switch self {
            case .size:         return "Size"
            case .lastActivity: return "Last activity"
            case .repository:   return "Repository"
            }
        }
    }

    var sortedWorktrees: [GitWorktreeEntry] {
        switch worktreeSort {
        case .size:
            return worktreeEntries.sorted { $0.totalBytes > $1.totalBytes }
        case .lastActivity:
            return worktreeEntries.sorted { $0.lastActivity < $1.lastActivity }
        case .repository:
            return worktreeEntries.sorted {
                ($0.repoName.lowercased(), $0.name.lowercased()) < ($1.repoName.lowercased(), $1.name.lowercased())
            }
        }
    }

    var worktreeSelectedBytes: Int64 {
        worktreeEntries
            .filter { worktreeSelection.contains($0.url) }
            .reduce(0) { $0 + $1.totalBytes }
    }

    /// Worktrees safe to trash (see `GitWorktreeEntry.isSuggested`).
    var suggestedWorktrees: [GitWorktreeEntry] {
        worktreeEntries.filter { $0.isSuggested() }
    }

    /// Selected worktrees that hold something at risk (uncommitted edits,
    /// orphan commits, a lock, recent activity, unknown status). Drives
    /// the extra warning in the Delete confirmation.
    var selectedRiskyWorktreeCount: Int {
        worktreeEntries.filter { worktreeSelection.contains($0.url) && !$0.isSuggested() }.count
    }

    /// Select exactly the suggested worktrees; other worktree ticks are cleared.
    func selectSuggestedWorktrees() {
        worktreeSelection = Set(suggestedWorktrees.map(\.url))
    }

    /// Find linked git worktrees under `~/` and read their git status.
    func scanWorktrees() async {
        isScanningWorktrees = true
        defer { isScanningWorktrees = false }

        let entries = await GitWorktreeScanner().scanHomeDirectory()
        setWorktreeEntries(entries)
        hasScannedWorktrees = true
        logger.info("worktree scan: \(entries.count, privacy: .public) worktrees")
    }

    /// Installs a scan result, dropping ticks on worktrees that are gone
    /// and on ones that were suggested but no longer are (work started in
    /// it, its session resumed): a tick given to a safe folder must not
    /// carry over to a risky one. Ticks the user put on a folder that was
    /// already not suggested stay.
    /// Internal so tests can feed entries without walking the disk.
    func setWorktreeEntries(_ entries: [GitWorktreeEntry]) {
        let wasSuggested = Set(worktreeEntries.filter { $0.isSuggested() }.map(\.url))
        worktreeEntries = entries
        let keep = Set(entries.filter { !wasSuggested.contains($0.url) || $0.isSuggested() }.map(\.url))
        worktreeSelection.formIntersection(keep)
    }

    /// Re-checks, just before trashing, which folders are in use now:
    /// a scan can be hours old. Injectable for tests.
    var worktreesInUse: ([GitWorktreeEntry]) async -> Set<URL>? = { entries in
        await Task.detached { ClaudeSessionScanner.foldersInUse(entries) }.value
    }

    /// Of the given entries (suggested by the scan), those that no longer
    /// look safe now: new edits, recent activity, work in a clone inside.
    /// Injectable for tests.
    var worktreesChangedSinceScan: ([GitWorktreeEntry]) async -> Set<URL> = { entries in
        await GitWorktreeScanner().changedSinceScan(entries)
    }

    private var selectedWorktreeURLs: [URL] {
        worktreeEntries.map(\.url).filter { worktreeSelection.contains($0) }
    }

    /// Worktrees trashed (or previewed) so far in the current `applyAll`.
    /// node_modules / Flutter caches inside them are not handled twice.
    private var worktreesHandledThisRun: [URL] = []

    /// True if `url` is one of `roots` or inside one.
    nonisolated static func isInside(_ url: URL, anyOf roots: [URL]) -> Bool {
        let path = url.standardizedFileURL.path
        return roots.contains { root in
            let r = root.standardizedFileURL.path
            return path == r || path.hasPrefix(r + "/")
        }
    }

    /// node_modules + Flutter bytes (all, or only the selected ones), leaving
    /// out anything inside `worktrees`: those bytes are already in the
    /// worktree's own size.
    private func projectCacheBytes(selectedOnly: Bool, outside worktrees: [URL]) -> Int64 {
        let nm = nodeModulesEntries.filter {
            (!selectedOnly || nodeModulesSelection.contains($0.url)) && !Self.isInside($0.url, anyOf: worktrees)
        }
        let fl = flutterProjects.filter {
            (!selectedOnly || flutterSelection.contains($0.projectURL)) && !Self.isInside($0.projectURL, anyOf: worktrees)
        }
        return nm.reduce(0) { $0 + $1.totalBytes } + fl.reduce(0) { $0 + $1.totalBytes }
    }

    /// Trash (or permanently delete) each selected worktree folder. The
    /// repository's branches and its `.git/worktrees` bookkeeping are left
    /// alone, so a worktree restored from the Trash works again;
    /// `git worktree prune` clears the bookkeeping once it's gone for good.
    private func runTrashWorktrees(permanently: Bool) async -> RunTally {
        var tally = RunTally()
        let targets = worktreeEntries.filter { worktreeSelection.contains($0.url) }
        var removed: Set<URL> = []
        var vanished: Set<URL> = []
        var bytesReclaimed: Int64 = 0

        // Never pull a folder out from under a running program or an open
        // session; if that can't be checked, leave them all.
        let inUse = await worktreesInUse(targets)
        // A folder ticked because the scan suggested it must still be safe:
        // new edits since then keep it. Folders ticked although the scan
        // flagged them were chosen knowingly and aren't re-judged.
        let changed = await worktreesChangedSinceScan(targets.filter { $0.isSuggested() })

        for entry in targets {
            if inUse == nil || inUse?.contains(entry.url) == true {
                tally.failures += 1
                tally.noteFailure(inUse == nil
                    ? "Couldn't check whether \(entry.name) is in use, so it was left alone."
                    : "\(entry.name) is in use by a running program or an open session, so it was left alone.")
                continue
            }
            if changed.contains(entry.url) {
                tally.failures += 1
                tally.noteFailure("\(entry.name) has new work or activity since the scan, so it was left alone. Scan again to check it.")
                continue
            }
            do {
                let bytes = permanently
                    ? try await SafeFileOps.permanentlyDelete(entry.url, dryRun: dryRun)
                    : try await SafeFileOps.trash(entry.url, dryRun: dryRun)
                bytesReclaimed += bytes
                removed.insert(entry.url)
                try? await log.append(OperationLogEntry(
                    timestamp: Date(),
                    action: permanently ? .permanentDelete : .trash,
                    target: entry.url.path,
                    bytes: bytes,
                    dryRun: dryRun
                ))
            } catch SafeFileError.doesNotExist {
                vanished.insert(entry.url)
            } catch {
                tally.failures += 1
                tally.noteFailure(RuleEngine.failureMessage(for: error, url: entry.url))
                logger.error(
                    "worktree trash failed for \(entry.url.path, privacy: .private): \(error.localizedDescription, privacy: .public)"
                )
            }
        }

        worktreesHandledThisRun = Array(removed)
        if !dryRun {
            let gone = removed.union(vanished)
            worktreeEntries.removeAll { gone.contains($0.url) }
            worktreeSelection.subtract(gone)
        }
        tally.items = removed.count
        tally.bytes = bytesReclaimed
        return tally
    }

    // MARK: - Flutter projects

    /// Sort key for the Flutter projects list.
    enum FlutterSort: String, CaseIterable, Identifiable {
        case pubspecMtime  // last project edit (pubspec.yaml mtime)
        case cacheMtime  // newer of .dart_tool / build mtimes
        case size  // descending size

        var id: String { rawValue }
        var label: String {
            switch self {
            case .pubspecMtime: return "Project last edited"
            case .cacheMtime:   return "Caches last touched"
            case .size:         return "Size"
            }
        }
    }

    /// Entries sorted per `flutterSort`. View binds to this so the list
    /// re-orders without re-scanning.
    var sortedFlutterProjects: [FlutterProjectEntry] {
        switch flutterSort {
        case .pubspecMtime:
            return flutterProjects.sorted { $0.pubspecMtime < $1.pubspecMtime }
        case .cacheMtime:
            return flutterProjects.sorted { $0.lastTouchedMtime < $1.lastTouchedMtime }
        case .size:
            return flutterProjects.sorted { $0.totalBytes > $1.totalBytes }
        }
    }

    /// Total bytes across currently-selected Flutter projects.
    var flutterSelectedBytes: Int64 {
        flutterProjects
            .filter { flutterSelection.contains($0.projectURL) }
            .reduce(0) { $0 + $1.totalBytes }
    }

    /// Walk `~/` looking for pubspec.yaml files. Long-running on large
    /// home dirs; toggles `isScanningFlutterProjects` for the duration.
    func scanFlutterProjects() async {
        isScanningFlutterProjects = true
        defer { isScanningFlutterProjects = false }

        let scanner = FlutterProjectScanner()
        let entries = await scanner.scanHomeDirectory()
        flutterProjects = entries
        // Drop any prior selections that no longer exist on disk.
        flutterSelection.formIntersection(Set(entries.map(\.projectURL)))

        logger.info("Flutter scan: \(entries.count, privacy: .public) projects")
    }

    /// Trash `.dart_tool` and `build` for every selected Flutter project.
    /// Honors `dryRun`. A project is removed from the list only if every
    /// cache it owns trashed successfully; failures land in `lastError`.
    /// `permanently` bypasses the Trash (callers must confirm with the
    /// user first).
    func trashSelectedFlutterProjects(permanently: Bool = false) async {
        guard !flutterSelection.isEmpty else { return }
        lastError = nil
        let tally = await runTrashFlutterProjects(permanently: permanently)
        if tally.failures == 0 || tally.items > 0 {
            previewBanner = PreviewSummary(
                items: tally.items,
                bytes: tally.bytes,
                kind: bannerKind(permanently: permanently)
            )
        }
        reportFailures(tally)
    }

    private func runTrashFlutterProjects(permanently: Bool) async -> RunTally {
        var tally = RunTally()
        let targets = flutterProjects.filter { flutterSelection.contains($0.projectURL) }
        var removed: Set<URL> = []
        var bytesReclaimed: Int64 = 0

        for entry in targets {
            if Self.isInside(entry.projectURL, anyOf: worktreesHandledThisRun) {
                removed.insert(entry.projectURL)
                continue
            }
            let caches = [entry.dartToolURL, entry.buildURL].compactMap { $0 }
            var allOK = true
            var actedOnCache = false
            for cacheURL in caches {
                do {
                    let bytes = permanently
                        ? try await SafeFileOps.permanentlyDelete(cacheURL, dryRun: dryRun)
                        : try await SafeFileOps.trash(cacheURL, dryRun: dryRun)
                    bytesReclaimed += bytes
                    actedOnCache = true
                    try? await log.append(OperationLogEntry(
                        timestamp: Date(),
                        action: permanently ? .permanentDelete : .trash,
                        target: cacheURL.path,
                        bytes: bytes,
                        dryRun: dryRun
                    ))
                } catch SafeFileError.doesNotExist {
                    // Already gone: neither work done nor a failure, so a
                    // retry can still clear the project.
                    continue
                } catch {
                    allOK = false
                    tally.failures += 1
                    tally.noteFailure(RuleEngine.failureMessage(for: error, url: cacheURL))
                    logger.error(
                        "trash failed for \(cacheURL.path, privacy: .private): \(error.localizedDescription, privacy: .public)"
                    )
                }
            }
            if allOK { removed.insert(entry.projectURL) }
            // A project counts once if any of its caches really moved, so
            // the banner shows real work even when its other cache failed.
            if actedOnCache { tally.items += 1 }
        }

        if !dryRun {
            flutterProjects.removeAll { removed.contains($0.projectURL) }
            flutterSelection.subtract(removed)
        }
        tally.bytes = bytesReclaimed
        return tally
    }

    // MARK: - Docker cache (IRREVERSIBLE — separate from the trash flow)
    //
    // `docker … prune` deletes immediately and cannot be restored from
    // the Trash, so Docker selections are *deliberately* excluded from
    // `applyAll`, `hasAnySelection`, `toggleSelectAll`, and the footer
    // totals. The DockerCacheSection card hosts its own Reclaim button
    // and confirmation dialog. Only `combinedReclaimable` (informational
    // header total) and `isScanningAny` (unified Scan spinner) include it.

    /// Sum of reclaimable bytes across currently-selected Docker kinds.
    /// Drives the in-card "Reclaim N MB" button label.
    var dockerSelectedBytes: Int64 {
        dockerCacheEntries
            .filter { dockerSelection.contains($0.kind) }
            .reduce(0) { $0 + $1.reclaimableBytes }
    }

    /// Asks the Docker daemon what's reclaimable via the CLI scanner.
    /// On the FIRST populated scan, pre-ticks the safe defaults
    /// (`Kind.defaultEnabled`); on subsequent scans, preserves the
    /// user's selection and only drops kinds that vanished. Safe no-op
    /// if Docker isn't installed or the daemon is down — the scanner
    /// returns `[]`.
    func scanDockerCache() async {
        let isFirstPopulatedScan = dockerCacheEntries.isEmpty

        isScanningDockerCache = true
        defer { isScanningDockerCache = false }

        let scanner = DockerCacheScanner()
        let entries = await scanner.scan()
        dockerCacheEntries = entries

        let present = Set(entries.map(\.kind))
        if isFirstPopulatedScan {
            dockerSelection = Set(
                entries.filter { $0.kind.defaultEnabled }.map(\.kind)
            )
        } else {
            dockerSelection.formIntersection(present)
        }

        logger.info("Docker scan: \(entries.count, privacy: .public) reclaimable classes")
    }

    /// Run `docker … prune` for every selected kind. IRREVERSIBLE —
    /// callers (i.e. `DockerCacheSection`) must confirm with the user
    /// first when `dryRun == false`. In dry-run mode nothing runs, but
    /// a preview banner still reports the would-reclaim total and audit
    /// entries are appended with `dryRun: true`.
    func pruneSelectedDocker() async {
        guard !dockerSelection.isEmpty else { return }

        let targets = dockerCacheEntries.filter { dockerSelection.contains($0.kind) }
        lastError = nil

        isPruningDocker = true
        defer { isPruningDocker = false }

        let succeeded: Set<DockerCacheEntry.Kind>
        if dryRun {
            // Pretend every selection succeeded — used only for the
            // preview banner and audit log; nothing is pruned.
            succeeded = Set(targets.map(\.kind))
        } else {
            let scanner = DockerCacheScanner()
            succeeded = await scanner.prune(targets.map(\.kind))
        }

        var bytesReclaimed: Int64 = 0
        for entry in targets where succeeded.contains(entry.kind) {
            bytesReclaimed += entry.reclaimableBytes
            let argv = entry.kind.pruneArguments.joined(separator: " ")
            try? await log.append(OperationLogEntry(
                timestamp: Date(),
                action: .exec,
                target: "docker \(argv)",
                bytes: entry.reclaimableBytes,
                dryRun: dryRun
            ))
        }

        if !dryRun {
            dockerCacheEntries.removeAll { succeeded.contains($0.kind) }
            dockerSelection.subtract(succeeded)
        }

        let failed = targets.filter { !succeeded.contains($0.kind) }
        if !failed.isEmpty {
            let names = failed.map { $0.title.lowercased() }.joined(separator: ", ")
            let noun = failed.count == 1 ? "item" : "items"
            lastError = "Couldn't clean \(failed.count) Docker \(noun) (\(names)). Check that Docker is running and try again."
        }

        // Docker prune never goes through the Trash, so a real run
        // reads as a delete. No success banner when nothing succeeded.
        if failed.isEmpty || !succeeded.isEmpty {
            previewBanner = PreviewSummary(
                items: succeeded.count,
                bytes: bytesReclaimed,
                kind: dryRun ? .preview : .deleted
            )
            if dryRun { scheduleBannerDismiss() }
        } else {
            dismissPreviewBanner()
        }
    }
}
