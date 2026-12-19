import Foundation
import os

private let logger = Logger(subsystem: "fun.burrow", category: "GitWorktreeScanner")

/// Finds linked git worktrees under the home folder. Read-only —
/// removal goes through `SafeFileOps`.
///
/// Discovery is repository-first: it walks `~/` for folders holding a
/// `.git` directory, then reads each repository's own bookkeeping in
/// `.git/worktrees/<name>/` (`gitdir`, `HEAD`, `locked`). That finds
/// worktrees wherever they live — inside hidden `.claude/worktrees`,
/// beside the repository, or anywhere else — without walking into them.
/// Worktrees whose folder is already gone are skipped.
///
/// Git itself is run (read-only, `GIT_OPTIONAL_LOCKS=0`) only to read
/// each worktree's status. Without a usable git the entry is still
/// listed, with an unknown status, and is never suggested.
actor GitWorktreeScanner {

    private let gitExecutable: URL?

    init(gitExecutable: URL? = GitWorktreeScanner.findGit()) {
        self.gitExecutable = gitExecutable
    }

    /// Real git binaries. `/usr/bin/git` is left out on purpose: without
    /// the Command Line Tools it is a stub that pops up an install dialog.
    static func findGit() -> URL? {
        let candidates = [
            "/opt/homebrew/bin/git",
            "/usr/local/bin/git",
            "/Library/Developer/CommandLineTools/usr/bin/git",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
        ]
        return candidates
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    // MARK: - Scan

    /// Worktrees under `~/` plus Claude Code's session temp folders
    /// (`ClaudeSessionScanner`). A worktree inside a session folder is
    /// folded into that folder's row instead of listed twice.
    ///
    /// Session folders are also searched for repositories (agents clone
    /// into their scratchpad): their worktrees are folded in like any
    /// other, and a clone with uncommitted or unpushed work keeps the
    /// session folder from being suggested. A worktree some running
    /// process works in is never suggested.
    func scanHomeDirectory(maxDepth: Int = 8) async -> [GitWorktreeEntry] {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        var worktrees = scan(roots: [home], maxDepth: maxDepth)

        let sessionFolders = ClaudeSessionScanner.sessionFolders(in: ClaudeSessionScanner.defaultRoot).map(\.0)
        var clonesAtRisk: [URL: Int] = [:]
        var seen = Set(worktrees.map { $0.url.resolvingSymlinksInPath().path })
        for folder in sessionFolders {
            for entry in scan(roots: [folder], maxDepth: 4)
            where seen.insert(entry.url.resolvingSymlinksInPath().path).inserted {
                worktrees.append(entry)
            }
            clonesAtRisk[folder] = findRepositories(roots: [folder], maxDepth: 4)
                .filter(cloneHoldsWork).count
        }

        let processes = ClaudeSessionScanner.runningProcesses()
        let livenessUnknown = processes.isEmpty
        let sessionCwds = ClaudeSessionScanner.liveSessions(
            in: ClaudeSessionScanner.claudeHome.appendingPathComponent("sessions"),
            isAlive: ClaudeSessionScanner.processIsAlive
        ).cwds.map { ClaudeSessionScanner.ProcessInfo(pid: 0, arguments: "", cwd: $0) }
        for i in worktrees.indices {
            worktrees[i].isUsedByProcess = (processes + sessionCwds).contains {
                ClaudeSessionScanner.uses($0, worktrees[i].url)
            }
            worktrees[i].isLivenessUnknown = livenessUnknown
        }

        var (sessions, rest) = ClaudeSessionScanner.scan(
            worktrees: worktrees, processes: livenessUnknown ? nil : processes
        )
        for i in sessions.indices {
            sessions[i].nestedWorktreesAtRisk += clonesAtRisk[sessions[i].url] ?? 0
        }
        return rest + sessions
    }

    /// A full clone (a `.git` directory) holds work nothing else has:
    /// uncommitted or untracked files, commits on any branch that no
    /// remote holds, or a stash. An unreadable status counts as holding work.
    func cloneHoldsWork(_ repo: URL) -> Bool {
        let head = (try? String(contentsOf: repo.appendingPathComponent(".git/HEAD"), encoding: .utf8)) ?? ""
        let status = readStatus(of: repo, detached: Self.parseBranch(fromHEAD: head) == nil)
        if status.changedFiles != 0 || status.unpushedCommits != 0 || status.orphanCommits != 0 { return true }
        guard let git = gitExecutable,
              let out = run(git, repo, ["rev-list", "--count", "--branches", "--not", "--remotes"]),
              Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) == 0 else { return true }
        // `stash list` exits 0 with no output when there is none.
        guard let stash = run(git, repo, ["stash", "list"]) else { return true }
        return !stash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Of `entries` (as suggested by an earlier scan), the ones that no
    /// longer look safe: new uncommitted edits or orphan commits, recent
    /// activity, or a clone inside a session folder that now holds work.
    /// Checked just before removal, since a scan can be hours old.
    func changedSinceScan(_ entries: [GitWorktreeEntry], now: Date = Date()) -> Set<URL> {
        var changed: Set<URL> = []
        for entry in entries {
            switch entry.kind {
            case .worktree:
                let head = (try? String(contentsOf: entry.url.appendingPathComponent(".git"), encoding: .utf8))
                    .flatMap { Self.parseGitfile($0, worktree: entry.url) }
                    .flatMap { try? String(contentsOf: $0.appendingPathComponent("HEAD"), encoding: .utf8) }
                let detached = head.map { Self.parseBranch(fromHEAD: $0) == nil } ?? (entry.branch == nil)
                let status = readStatus(of: entry.url, detached: detached)
                let active = max(Self.newestChildMtime(entry.url), status.lastCommitDate ?? .distantPast)
                if status.changedFiles != 0 || status.orphanCommits != 0
                    || now.timeIntervalSince(active) < GitWorktreeEntry.recentWindow {
                    changed.insert(entry.url)
                }
            case .claudeSession:
                let active = ClaudeSessionScanner.newestMtime(under: entry.url, depth: 3)
                if now.timeIntervalSince(active) < entry.activityWindow
                    || findRepositories(roots: [entry.url], maxDepth: 4).contains(where: cloneHoldsWork) {
                    changed.insert(entry.url)
                }
            }
        }
        return changed
    }

    /// `url` is `folder` itself or inside it.
    static func isInside(_ url: URL, _ folder: URL) -> Bool {
        let p = url.standardizedFileURL.path, f = folder.standardizedFileURL.path
        return p == f || p.hasPrefix(f.hasSuffix("/") ? f : f + "/")
    }

    func scan(roots: [URL], maxDepth: Int = 8) -> [GitWorktreeEntry] {
        var seen: Set<String> = []
        var found: [GitWorktreeEntry] = []
        for repo in findRepositories(roots: roots, maxDepth: maxDepth) {
            for entry in worktrees(ofRepository: repo) where seen.insert(entry.url.resolvingSymlinksInPath().path).inserted {
                found.append(entry)
            }
        }
        logger.info("scan complete: \(found.count, privacy: .public) worktrees")
        return found
    }

    /// Folders holding a `.git` *directory* (main working trees; linked
    /// worktrees and submodules have a `.git` file instead).
    private func findRepositories(roots: [URL], maxDepth: Int) -> [URL] {
        let fm = FileManager.default
        let library = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library", isDirectory: true).standardizedFileURL.path
        var repos: [URL] = []
        var stack: [(URL, Int)] = roots.map { ($0, 0) }

        while let (dir, depth) = stack.popLast() {
            let path = dir.standardizedFileURL.path
            if path == library || path.hasPrefix(library + "/") { continue }

            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir.appendingPathComponent(".git").path, isDirectory: &isDir),
               isDir.boolValue {
                repos.append(dir)
            }
            guard depth < maxDepth else { continue }

            guard let children = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }

            for child in children where child.lastPathComponent != "node_modules" {
                guard let v = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      v.isDirectory == true, v.isSymbolicLink != true else { continue }
                stack.append((child, depth + 1))
            }
        }
        return repos
    }

    private func worktrees(ofRepository repo: URL) -> [GitWorktreeEntry] {
        let fm = FileManager.default
        let adminRoot = repo.appendingPathComponent(".git/worktrees", isDirectory: true)
        let admins = (try? fm.contentsOfDirectory(
            at: adminRoot, includingPropertiesForKeys: nil, options: []
        )) ?? []

        var out: [GitWorktreeEntry] = []
        for admin in admins {
            guard let gitdir = try? String(contentsOf: admin.appendingPathComponent("gitdir"), encoding: .utf8),
                  let dotGit = Self.parseGitdir(gitdir, adminDir: admin) else { continue }
            let url = dotGit.deletingLastPathComponent().resolvingSymlinksInPath()

            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }

            // The folder must point back at this registration. Without that
            // check, git would report on whatever now sits at the path: the
            // main repository (no `.git` file: git walks up) or an unrelated
            // clone reusing the path.
            let linkState = Self.backLink(of: url, admin: admin)
            guard linkState != .notThisWorktree else { continue }

            let head = (try? String(contentsOf: admin.appendingPathComponent("HEAD"), encoding: .utf8)) ?? ""
            let branch = Self.parseBranch(fromHEAD: head)
            let isLocked = fm.fileExists(atPath: admin.appendingPathComponent("locked").path)
            let status = readStatus(of: url, detached: branch == nil)
            let lastActivity = max(
                status.lastCommitDate ?? .distantPast,
                Self.newestChildMtime(url),
                Self.newestMtime(of: ["HEAD", "index", "logs/HEAD"].map { admin.appendingPathComponent($0) })
            )
            let isLinkBroken = linkState == .repositoryMoved

            out.append(GitWorktreeEntry(
                url: url,
                repoURL: repo.standardizedFileURL,
                branch: branch,
                totalBytes: SafeFileOps.size(url),
                lastActivity: lastActivity,
                isLocked: isLocked,
                isLinkBroken: isLinkBroken,
                status: status
            ))
        }
        out += leftoverClaudeWorktrees(in: repo, known: Set(out.map(\.url.path)))
        return out
    }

    /// Folders in `<repo>/.claude/worktrees/` that git no longer lists as
    /// worktrees: left behind after `git worktree prune`/`remove`, a copy,
    /// or a session that never finished setting one up. Git can't say what
    /// they hold, so they are listed but never suggested.
    private func leftoverClaudeWorktrees(in repo: URL, known: Set<String>) -> [GitWorktreeEntry] {
        let fm = FileManager.default
        let root = repo.appendingPathComponent(".claude/worktrees", isDirectory: true)
        let kids = (try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
        )) ?? []

        var out: [GitWorktreeEntry] = []
        for kid in kids {
            let url = kid.resolvingSymlinksInPath()
            guard !known.contains(url.path),
                  let v = try? kid.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  v.isDirectory == true, v.isSymbolicLink != true else { continue }
            out.append(GitWorktreeEntry(
                url: url,
                repoURL: repo.standardizedFileURL,
                branch: nil,
                totalBytes: SafeFileOps.size(url),
                lastActivity: Self.newestChildMtime(url),
                isLocked: false,
                isRegistered: false,
                status: GitWorktreeEntry.Status()
            ))
        }
        return out
    }

    enum BackLink: Equatable {
        /// The folder's `.git` file names this registration.
        case ok
        /// It names the same registration at a path that no longer exists:
        /// the repository was moved after the worktree was made.
        case repositoryMoved
        /// No `.git` file, a `.git` directory, or a link to another
        /// registration: the path now holds something else.
        case notThisWorktree
    }

    static func backLink(of worktree: URL, admin: URL) -> BackLink {
        let dotGit = worktree.appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDir), !isDir.boolValue,
              let contents = try? String(contentsOf: dotGit, encoding: .utf8),
              let target = parseGitfile(contents, worktree: worktree) else { return .notThisWorktree }

        let resolvedTarget = target.resolvingSymlinksInPath().path
        if resolvedTarget == admin.resolvingSymlinksInPath().path { return .ok }
        if !FileManager.default.fileExists(atPath: target.path),
           target.lastPathComponent == admin.lastPathComponent,
           target.deletingLastPathComponent().lastPathComponent == "worktrees" {
            return .repositoryMoved
        }
        return .notThisWorktree
    }

    static func newestMtime(of urls: [URL]) -> Date {
        urls.compactMap {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }.max() ?? .distantPast
    }

    // MARK: - Parsing (static for tests)

    /// `.git/worktrees/<name>/gitdir` holds the path of the worktree's
    /// `.git` file — absolute, or relative to the admin folder when
    /// `worktree.useRelativePaths` is set.
    static func parseGitdir(_ contents: String, adminDir: URL) -> URL? {
        let line = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }
        if line.hasPrefix("/") { return URL(fileURLWithPath: line) }
        return adminDir.appendingPathComponent(line).standardizedFileURL
    }

    /// A worktree's `.git` file: `gitdir: <path>` naming its admin folder
    /// in the repository, absolute or relative to the worktree.
    static func parseGitfile(_ contents: String, worktree: URL) -> URL? {
        let line = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "gitdir: "
        guard line.hasPrefix(prefix) else { return nil }
        let path = String(line.dropFirst(prefix.count))
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return worktree.appendingPathComponent(path).standardizedFileURL
    }

    /// `ref: refs/heads/feat/x` → `feat/x`; a bare commit id → `nil`.
    static func parseBranch(fromHEAD contents: String) -> String? {
        let line = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "ref: refs/heads/"
        guard line.hasPrefix(prefix) else { return nil }
        return String(line.dropFirst(prefix.count))
    }

    /// Newest mtime among the folder's direct children (hidden included,
    /// minus the `.git` file) — a cheap "last edited" signal.
    static func newestChildMtime(_ url: URL) -> Date {
        let kids = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.contentModificationDateKey], options: []
        )) ?? []
        var newest = Date.distantPast
        for kid in kids where kid.lastPathComponent != ".git" {
            if let m = try? kid.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               m > newest {
                newest = m
            }
        }
        return newest
    }

    // MARK: - git

    private func readStatus(of worktree: URL, detached: Bool) -> GitWorktreeEntry.Status {
        var status = GitWorktreeEntry.Status()
        guard let git = gitExecutable else { return status }

        if let out = run(git, worktree, ["status", "--porcelain=v1", "--untracked-files=normal"]) {
            status.changedFiles = out.split(separator: "\n").count
        }
        if let out = run(git, worktree, ["rev-list", "--count", "HEAD", "--not", "--remotes"]) {
            status.unpushedCommits = Int(out.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if detached {
            if let out = run(git, worktree, ["rev-list", "--count", "HEAD", "--not", "--remotes", "--branches", "--tags"]) {
                status.orphanCommits = Int(out.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        } else {
            status.orphanCommits = 0
        }
        if let out = run(git, worktree, ["log", "-1", "--format=%ct"]),
           let seconds = TimeInterval(out.trimmingCharacters(in: .whitespacesAndNewlines)) {
            status.lastCommitDate = Date(timeIntervalSince1970: seconds)
        }
        return status
    }

    /// Runs `git -C <dir> args…`; stdout on exit 0, else nil. Killed
    /// after `timeout` seconds so one wedged repository can't stall the scan.
    private func run(_ git: URL, _ dir: URL, _ args: [String], timeout: TimeInterval = 20) -> String? {
        let process = Process()
        process.executableURL = git
        // fsmonitor off: its daemon would inherit our stdout pipe and keep
        // it open past git's exit, so reading to EOF could hang.
        process.arguments = ["-C", dir.path, "-c", "core.fsmonitor=false"] + args

        var env = ProcessInfo.processInfo.environment
        // A GIT_DIR (etc.) inherited from a terminal launch would override -C.
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"] {
            env.removeValue(forKey: key)
        }
        env["GIT_OPTIONAL_LOCKS"] = "0"     // status must not take index.lock
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        process.environment = env

        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice  // an unread pipe can fill and stall git
        do {
            try process.run()
        } catch {
            logger.error("failed to launch git: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        let watchdog = DispatchWorkItem { [weak process] in process?.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()

        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
