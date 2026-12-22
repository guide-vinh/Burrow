import AppKit
import Foundation
import os

private let logger = Logger(subsystem: "fun.burrow", category: "SecurityViewModel")

/// Security tab: what starts on its own (`PersistenceScanner`) and which
/// processes use the network right now (`NetworkActivityScanner`). Both
/// are heuristic checks, not an antivirus. The only change it makes is
/// moving a launchd plist to the Trash, through `SafeFileOps`.
///
/// Findings the user marks as normal are remembered (UserDefaults) and
/// hidden from every filter but "Ignored" and "All". The key holds what
/// was judged — the startup item's command, the program's path and
/// signer — so if that changes, the finding comes back.
@MainActor
final class SecurityViewModel: ObservableObject {

    enum Filter: String, CaseIterable, Identifiable {
        case attention, suspicious, all, ignored
        var id: String { rawValue }
        var label: String {
            switch self {
            case .attention:  return "Needs a look"
            case .suspicious: return "Suspicious"
            case .all:        return "All"
            case .ignored:    return "Ignored"
            }
        }
        /// Whether a finding with severity `s`, ignored or not, is listed.
        func includes(_ s: SecuritySeverity, ignored: Bool) -> Bool {
            switch self {
            case .attention:  return !ignored && s >= .review
            case .suspicious: return !ignored && s == .suspicious
            case .all:        return true
            case .ignored:    return ignored
            }
        }
    }

    @Published private(set) var persistence: [PersistenceItem] = []
    @Published private(set) var network: [NetworkProcess] = []
    @Published private(set) var isScanning = false
    @Published private(set) var lastScan: Date?
    @Published var filter: Filter = .attention
    @Published var lastError: String?
    @Published var notice: String?
    /// Keys of findings marked as normal (see `ignoreKey`).
    @Published private(set) var ignoredKeys: Set<String>

    private let scanPersistence: @Sendable () -> [PersistenceItem]
    private let scanNetwork: @Sendable () -> [NetworkProcess]
    private let log: OperationLog
    private let defaults: UserDefaults
    static let ignoredDefaultsKey = "security.ignoredFindings"

    init(
        scanPersistence: @escaping @Sendable () -> [PersistenceItem] = { PersistenceScanner().scan() },
        scanNetwork: @escaping @Sendable () -> [NetworkProcess] = { NetworkActivityScanner().scan() },
        log: OperationLog = .shared,
        defaults: UserDefaults = .standard
    ) {
        self.scanPersistence = scanPersistence
        self.scanNetwork = scanNetwork
        self.log = log
        self.defaults = defaults
        self.ignoredKeys = Set(defaults.stringArray(forKey: Self.ignoredDefaultsKey) ?? [])
    }

    var hasResults: Bool { lastScan != nil }

    // MARK: - Lists

    var filteredPersistence: [PersistenceItem] {
        persistence.filter { filter.includes($0.severity, ignored: isIgnored($0)) }
            .sorted { ($0.severity, $1.title) > ($1.severity, $0.title) }
    }

    var filteredNetwork: [NetworkProcess] {
        network.filter { filter.includes($0.severity, ignored: isIgnored($0)) }
            .sorted { ($0.severity, $0.bytesOut) > ($1.severity, $1.bytesOut) }
    }

    func count(for filter: Filter) -> Int {
        persistence.filter { filter.includes($0.severity, ignored: isIgnored($0)) }.count
            + network.filter { filter.includes($0.severity, ignored: isIgnored($0)) }.count
    }

    // MARK: - Ignore ("this is normal")

    /// What the user judged: the startup item as a whole (its id holds
    /// the kind, file, label and command).
    nonisolated static func ignoreKey(_ item: PersistenceItem) -> String {
        "startup|\(item.id)"
    }

    /// What the user judged: the program file and who signed it, not the
    /// pid (which changes every launch). No path → its name.
    nonisolated static func ignoreKey(_ process: NetworkProcess) -> String {
        let what = process.executableURL?.path ?? "name:\(process.name)"
        return "network|\(what)|\(process.signer ?? "")"
    }

    func isIgnored(_ item: PersistenceItem) -> Bool { ignoredKeys.contains(Self.ignoreKey(item)) }
    func isIgnored(_ process: NetworkProcess) -> Bool { ignoredKeys.contains(Self.ignoreKey(process)) }

    func setIgnored(_ item: PersistenceItem, _ ignored: Bool) {
        setIgnored(key: Self.ignoreKey(item), ignored, label: item.sourceURL?.path ?? item.title)
    }

    func setIgnored(_ process: NetworkProcess, _ ignored: Bool) {
        setIgnored(key: Self.ignoreKey(process), ignored, label: process.executableURL?.path ?? process.name)
    }

    private func setIgnored(key: String, _ ignored: Bool, label: String) {
        if ignored { ignoredKeys.insert(key) } else { ignoredKeys.remove(key) }
        defaults.set(ignoredKeys.sorted(), forKey: Self.ignoredDefaultsKey)
        logger.info("security finding \(ignored ? "ignored" : "shown again", privacy: .public): \(label, privacy: .private)")
    }

    var suspiciousCount: Int { count(for: .suspicious) }
    var reviewCount: Int { count(for: .attention) - suspiciousCount }

    // MARK: - Scan

    func scan() async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        let p = scanPersistence, n = scanNetwork
        async let items = Task.detached(priority: .userInitiated) { p() }.value
        async let procs = Task.detached(priority: .userInitiated) { n() }.value
        // A plist trashed while the scan ran must not come back.
        persistence = await items.filter { item in
            item.sourceURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? true
        }
        network = await procs
        lastScan = Date()
        logger.info("security scan: \(self.persistence.count, privacy: .public) startup items, \(self.network.count, privacy: .public) processes")
    }

    // MARK: - Actions

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Moves a launchd plist to the Trash. The job stops loading at the
    /// next login or restart; a copy already running keeps running.
    func trash(_ item: PersistenceItem, dryRun: Bool = false) async {
        guard item.canTrash, let url = item.sourceURL else { return }
        // A scan in flight would put the item back when it lands.
        guard !isScanning else {
            lastError = "Wait for the scan to finish before moving \(url.lastPathComponent) to the Trash."
            return
        }
        do {
            let bytes = try await SafeFileOps.trash(url, dryRun: dryRun)
            do {
                try await log.append(OperationLogEntry(
                    timestamp: Date(), action: .trash, target: url.path, bytes: bytes, dryRun: dryRun))
            } catch {
                logger.error("Audit log failed for \(url.path, privacy: .private): \(error.localizedDescription, privacy: .public)")
            }
            if !dryRun {
                persistence.removeAll { $0.id == item.id }
                notice = "Moved \(url.lastPathComponent) to the Trash. It won't start at the next login; quit it now if it's running."
            }
        } catch {
            lastError = "Couldn't move \(url.lastPathComponent) to the Trash: \(error.localizedDescription)"
            logger.error("security trash failed for \(url.path, privacy: .private): \(error.localizedDescription, privacy: .public)")
        }
    }
}
