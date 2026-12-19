import Darwin
import Foundation

/// Finds the temp folders Claude Code sessions leave in
/// `/tmp/claude-<uid>/`. Each session keeps a scratchpad there, and
/// sessions put clones, git worktrees and whole build folders in it; the
/// folders stay until macOS restarts, so they pile up to many gigabytes.
/// Read-only — removal goes through `SafeFileOps`.
///
/// Layout (Claude Code 2.x):
/// - `<root>/<project-slug>/<session-id>/` — named after the session.
/// - `<root>/s/<id>/` — a scratchpad whose session can't be told from the name.
///
/// A folder counts as in use when `~/.claude/sessions/<pid>.json` names
/// its session and that pid is alive, when a running process names the
/// session id in its arguments (`claude --resume <id>` has no sessions
/// file), or when a running process works in the folder or names a path
/// inside it (servers a session started from its scratchpad). A
/// session creates its folder the moment it starts, so a folder born
/// within seconds of a running `claude` process belongs to that open
/// session even when nothing else names it (`s/<id>` scratchpads).
/// If the process list can't be read, nothing is suggested.
enum ClaudeSessionScanner {

    /// What a running process says about itself: arguments and working folder.
    struct ProcessInfo: Hashable {
        var pid: pid_t
        var arguments: String
        var cwd: String?
        /// When the process started.
        var startTime: Date? = nil
        /// A Claude Code process (`claude`, or node running its CLI).
        var isClaude: Bool = false
    }

    /// How close a folder's creation must be to a `claude` process's
    /// start for the folder to count as that session's.
    static let birthMatchWindow: TimeInterval = 10

    /// Folders smaller than this are left out: empty bookkeeping, not worth a row.
    static let minimumBytes: Int64 = 1_000_000

    static var defaultRoot: URL {
        URL(fileURLWithPath: "/private/tmp/claude-\(getuid())", isDirectory: true)
    }

    static var claudeHome: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude", isDirectory: true)
    }

    /// Session folders under `root`. `worktrees` are the git worktrees
    /// already found; the ones inside a session folder are folded into it
    /// and come back in `remainingWorktrees`, minus those.
    static func scan(
        root: URL = defaultRoot,
        claudeHome: URL = claudeHome,
        worktrees: [GitWorktreeEntry],
        isAlive: (pid_t) -> Bool = processIsAlive,
        processes: [ProcessInfo]? = nil,
        now: Date = Date()
    ) -> (sessions: [GitWorktreeEntry], remainingWorktrees: [GitWorktreeEntry]) {
        let live = liveSessions(in: claudeHome.appendingPathComponent("sessions"), isAlive: isAlive)
        let running = live.ids
        let snapshot = processes ?? runningProcesses()
        // Burrow itself is always running, so an empty snapshot means the
        // kernel wouldn't say: fail closed.
        let livenessUnknown = snapshot.isEmpty && processes == nil
        let processes = snapshot + live.cwds.map { ProcessInfo(pid: 0, arguments: "", cwd: $0) }
        let claudeStarts = processes.filter(\.isClaude).compactMap(\.startTime)
        var sessions: [GitWorktreeEntry] = []
        var folded: Set<URL> = []

        for (folder, sessionID, slug) in sessionFolders(in: root) {
            let size = SafeFileOps.size(folder)
            guard size >= minimumBytes else { continue }

            let inside = worktrees.filter { GitWorktreeScanner.isInside($0.url, folder) }
            folded.formUnion(inside.map(\.url))

            let transcript = slug.flatMap { slug in
                sessionID.map {
                    claudeHome.appendingPathComponent("projects/\(slug)/\($0).jsonl")
                }
            }
            let project = transcript.flatMap(projectFolder(fromTranscript:))
            let lastActivity = max(
                newestMtime(under: folder, depth: 3),
                transcript.map { GitWorktreeScanner.newestMtime(of: [$0]) } ?? .distantPast
            )

            sessions.append(GitWorktreeEntry(
                url: folder,
                repoURL: project ?? slug.map(decodeProjectSlug) ?? URL(fileURLWithPath: "/unknown project"),
                branch: nil,
                totalBytes: size,
                lastActivity: lastActivity,
                isLocked: false,
                status: GitWorktreeEntry.Status(),
                kind: .claudeSession,
                sessionID: sessionID,
                isSessionRunning: (sessionID.map(running.contains) ?? false)
                    || processes.contains { process in
                        sessionID.map { process.arguments.contains($0) } == true
                    }
                    || bornWithSession(folder, claudeStarts: claudeStarts),
                isUsedByProcess: processes.contains { uses($0, folder) },
                nestedWorktrees: inside.count,
                nestedWorktreesAtRisk: inside.filter { !$0.isSuggested(now: now) }.count,
                isLivenessUnknown: livenessUnknown
            ))
        }
        return (sessions, worktrees.filter { !folded.contains($0.url) })
    }

    /// `(folder, session id if known, project slug if known)` for each
    /// session folder under `root`.
    static func sessionFolders(in root: URL) -> [(URL, String?, String?)] {
        var out: [(URL, String?, String?)] = []
        for top in subfolders(of: root) {
            let name = top.lastPathComponent
            if name == "s" {
                out += subfolders(of: top).map { ($0, nil, nil) }
            } else if name.hasPrefix("-") {
                // Project slugs are the project path with `/` turned into `-`.
                out += subfolders(of: top)
                    .filter { UUID(uuidString: $0.lastPathComponent) != nil }
                    .map { ($0, $0.lastPathComponent, name) }
            }
        }
        return out
    }

    /// Session ids of open sessions: `<pid>.json` files whose pid runs.
    static func runningSessionIDs(in dir: URL, isAlive: (pid_t) -> Bool) -> Set<String> {
        liveSessions(in: dir, isAlive: isAlive).ids
    }

    /// The folder was created within `birthMatchWindow` of a running
    /// `claude` process's start: it is that open session's.
    static func bornWithSession(_ folder: URL, claudeStarts: [Date]) -> Bool {
        guard let born = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate else { return false }
        return claudeStarts.contains { abs($0.timeIntervalSince(born)) <= birthMatchWindow }
    }

    /// Open sessions from `<pid>.json` files whose pid runs: their ids, and
    /// the folders they work in (`"cwd"`).
    static func liveSessions(in dir: URL, isAlive: (pid_t) -> Bool) -> (ids: Set<String>, cwds: [String]) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: []
        )) ?? []
        var ids: Set<String> = []
        var cwds: [String] = []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["sessionId"] as? String else { continue }
            let pid = (obj["pid"] as? Int).map { pid_t($0) }
                ?? pid_t(file.deletingPathExtension().lastPathComponent)
            guard let pid, isAlive(pid) else { continue }
            ids.insert(id)
            if let cwd = obj["cwd"] as? String, cwd.hasPrefix("/") { cwds.append(cwd) }
        }
        return (ids, cwds)
    }

    /// Folders among `entries` that a running process uses right now, or
    /// whose session is open. `nil` when the process list can't be read.
    /// Checked again just before trashing: a scan can be hours old.
    static func foldersInUse(
        _ entries: [GitWorktreeEntry],
        claudeHome: URL = claudeHome,
        processes: [ProcessInfo]? = nil
    ) -> Set<URL>? {
        let snapshot = processes ?? runningProcesses()
        if snapshot.isEmpty && processes == nil { return nil }
        let live = liveSessions(in: claudeHome.appendingPathComponent("sessions"), isAlive: processIsAlive)
        let all = snapshot + live.cwds.map { ProcessInfo(pid: 0, arguments: "", cwd: $0) }
        let claudeStarts = all.filter(\.isClaude).compactMap(\.startTime)
        var busy: Set<URL> = []
        for entry in entries {
            let byProcess = all.contains { uses($0, entry.url) }
            var bySession = false
            if entry.kind == .claudeSession {
                bySession = (entry.sessionID.map { id in
                    live.ids.contains(id) || all.contains { $0.arguments.contains(id) }
                } ?? false) || bornWithSession(entry.url, claudeStarts: claudeStarts)
            }
            if byProcess || bySession { busy.insert(entry.url) }
        }
        return busy
    }

    /// The process works in `folder` or names a path inside it.
    static func uses(_ process: ProcessInfo, _ folder: URL) -> Bool {
        let paths = [folder.path, folder.resolvingSymlinksInPath().path, "/private" + folder.path]
        return paths.contains { path in
            if let cwd = process.cwd, cwd == path || cwd.hasPrefix(path + "/") { return true }
            return process.arguments.contains(path + "/") || process.arguments.hasSuffix(path)
                || process.arguments.contains(path + " ")
        }
    }

    /// Every process of this user that the kernel will describe: pid,
    /// arguments (from `KERN_PROCARGS2`) and working folder.
    static func runningProcesses() -> [ProcessInfo] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let got = pids.withUnsafeMutableBytes {
            proc_listallpids($0.baseAddress, Int32($0.count))
        }
        let me = getuid()
        return pids.prefix(Int(max(got, 0))).compactMap { pid in
            guard pid > 0 else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == me else { return nil }
            let args = arguments(of: pid) ?? ""
            let comm = withUnsafeBytes(of: &info.pbi_comm) { raw -> String in
                let bytes = raw.bindMemory(to: UInt8.self)
                return String(decoding: bytes[..<(bytes.firstIndex(of: 0) ?? bytes.count)], as: UTF8.self)
            }
            let start = Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec)
                + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
            return ProcessInfo(pid: pid, arguments: args, cwd: workingFolder(of: pid),
                               startTime: start, isClaude: isClaudeProcess(comm: comm, arguments: args))
        }
    }

    private static func arguments(of pid: pid_t) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        // argc, then the executable path, padding NULs, then argc arguments.
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var parts: [String] = []
        var i = MemoryLayout<Int32>.size
        while i < size, buffer[i] != 0 { i += 1 }   // executable path
        while i < size, buffer[i] == 0 { i += 1 }   // padding
        while i < size, parts.count < Int(argc) {
            let start = i
            while i < size, buffer[i] != 0 { i += 1 }
            parts.append(String(decoding: buffer[start..<i], as: UTF8.self))
            i += 1
        }
        return parts.joined(separator: " ")
    }

    private static func workingFolder(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let end = bytes.firstIndex(of: 0) ?? bytes.count
            let path = String(decoding: bytes[..<end], as: UTF8.self)
            return path.isEmpty ? nil : path
        }
    }

    /// `claude` itself, or a node running Claude Code's CLI.
    static func isClaudeProcess(comm: String, arguments: String) -> Bool {
        if comm == "claude" { return true }
        let first = arguments.split(separator: " ").first.map(String.init) ?? ""
        return (first as NSString).lastPathComponent == "claude"
            || arguments.contains("@anthropic-ai/claude-code/")
    }

    static func processIsAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// Best guess at the project folder behind a slug, where both `/` and
    /// `-` became `-`: walks the disk, preferring a folder that exists.
    /// `-Users-me-my-app` → `/Users/me/my-app` when that folder exists.
    static func decodeProjectSlug(_ slug: String) -> URL {
        let tokens = slug.split(separator: "-", omittingEmptySubsequences: false).dropFirst().map(String.init)
        var path = ""
        var pending = ""
        for token in tokens {
            if pending.isEmpty { pending = token; continue }
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path + "/" + pending, isDirectory: &isDir), isDir.boolValue {
                path += "/" + pending
                pending = token
            } else {
                pending += "-" + token
            }
        }
        return URL(fileURLWithPath: path + "/" + pending, isDirectory: true)
    }

    /// The `"cwd"` recorded near the start of a session transcript.
    static func projectFolder(fromTranscript url: URL) -> URL? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 256 * 1024),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
        for line in text.split(separator: "\n") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let cwd = obj["cwd"] as? String, cwd.hasPrefix("/") else { continue }
            return URL(fileURLWithPath: cwd, isDirectory: true)
        }
        return nil
    }

    /// Newest mtime of the folder and everything down to `depth` levels.
    /// Folder mtimes change when entries are added or removed, so a few
    /// levels catch a session still writing there without walking gigabytes.
    static func newestMtime(under folder: URL, depth: Int, budget: Int = 5_000) -> Date {
        var newest = GitWorktreeScanner.newestMtime(of: [folder])
        // Breadth first, so one huge subfolder can't use up the budget
        // before the shallow levels are seen.
        var queue: [(URL, Int)] = [(folder, 0)]
        var head = 0
        var visited = 0
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        while head < queue.count, visited < budget {
            let (dir, level) = queue[head]
            head += 1
            let kids = (try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: keys, options: []
            )) ?? []
            for kid in kids {
                visited += 1
                guard let v = try? kid.resourceValues(forKeys: Set(keys)) else { continue }
                if let m = v.contentModificationDate, m > newest { newest = m }
                if v.isDirectory == true, v.isSymbolicLink != true, level + 1 < depth {
                    queue.append((kid, level + 1))
                }
            }
        }
        return newest
    }

    private static func subfolders(of dir: URL) -> [URL] {
        let kids = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
        )) ?? []
        return kids.filter {
            let v = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return v?.isDirectory == true && v?.isSymbolicLink != true
        }.map { $0.resolvingSymlinksInPath() }
    }
}
