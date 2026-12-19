import Foundation

/// How much a Security-tab finding deserves a look. Heuristic, not a
/// malware verdict: `.suspicious` means "matches a pattern malware uses",
/// `.review` means "unusual, check you recognise it".
enum SecuritySeverity: Int, Comparable, Hashable, CaseIterable {
    case ok = 0
    case info = 1
    case review = 2
    case suspicious = 3

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    var label: String {
        switch self {
        case .ok:         return "OK"
        case .info:       return "INFO"
        case .review:     return "REVIEW"
        case .suspicious: return "SUSPICIOUS"
        }
    }
}

/// One reason a finding was flagged, with the severity it contributes.
struct SecuritySignal: Hashable {
    let severity: SecuritySeverity
    let text: String

    static func suspicious(_ text: String) -> Self { .init(severity: .suspicious, text: text) }
    static func review(_ text: String) -> Self { .init(severity: .review, text: text) }
    static func info(_ text: String) -> Self { .init(severity: .info, text: text) }
}

extension Array where Element == SecuritySignal {
    /// The worst signal's severity; `.ok` when there are none.
    var severity: SecuritySeverity { map(\.severity).max() ?? .ok }
}

/// Something set up to run without the user starting it: a launchd job,
/// a cron line, a line in a shell startup file, a `/etc/hosts` override.
struct PersistenceItem: Identifiable, Hashable {

    enum Kind: String, Hashable {
        case userLaunchAgent
        case systemLaunchAgent
        case launchDaemon
        case cron
        case shellStartup
        case hostsEntry

        var label: String {
            switch self {
            case .userLaunchAgent:   return "Launch agent (you)"
            case .systemLaunchAgent: return "Launch agent (all users)"
            case .launchDaemon:      return "Launch daemon (root)"
            case .cron:              return "Cron job"
            case .shellStartup:      return "Shell startup"
            case .hostsEntry:        return "Hosts file"
            }
        }
    }

    let kind: Kind
    /// The file that sets it up (plist, shell rc file, `/etc/hosts`). `nil`
    /// for crontab lines, which live in a protected spool.
    let sourceURL: URL?
    /// launchd label, or a short name for other kinds.
    let title: String
    /// What runs: the command line, the matching rc line, or the hosts entry.
    let command: String
    /// The program (or script) the command starts, when there is one on disk.
    let executableURL: URL?
    /// Signer of `executableURL`, e.g. "Apple", "Google LLC", "unsigned".
    let signer: String?
    let signals: [SecuritySignal]
    /// Runs at load / kept alive / on a timer — shown, not scored.
    let schedule: [String]
    let modified: Date?

    var id: String { "\(kind.rawValue)|\(sourceURL?.path ?? "")|\(title)|\(command)" }
    var severity: SecuritySeverity { signals.severity }

    /// Only launchd plists are removed by Burrow; other kinds are edited by hand.
    var canTrash: Bool {
        switch kind {
        case .userLaunchAgent, .systemLaunchAgent, .launchDaemon: return sourceURL != nil
        default: return false
        }
    }
}

/// A process with network sockets open right now, and what it talks to.
struct NetworkProcess: Identifiable, Hashable {

    struct Connection: Hashable {
        let proto: String        // tcp4, tcp6, udp4, udp6
        let local: String
        let remote: String       // "*:*" for a listener
        let state: String        // ESTABLISHED, LISTEN, … ("" for UDP)
        let bytesIn: Int64
        let bytesOut: Int64

        var isListening: Bool { state == "LISTEN" }
        /// Listening on every interface, so other machines can connect.
        var listensOnAllInterfaces: Bool {
            isListening && (local.hasPrefix("*:") || local.hasPrefix("0.0.0.0:") || local.hasPrefix("[::]:"))
        }
    }

    let pid: Int32
    let name: String
    let executableURL: URL?
    /// The executable file no longer exists (deleted after it started).
    let executableMissing: Bool
    let arguments: String?
    let signer: String?
    let connections: [Connection]
    let signals: [SecuritySignal]

    var id: Int32 { pid }
    var severity: SecuritySeverity { signals.severity }
    var bytesOut: Int64 { connections.reduce(0) { $0 + $1.bytesOut } }
    var bytesIn: Int64 { connections.reduce(0) { $0 + $1.bytesIn } }
    var outgoing: [Connection] { connections.filter { !$0.isListening } }
    var listeners: [Connection] { connections.filter(\.isListening) }
}
