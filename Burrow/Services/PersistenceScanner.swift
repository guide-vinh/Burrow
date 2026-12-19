import Foundation
import os

private let logger = Logger(subsystem: "fun.burrow", category: "PersistenceScanner")

/// Lists what is set up to start on its own — launchd agents and daemons,
/// cron lines, risky lines in shell startup files, `/etc/hosts` overrides —
/// and scores each with `SecurityHeuristics`. Read-only.
///
/// Every location is a parameter so tests run against a temp folder.
struct PersistenceScanner {

    struct Locations {
        var userAgents: URL
        var systemAgents: URL
        var daemons: URL
        var shellFiles: [URL]
        var hosts: URL
        /// Lines of `crontab -l`; `nil` → run it.
        var crontab: String?

        static var live: Locations {
            let home = URL(fileURLWithPath: NSHomeDirectory())
            let rc = [".zshrc", ".zprofile", ".zshenv", ".zlogin", ".bash_profile", ".bashrc", ".profile"]
                .map { home.appendingPathComponent($0) }
            let etc = ["/etc/zshrc", "/etc/zprofile", "/etc/zshenv", "/etc/profile", "/etc/bashrc"]
                .map { URL(fileURLWithPath: $0) }
            return Locations(
                userAgents: home.appendingPathComponent("Library/LaunchAgents"),
                systemAgents: URL(fileURLWithPath: "/Library/LaunchAgents"),
                daemons: URL(fileURLWithPath: "/Library/LaunchDaemons"),
                shellFiles: rc + etc,
                hosts: URL(fileURLWithPath: "/etc/hosts"),
                crontab: nil
            )
        }
    }

    var locations: Locations = .live
    /// Signature lookup; injectable for tests.
    var inspect: (URL) -> SignatureInfo = CodeSignInspector.inspect
    var now: Date = Date()
    /// Anything installed this recently is flagged for review.
    static let recentInstallWindow: TimeInterval = 7 * 24 * 3600

    func scan() -> [PersistenceItem] {
        var items: [PersistenceItem] = []
        items += launchItems(in: locations.userAgents, kind: .userLaunchAgent)
        items += launchItems(in: locations.systemAgents, kind: .systemLaunchAgent)
        items += launchItems(in: locations.daemons, kind: .launchDaemon)
        items += cronItems(locations.crontab ?? Self.readCrontab())
        items += shellItems(locations.shellFiles)
        items += hostsItems(locations.hosts)
        // Repeated lines (the same hosts entry twice) would share an id.
        var seen: Set<String> = []
        items = items.filter { seen.insert($0.id).inserted }
        logger.info("persistence scan: \(items.count, privacy: .public) items")
        return items
    }

    // MARK: - launchd

    func launchItems(in dir: URL, kind: PersistenceItem.Kind) -> [PersistenceItem] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: []
        )) ?? []
        // Hidden plists included: launchd loads `.name.plist` too.
        return files.filter { $0.pathExtension == "plist" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { launchItem(plist: $0, kind: kind) }
    }

    func launchItem(plist: URL, kind: PersistenceItem.Kind) -> PersistenceItem {
        let modified = try? plist.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        guard let data = try? Data(contentsOf: plist),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            let readable = FileManager.default.isReadableFile(atPath: plist.path)
            return PersistenceItem(
                kind: kind, sourceURL: plist, title: plist.deletingPathExtension().lastPathComponent,
                command: "", executableURL: nil, signer: nil,
                signals: [.review(readable
                    ? "isn't a valid property list"
                    : "only root can read it, so Burrow can't see what it runs")],
                schedule: [], modified: modified
            )
        }

        let label = dict["Label"] as? String ?? plist.deletingPathExtension().lastPathComponent
        var args = (dict["ProgramArguments"] as? [Any])?.compactMap { $0 as? String } ?? []
        if let program = dict["Program"] as? String {
            if args.isEmpty { args = [program] } else { args[0] = program }
        }
        let command = args.joined(separator: " ")

        var signals: [SecuritySignal] = []
        var executable: URL?
        var signer: String?

        if args.isEmpty {
            // Empty leftovers and `BundleProgram` jobs have no path to check.
            if dict["BundleProgram"] == nil {
                signals.append(.info(dict.isEmpty ? "empty: runs nothing" : "names no program"))
            }
        } else {
            let check = checkCommand(args)
            signals += check.signals
            executable = check.executable
            signer = check.signer

            // Pretends to be Apple: an Apple label on a program whose
            // signature was read and isn't Apple's. Apple's own shells and
            // interpreters carry no verdict (their script is checked), and a
            // missing program is reported as a leftover instead.
            let program = (args[0] as NSString).expandingTildeInPath
            let systemInterpreter = SecurityHeuristics.isInterpreter(program) && SecurityHeuristics.isSystemPath(program)
            let missing = program.hasPrefix("/") && !FileManager.default.fileExists(atPath: program)
            if (label.lowercased().hasPrefix("com.apple.") || plist.lastPathComponent.lowercased().hasPrefix("com.apple.")),
               !systemInterpreter, !missing,
               signer != "Apple", signer != SecurityHeuristics.unreadableSigner {
                signals.append(.suspicious("uses an Apple name but isn't signed by Apple"))
            }
        }

        if let modified, now.timeIntervalSince(modified) < Self.recentInstallWindow {
            // Updaters rewrite their plists all the time: a program signed
            // by a real developer only gets a note.
            signals.append(SecurityHeuristics.isVouched(signer)
                ? .info("installed or changed in the last 7 days")
                : .review("installed or changed in the last 7 days"))
        }

        var schedule: [String] = []
        if dict["RunAtLoad"] as? Bool == true { schedule.append("starts at login") }
        if dict["KeepAlive"] != nil, dict["KeepAlive"] as? Bool != false { schedule.append("restarts if quit") }
        if let s = dict["StartInterval"] as? Int { schedule.append("every \(Self.interval(s))") }
        if dict["StartCalendarInterval"] != nil { schedule.append("on a schedule") }
        if dict["WatchPaths"] != nil || dict["QueueDirectories"] != nil { schedule.append("when files change") }
        if dict["Disabled"] as? Bool == true {
            schedule.append("disabled")
            // A disabled job doesn't run; keep what it would do, at most "review".
            signals = signals.map { $0.severity == .suspicious ? .review($0.text) : $0 }
        }

        return PersistenceItem(
            kind: kind, sourceURL: plist, title: label, command: command,
            executableURL: executable, signer: signer, signals: signals,
            schedule: schedule, modified: modified
        )
    }

    /// Scores a command line: where the program lives, its signature, and
    /// — for interpreters — the inline code or the script it runs.
    func checkCommand(_ args: [String]) -> (signals: [SecuritySignal], executable: URL?, signer: String?) {
        var signals: [SecuritySignal] = []
        let program = (args[0] as NSString).expandingTildeInPath
        guard program.hasPrefix("/") else {
            // A bare name is looked up on launchd's PATH; nothing to inspect.
            return (SecurityHeuristics.contentSignals(args.joined(separator: " ")), nil, nil)
        }

        if SecurityHeuristics.isInterpreter(program) {
            // An interpreter outside macOS and Homebrew could be any binary
            // named `python3`: check its own signature too.
            var signer: String?
            if !SecurityHeuristics.isSystemPath(program), !SecurityHeuristics.isHomebrew(program) {
                let url = URL(fileURLWithPath: program)
                signals += SecurityHeuristics.locationSignals(for: program)
                if SecurityHeuristics.isMachO(url) {
                    let verdict = SecurityHeuristics.signature(inspect(url), path: program)
                    signals += verdict.signals
                    signer = verdict.signer
                }
            }
            if let code = SecurityHeuristics.inlineCode(in: args) {
                signals += SecurityHeuristics.contentSignals(code)
                return (signals, URL(fileURLWithPath: program), signer)
            }
            if let script = SecurityHeuristics.scriptPath(in: args) {
                let url = URL(fileURLWithPath: script)
                signals += SecurityHeuristics.locationSignals(for: script)
                if !FileManager.default.fileExists(atPath: script) {
                    signals.append(.review("the script it runs is missing"))
                } else if let text = SecurityHeuristics.scriptText(url) {
                    signals += SecurityHeuristics.contentSignals(text)
                    signals.append(.info("runs a script (scripts carry no signature)"))
                }
                return (signals, url, signer)
            }
            return (signals, URL(fileURLWithPath: program), signer)
        }

        let url = URL(fileURLWithPath: program)
        signals += SecurityHeuristics.locationSignals(for: program)
        guard FileManager.default.fileExists(atPath: program) else {
            signals.append(.review("leftover: the program it runs is gone (app removed?)"))
            return (signals, url, nil)
        }
        if SecurityHeuristics.isMachO(url) {
            let verdict = SecurityHeuristics.signature(inspect(url), path: program)
            signals += verdict.signals
            return (signals, url, verdict.signer)
        }
        if let text = SecurityHeuristics.scriptText(url) {
            signals += SecurityHeuristics.contentSignals(text)
            signals.append(.info("runs a script (scripts carry no signature)"))
        }
        return (signals, url, nil)
    }

    private static func interval(_ seconds: Int) -> String {
        if seconds % 3600 == 0 { return "\(seconds / 3600) h" }
        if seconds % 60 == 0 { return "\(seconds / 60) min" }
        return "\(seconds) s"
    }

    // MARK: - cron

    static func readCrontab() -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/crontab")
        p.arguments = ["-l"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        // Never let a wedged tool keep the scan spinning forever.
        let watchdog = DispatchWorkItem { [weak p] in p?.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: watchdog)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        watchdog.cancel()
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Every active crontab line is listed: cron is rarely used on macOS,
    /// so each one is worth a look.
    func cronItems(_ crontab: String) -> [PersistenceItem] {
        crontab.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && !Self.isCronVariable($0) }
            .map { line in
                var signals = SecurityHeuristics.contentSignals(line)
                for path in Self.absolutePaths(in: line) {
                    signals += SecurityHeuristics.locationSignals(for: path)
                }
                if signals.isEmpty { signals = [.review("runs on a timer (cron)")] }
                return PersistenceItem(
                    kind: .cron, sourceURL: nil, title: "crontab", command: line,
                    executableURL: nil, signer: nil, signals: signals, schedule: [], modified: nil
                )
            }
    }

    /// `MAILTO=me`, `PATH = /usr/bin`: settings, not jobs.
    static func isCronVariable(_ line: String) -> Bool {
        line.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\s*="#, options: .regularExpression) != nil
    }

    // MARK: - Shell startup files

    /// Only lines that match a risky pattern are listed; ordinary setup
    /// (`eval "$(brew shellenv)"`, PATH edits) is left out.
    func shellItems(_ files: [URL]) -> [PersistenceItem] {
        files.flatMap { file -> [PersistenceItem] in
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
            let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            // Blank lines count toward the line number; CRLF files too.
            let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
            return lines.enumerated().compactMap { n, raw in
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard !line.hasPrefix("#") else { return nil }
                var signals = SecurityHeuristics.contentSignals(line)
                for path in Self.absolutePaths(in: line) where SecurityHeuristics.isInThrowawayFolder(path) {
                    signals.append(.suspicious("runs something from a temporary or shared folder"))
                    break
                }
                guard !signals.isEmpty else { return nil }
                return PersistenceItem(
                    kind: .shellStartup, sourceURL: file, title: "\(file.lastPathComponent), line \(n + 1)",
                    command: line, executableURL: nil, signer: nil, signals: signals,
                    schedule: ["every new terminal"], modified: modified
                )
            }
        }
    }

    // MARK: - /etc/hosts

    private static let standardHosts: Set<String> = ["localhost", "broadcasthost", "ip6-localhost", "ip6-loopback"]

    /// Non-standard entries. Pointing a name at 0.0.0.0/127.0.0.1 is how
    /// ad blockers work (info); pointing it at another address redirects
    /// that site (review).
    func hostsItems(_ hosts: URL) -> [PersistenceItem] {
        guard let text = try? String(contentsOf: hosts, encoding: .utf8) else { return [] }
        let modified = try? hosts.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return text.split(separator: "\n").compactMap { raw in
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { return nil }
            let address = parts[0]
            let names = parts.dropFirst().filter { !Self.standardHosts.contains($0.lowercased()) }
            guard !names.isEmpty else { return nil }
            let blocking = ["0.0.0.0", "127.0.0.1", "::1", "::"].contains(address)
            // Docker Desktop writes `host.docker.internal` and friends.
            let docker = names.allSatisfy { $0.lowercased().hasSuffix(".docker.internal") }
            let signal: SecuritySignal = blocking
                ? .info("blocks \(names.joined(separator: ", "))")
                : docker
                ? .info("Docker Desktop's name for \(address)")
                : .review("sends \(names.joined(separator: ", ")) to \(address) instead of its real address")
            return PersistenceItem(
                kind: .hostsEntry, sourceURL: hosts, title: names.joined(separator: " "),
                command: line, executableURL: nil, signer: nil, signals: [signal],
                schedule: [], modified: modified
            )
        }
    }

    static func absolutePaths(in line: String) -> [String] {
        line.split(whereSeparator: { " \t'\";|&()".contains($0) })
            .map(String.init)
            .filter { $0.hasPrefix("/") || $0.hasPrefix("~/") }
            .map { ($0 as NSString).expandingTildeInPath }
    }
}
