import AppKit
import Foundation
import os

private let logger = Logger(subsystem: "fun.burrow", category: "SecurityViewModel")

/// Security tab: what starts on its own (`PersistenceScanner`) and which
/// processes use the network right now (`NetworkActivityScanner`). Both
/// are heuristic checks, not an antivirus. The only change it makes is
/// moving a launchd plist to the Trash, through `SafeFileOps`.
@MainActor
final class SecurityViewModel: ObservableObject {

    enum Filter: String, CaseIterable, Identifiable {
        case attention, suspicious, all
        var id: String { rawValue }
        var label: String {
            switch self {
            case .attention:  return "Needs a look"
            case .suspicious: return "Suspicious"
            case .all:        return "All"
            }
        }
        func includes(_ s: SecuritySeverity) -> Bool {
            switch self {
            case .attention:  return s >= .review
            case .suspicious: return s == .suspicious
            case .all:        return true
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

    private let scanPersistence: @Sendable () -> [PersistenceItem]
    private let scanNetwork: @Sendable () -> [NetworkProcess]
    private let log: OperationLog

    init(
        scanPersistence: @escaping @Sendable () -> [PersistenceItem] = { PersistenceScanner().scan() },
        scanNetwork: @escaping @Sendable () -> [NetworkProcess] = { NetworkActivityScanner().scan() },
        log: OperationLog = .shared
    ) {
        self.scanPersistence = scanPersistence
        self.scanNetwork = scanNetwork
        self.log = log
    }

    var hasResults: Bool { lastScan != nil }

    // MARK: - Lists

    var filteredPersistence: [PersistenceItem] {
        persistence.filter { filter.includes($0.severity) }
            .sorted { ($0.severity, $1.title) > ($1.severity, $0.title) }
    }

    var filteredNetwork: [NetworkProcess] {
        network.filter { filter.includes($0.severity) }
            .sorted { ($0.severity, $0.bytesOut) > ($1.severity, $1.bytesOut) }
    }

    func count(for filter: Filter) -> Int {
        persistence.filter { filter.includes($0.severity) }.count
            + network.filter { filter.includes($0.severity) }.count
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
