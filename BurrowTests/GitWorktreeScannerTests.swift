import XCTest
@testable import Burrow

final class GitWorktreeScannerTests: XCTestCase {

    private var tmp: URL!
    private var git: URL!
    private let old = Date(timeIntervalSince1970: 1_700_000_000)  // Nov 2023

    override func setUpWithError() throws {
        try super.setUpWithError()
        guard let git = GitWorktreeScanner.findGit() else { throw XCTSkip("git not installed") }
        self.git = git
        tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("burrow-worktrees-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
        try super.tearDownWithError()
    }

    // MARK: - Parsing

    func testParseGitdirAbsoluteAndRelative() {
        let admin = URL(fileURLWithPath: "/r/.git/worktrees/wt")
        XCTAssertEqual(GitWorktreeScanner.parseGitdir("/x/wt/.git\n", adminDir: admin)?.path, "/x/wt/.git")
        XCTAssertEqual(GitWorktreeScanner.parseGitdir("../../../wt/.git", adminDir: admin)?.path, "/r/wt/.git")
        XCTAssertNil(GitWorktreeScanner.parseGitdir("  \n", adminDir: admin))
    }

    func testParseBranch() {
        XCTAssertEqual(GitWorktreeScanner.parseBranch(fromHEAD: "ref: refs/heads/feat/x\n"), "feat/x")
        XCTAssertNil(GitWorktreeScanner.parseBranch(fromHEAD: "3f2a1b0c9d8e7f6a5b4c3d2e1f0a9b8c7d6e5f4a\n"))
    }

    // MARK: - Suggestion rule

    func testSuggestionRule() {
        let now = Date()
        func entry(_ status: GitWorktreeEntry.Status, locked: Bool = false,
                   activity: Date = Date(timeIntervalSince1970: 0), path: String = "/r/wt") -> GitWorktreeEntry {
            GitWorktreeEntry(url: URL(fileURLWithPath: path), repoURL: URL(fileURLWithPath: "/r"),
                             branch: "b", totalBytes: 1, lastActivity: activity, isLocked: locked, status: status)
        }
        let clean = GitWorktreeEntry.Status(changedFiles: 0, unpushedCommits: 3, orphanCommits: 0, lastCommitDate: nil)
        XCTAssertTrue(entry(clean).isSuggested(now: now), "unpushed commits on a branch stay in the repo")
        XCTAssertFalse(entry(clean, locked: true).isSuggested(now: now))
        XCTAssertFalse(entry(clean, activity: now.addingTimeInterval(-3600)).isSuggested(now: now))

        var dirty = clean; dirty.changedFiles = 2
        XCTAssertEqual(entry(dirty).cautions(now: now), [.uncommittedChanges])
        var orphan = clean; orphan.orphanCommits = 1
        XCTAssertEqual(entry(orphan).cautions(now: now), [.orphanCommits])
        XCTAssertEqual(entry(GitWorktreeEntry.Status()).cautions(now: now), [.statusUnknown])

        XCTAssertTrue(entry(clean, path: "/r/.claude/worktrees/agent-1").isClaudeCode)
        XCTAssertFalse(entry(clean, path: "/r-wt").isClaudeCode)
    }

    // MARK: - Scan against a real repository

    func testScanFindsWorktreesAndReadsTheirState() async throws {
        let repo = tmp.appendingPathComponent("projects/app")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try sh(repo, "init", "-q", "-b", "main")
        try write("hello", to: repo.appendingPathComponent("README"))
        try sh(repo, "add", ".")
        try sh(repo, "commit", "-q", "-m", "init")

        let claude = repo.appendingPathComponent(".claude/worktrees")
        try sh(repo, "worktree", "add", "-q", "-b", "clean", claude.appendingPathComponent("clean").path)
        try sh(repo, "worktree", "add", "-q", "-b", "dirty", claude.appendingPathComponent("dirty").path)
        try sh(repo, "worktree", "add", "-q", "--detach", tmp.appendingPathComponent("app-detached").path)
        try sh(repo, "worktree", "add", "-q", "-b", "locked", tmp.appendingPathComponent("app-locked").path)
        try sh(repo, "worktree", "lock", tmp.appendingPathComponent("app-locked").path)
        try sh(repo, "worktree", "add", "-q", "-b", "gone", tmp.appendingPathComponent("app-gone").path)
        try FileManager.default.removeItem(at: tmp.appendingPathComponent("app-gone"))

        try write("edit", to: claude.appendingPathComponent("dirty/new.txt"))
        let leftover = claude.appendingPathComponent("leftover")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try write("stale", to: leftover.appendingPathComponent("file"))
        try backdate(leftover)
        let detached = tmp.appendingPathComponent("app-detached")
        try write("x", to: detached.appendingPathComponent("x"))
        try sh(detached, "add", ".")
        try sh(detached, "commit", "-q", "-m", "orphan")

        for name in ["projects/app/.claude/worktrees/clean", "projects/app/.claude/worktrees/dirty",
                     "app-detached", "app-locked"] {
            try backdate(tmp.appendingPathComponent(name))
        }

        // Registered, but its folder lost the `.git` file: git would walk up
        // and report the main repository. Must show as a leftover, not as
        // a worktree with the main repository's status.
        try sh(repo, "worktree", "add", "-q", "-b", "nolink", claude.appendingPathComponent("nolink").path)
        try FileManager.default.removeItem(at: claude.appendingPathComponent("nolink/.git"))
        try backdate(claude.appendingPathComponent("nolink"))
        // Registered, but the path now holds an unrelated clean repository.
        let reused = tmp.appendingPathComponent("app-reused")
        try sh(repo, "worktree", "add", "-q", "-b", "reused", reused.path)
        try FileManager.default.removeItem(at: reused)
        try FileManager.default.createDirectory(at: reused, withIntermediateDirectories: true)
        try sh(reused, "init", "-q", "-b", "main")
        try write("precious", to: reused.appendingPathComponent("p"))
        try sh(reused, "add", ".")
        try sh(reused, "commit", "-q", "-m", "other")
        try backdate(reused)

        let entries = await GitWorktreeScanner(gitExecutable: git).scan(roots: [tmp])
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })

        XCTAssertEqual(Set(byName.keys), ["clean", "dirty", "app-detached", "app-locked", "leftover", "nolink"],
                       "skipped: a folder that is gone, and a reused path holding another repository")
        XCTAssertEqual(byName["nolink"]?.isRegistered, false)
        XCTAssertEqual(byName["nolink"]?.cautions(), [.unregistered])

        let clean = try XCTUnwrap(byName["clean"])
        XCTAssertEqual(clean.repoURL.path, repo.path)
        XCTAssertEqual(clean.branch, "clean")
        XCTAssertTrue(clean.isClaudeCode)
        XCTAssertGreaterThan(clean.totalBytes, 0)
        XCTAssertEqual(clean.cautions(), [], "clean, old, unlocked worktree is suggested")

        XCTAssertEqual(byName["dirty"]?.status.changedFiles, 1)
        XCTAssertEqual(byName["dirty"]?.cautions(), [.uncommittedChanges])

        let det = try XCTUnwrap(byName["app-detached"])
        XCTAssertNil(det.branch)
        XCTAssertFalse(det.isClaudeCode)
        XCTAssertEqual(det.status.orphanCommits, 1)
        XCTAssertTrue(det.cautions().contains(.orphanCommits))
        try sh(detached, "tag", "keep")
        let retagged = await GitWorktreeScanner(gitExecutable: git).scan(roots: [tmp])
        XCTAssertEqual(retagged.first { $0.name == "app-detached" }?.status.orphanCommits, 0,
                       "a tag keeps the commit, so it isn't orphaned")

        XCTAssertEqual(byName["app-locked"]?.cautions(), [.locked])

        let left = try XCTUnwrap(byName["leftover"])
        XCTAssertFalse(left.isRegistered)
        XCTAssertTrue(left.isClaudeCode)
        XCTAssertEqual(left.repoURL.path, repo.path)
        XCTAssertEqual(left.cautions(), [.unregistered], "leftover folders are listed, never suggested")
    }

    func testScanWithoutGitListsButNeverSuggests() async throws {
        let repo = tmp.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try sh(repo, "init", "-q", "-b", "main")
        try write("hello", to: repo.appendingPathComponent("README"))
        try sh(repo, "add", ".")
        try sh(repo, "commit", "-q", "-m", "init")
        try sh(repo, "worktree", "add", "-q", "-b", "wt", tmp.appendingPathComponent("wt").path)
        try backdate(tmp.appendingPathComponent("wt"))

        let entries = await GitWorktreeScanner(gitExecutable: nil).scan(roots: [tmp])
        XCTAssertEqual(entries.map(\.name), ["wt"])
        XCTAssertEqual(entries.first?.branch, "wt", "branch comes from the repository's files, not git")
        XCTAssertEqual(entries.first?.cautions(), [.statusUnknown])
    }

    func testMovedRepositoryMarksWorktreeBrokenNotUnknown() async throws {
        let repo = tmp.appendingPathComponent("old/app")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try sh(repo, "init", "-q", "-b", "main")
        try write("hello", to: repo.appendingPathComponent("README"))
        try sh(repo, "add", ".")
        try sh(repo, "commit", "-q", "-m", "init")
        try sh(repo, "worktree", "add", "-q", "-b", "wt", tmp.appendingPathComponent("wt").path)
        try backdate(tmp.appendingPathComponent("wt"))
        try FileManager.default.moveItem(at: tmp.appendingPathComponent("old"), to: tmp.appendingPathComponent("new"))

        let entries = await GitWorktreeScanner(gitExecutable: git).scan(roots: [tmp])
        let wt = try XCTUnwrap(entries.first { $0.name == "wt" })
        XCTAssertTrue(wt.isLinkBroken)
        XCTAssertEqual(wt.cautions(), [.brokenLink])
        XCTAssertFalse(wt.isSuggested())
    }

    // MARK: - Clones inside session folders

    func testCloneHoldsWorkWhenDirtyOrUnpushed() async throws {
        let origin = tmp.appendingPathComponent("origin")
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        try sh(origin, "init", "-q", "-b", "main")
        try write("x", to: origin.appendingPathComponent("a.txt"))
        try sh(origin, "add", "a.txt")
        try sh(origin, "commit", "-q", "-m", "init")
        try sh(tmp, "clone", "-q", origin.path, "clone")
        let clone = tmp.appendingPathComponent("clone")
        let scanner = GitWorktreeScanner(gitExecutable: git)

        let clean = await scanner.cloneHoldsWork(clone)
        XCTAssertFalse(clean, "a clean clone whose HEAD is on the remote holds nothing")

        try write("y", to: clone.appendingPathComponent("b.txt"))
        let untracked = await scanner.cloneHoldsWork(clone)
        XCTAssertTrue(untracked, "untracked file")

        try sh(clone, "add", "b.txt")
        try sh(clone, "commit", "-q", "-m", "local")
        let unpushed = await scanner.cloneHoldsWork(clone)
        XCTAssertTrue(unpushed, "a commit no remote has")

        // Back on a pushed main, but a local branch has a commit no remote has.
        try sh(clone, "reset", "-q", "--hard", "origin/main")
        let reset = await scanner.cloneHoldsWork(clone)
        XCTAssertFalse(reset, "local commit dropped: nothing left that the remote lacks")
        try sh(clone, "checkout", "-q", "-b", "side")
        try write("z", to: clone.appendingPathComponent("c.txt"))
        try sh(clone, "add", "c.txt")
        try sh(clone, "commit", "-q", "-m", "side work")
        try sh(clone, "checkout", "-q", "main")
        let otherBranch = await scanner.cloneHoldsWork(clone)
        XCTAssertTrue(otherBranch, "unpushed commit on a branch that isn't checked out")

        try sh(clone, "branch", "-q", "-D", "side")
        let clean2 = await scanner.cloneHoldsWork(clone)
        XCTAssertFalse(clean2)
        try write("x2", to: clone.appendingPathComponent("a.txt"))
        try sh(clone, "stash", "-q")
        let stashed = await scanner.cloneHoldsWork(clone)
        XCTAssertTrue(stashed, "a stash")

        let noGit = await GitWorktreeScanner(gitExecutable: nil).cloneHoldsWork(origin)
        XCTAssertTrue(noGit, "unknown status counts as holding work")
    }

    func testChangedSinceScanCatchesNewEditsInASuggestedWorktree() async throws {
        let repo = tmp.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try sh(repo, "init", "-q", "-b", "main")
        try write("x", to: repo.appendingPathComponent("a.txt"))
        try sh(repo, "add", "a.txt")
        try sh(repo, "commit", "-q", "-m", "init")
        let wt = tmp.appendingPathComponent("wt")
        try sh(repo, "worktree", "add", "-q", "-b", "feature", wt.path)
        try backdate(wt)

        let scanner = GitWorktreeScanner(gitExecutable: git)
        let found = await scanner.scan(roots: [tmp])
        let entry = try XCTUnwrap(found.first { $0.url.lastPathComponent == "wt" })
        XCTAssertTrue(entry.isSuggested(), "\(entry.cautions())")
        let before = await scanner.changedSinceScan([entry])
        XCTAssertEqual(before, [])

        try write("new work", to: wt.appendingPathComponent("b.txt"))
        let after = await scanner.changedSinceScan([entry])
        XCTAssertEqual(after, [entry.url])
    }

    // MARK: - Helpers

    private func sh(_ dir: URL, _ args: String...) throws {
        let p = Process()
        p.executableURL = git
        p.arguments = ["-C", dir.path, "-c", "user.name=t", "-c", "user.email=t@example.com",
                       "-c", "commit.gpgsign=false"] + args
        var env = ProcessInfo.processInfo.environment
        env["GIT_COMMITTER_DATE"] = "2023-11-14T12:00:00Z"
        env["GIT_AUTHOR_DATE"] = "2023-11-14T12:00:00Z"
        p.environment = env
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            throw NSError(domain: "git", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "git \(args.joined(separator: " ")) failed"])
        }
    }

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    /// Sets every direct child's mtime into the past so the worktree
    /// doesn't count as recently active — and, for a linked worktree, its
    /// registration's `HEAD` / `index` / `logs/HEAD` in the repository too.
    private func backdate(_ dir: URL) throws {
        let fm = FileManager.default
        for kid in try fm.contentsOfDirectory(atPath: dir.path) {
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: dir.appendingPathComponent(kid).path)
        }
        guard let link = try? String(contentsOf: dir.appendingPathComponent(".git"), encoding: .utf8),
              link.hasPrefix("gitdir: ") else { return }
        let admin = URL(fileURLWithPath: link.dropFirst("gitdir: ".count).trimmingCharacters(in: .whitespacesAndNewlines))
        for file in ["HEAD", "index", "logs/HEAD"] {
            let path = admin.appendingPathComponent(file).path
            if fm.fileExists(atPath: path) { try fm.setAttributes([.modificationDate: old], ofItemAtPath: path) }
        }
    }
}
