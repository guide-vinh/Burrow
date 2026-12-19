import XCTest
@testable import Burrow

final class ClaudeSessionScannerTests: XCTestCase {

    private var base: URL!
    private var root: URL!
    private var claudeHome: URL!

    private let ended = "11111111-1111-1111-1111-111111111111"
    private let open = "22222222-2222-2222-2222-222222222222"
    private let slug = "-Users-me-proj"
    private let old = Date().addingTimeInterval(-3 * 24 * 3600)

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeSessionScannerTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        root = base.appendingPathComponent("claude-501", isDirectory: true)
        claudeHome = base.appendingPathComponent("dot-claude", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: claudeHome.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: claudeHome.appendingPathComponent("projects/\(slug)"), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: - Helpers

    /// A folder holding one ~2 MB file, everything backdated unless `recent`.
    @discardableResult
    private func makeFolder(_ rel: String, recent: Bool = false) throws -> URL {
        let dir = root.appendingPathComponent(rel, isDirectory: true)
        let sub = dir.appendingPathComponent("scratchpad/build", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let file = sub.appendingPathComponent("blob.bin")
        try Data(count: 2_000_000).write(to: file)
        if !recent {
            for url in [file, sub, sub.deletingLastPathComponent(), dir] {
                try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            }
        }
        return dir.resolvingSymlinksInPath()
    }

    private func writeSession(pid: Int, id: String) throws {
        let json = #"{"pid":\#(pid),"sessionId":"\#(id)","cwd":"/Users/me/proj"}"#
        try json.write(to: claudeHome.appendingPathComponent("sessions/\(pid).json"), atomically: true, encoding: .utf8)
    }

    private func writeTranscript(id: String, cwd: String) throws {
        let url = claudeHome.appendingPathComponent("projects/\(slug)/\(id).jsonl")
        let lines = [#"{"type":"summary"}"#, #"{"type":"user","cwd":"\#(cwd)"}"#]
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
    }

    private func worktree(at url: URL, suggested: Bool) -> GitWorktreeEntry {
        GitWorktreeEntry(
            url: url, repoURL: URL(fileURLWithPath: "/repo"), branch: "b",
            totalBytes: 10, lastActivity: old, isLocked: false,
            status: .init(changedFiles: suggested ? 0 : 3, unpushedCommits: 0, orphanCommits: 0, lastCommitDate: old)
        )
    }

    private func scan(
        worktrees: [GitWorktreeEntry] = [],
        alive: Set<pid_t> = [],
        processes: [ClaudeSessionScanner.ProcessInfo] = []
    ) -> (sessions: [GitWorktreeEntry], remainingWorktrees: [GitWorktreeEntry]) {
        ClaudeSessionScanner.scan(
            root: root, claudeHome: claudeHome, worktrees: worktrees,
            isAlive: { alive.contains($0) }, processes: processes
        )
    }

    private func setMtime(_ url: URL, _ date: Date) throws {
        for path in [url.appendingPathComponent("scratchpad/build/blob.bin"),
                     url.appendingPathComponent("scratchpad/build"),
                     url.appendingPathComponent("scratchpad"), url] {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path.path)
        }
    }

    // MARK: - Tests

    func testEndedIdleSessionIsSuggestedAndNamesItsProject() throws {
        let dir = try makeFolder("\(slug)/\(ended)")
        try writeTranscript(id: ended, cwd: "/Users/me/proj")

        let s = try XCTUnwrap(scan().sessions.first)
        XCTAssertEqual(s.url, dir)
        XCTAssertEqual(s.kind, .claudeSession)
        XCTAssertEqual(s.sessionID, ended)
        XCTAssertEqual(s.repoName, "proj")
        XCTAssertTrue(s.isClaudeCode)
        XCTAssertGreaterThanOrEqual(s.totalBytes, 2_000_000)
        XCTAssertEqual(s.cautions(), [])
    }

    func testOpenSessionIsNotSuggestedEvenWhenIdle() throws {
        try makeFolder("\(slug)/\(open)")
        try writeSession(pid: 4242, id: open)

        let s = try XCTUnwrap(scan(alive: [4242]).sessions.first)
        XCTAssertTrue(s.isSessionRunning)
        XCTAssertEqual(s.cautions(), [.sessionRunning])

        // Same file, but the pid is gone: the session has ended.
        let after = try XCTUnwrap(scan(alive: []).sessions.first)
        XCTAssertFalse(after.isSessionRunning)
        XCTAssertEqual(after.cautions(), [])
    }

    func testRecentWriteDeepInsideKeepsItUnsuggested() throws {
        try makeFolder("\(slug)/\(ended)", recent: true)
        XCTAssertEqual(scan().sessions.first?.cautions(), [.recentlyActive])
    }

    func testFolderOfUnknownSessionWaitsAWeek() throws {
        let dir = try makeFolder("s/1234567890")          // 3 days idle
        var s = try XCTUnwrap(scan().sessions.first)
        XCTAssertNil(s.sessionID)
        XCTAssertEqual(s.name, "Scratchpad 1234567890")
        XCTAssertEqual(s.cautions(), [.recentlyActive])

        try setMtime(dir, Date().addingTimeInterval(-8 * 24 * 3600))
        s = try XCTUnwrap(scan().sessions.first)
        XCTAssertEqual(s.cautions(), [])
    }

    /// `claude --resume <id>` writes no sessions file: the id in a running
    /// process's arguments must be enough.
    func testSessionResumedWithoutSessionsFileCountsAsOpen() throws {
        try makeFolder("\(slug)/\(open)")
        let resumed = ClaudeSessionScanner.ProcessInfo(pid: 96027, arguments: "claude --resume \(open)", cwd: "/Users/me/proj")
        let s = try XCTUnwrap(scan(processes: [resumed]).sessions.first)
        XCTAssertEqual(s.cautions(), [.sessionRunning])
    }

    func testProgramRunningFromTheFolderKeepsItUnsuggested() throws {
        let dir = try makeFolder("s/555")
        try setMtime(dir, Date().addingTimeInterval(-30 * 24 * 3600))
        let byArgs = ClaudeSessionScanner.ProcessInfo(
            pid: 1, arguments: "python3 -I \(dir.path)/scratchpad/echo.py 8080", cwd: "/")
        let byCwd = ClaudeSessionScanner.ProcessInfo(
            pid: 2, arguments: "node server.js", cwd: dir.appendingPathComponent("scratchpad").path)
        let unrelated = ClaudeSessionScanner.ProcessInfo(
            pid: 3, arguments: "vim \(dir.path)-other/x", cwd: dir.path + "-other")

        XCTAssertEqual(scan(processes: [byArgs]).sessions.first?.cautions(), [.usedByProcess])
        XCTAssertEqual(scan(processes: [byCwd]).sessions.first?.cautions(), [.usedByProcess])
        XCTAssertEqual(scan(processes: [unrelated]).sessions.first?.cautions(), [])
    }

    func testProcessSnapshotSeesThisTestProcess() {
        let me = ClaudeSessionScanner.runningProcesses().first { $0.pid == getpid() }
        XCTAssertNotNil(me)
        XCTAssertEqual(me?.cwd.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath().path)
    }

    func testWorktreesInsideAreFoldedIntoTheSession() throws {
        let dir = try makeFolder("\(slug)/\(ended)")
        let insideRisky = worktree(at: dir.appendingPathComponent("scratchpad/wt-a"), suggested: false)
        let insideClean = worktree(at: dir.appendingPathComponent("scratchpad/wt-b"), suggested: true)
        let outside = worktree(at: URL(fileURLWithPath: "/elsewhere/wt"), suggested: true)

        let result = scan(worktrees: [insideRisky, insideClean, outside])
        let s = try XCTUnwrap(result.sessions.first)
        XCTAssertEqual(s.nestedWorktrees, 2)
        XCTAssertEqual(s.nestedWorktreesAtRisk, 1)
        XCTAssertEqual(s.cautions(), [.holdsWorktreeWork])
        XCTAssertEqual(result.remainingWorktrees.map(\.url), [outside.url])
    }

    func testSkipsTinyFoldersAndUnknownLayout() throws {
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("\(slug)/\(ended)/started"), withIntermediateDirectories: true)
        try makeFolder("bash-edit-diff/x")           // not a session folder
        try makeFolder("\(slug)/not-a-uuid")         // not named after a session
        XCTAssertEqual(scan().sessions.count, 0)
    }

    func testMissingRootFindsNothing() {
        let result = ClaudeSessionScanner.scan(
            root: base.appendingPathComponent("nope"), claudeHome: claudeHome, worktrees: [], isAlive: { _ in false })
        XCTAssertTrue(result.sessions.isEmpty)
    }

    func testDecodesProjectSlugAgainstTheDisk() throws {
        let project = base.appendingPathComponent("my-app/sub-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let slug = project.path.replacingOccurrences(of: "/", with: "-")
        XCTAssertEqual(ClaudeSessionScanner.decodeProjectSlug(slug).path, project.path)
        XCTAssertEqual(ClaudeSessionScanner.decodeProjectSlug("-nope-a-b").lastPathComponent, "nope-a-b")
    }

    func testRealProcessCheck() {
        XCTAssertTrue(ClaudeSessionScanner.processIsAlive(getpid()))
        XCTAssertFalse(ClaudeSessionScanner.processIsAlive(0))
    }

    // MARK: - Review fixes

    func testScratchpadBornWithARunningClaudeProcessCountsAsOpen() throws {
        // `s/<id>` names no session; the session made it when it started.
        let folder = try makeFolder("s/123456")
        let born = try XCTUnwrap(folder.resourceValues(forKeys: [.creationDateKey]).creationDate)
        let claude = ClaudeSessionScanner.ProcessInfo(
            pid: 7, arguments: "claude", cwd: "/Users/me/proj", startTime: born.addingTimeInterval(2), isClaude: true)
        let s = try XCTUnwrap(scan(processes: [claude]).sessions.first)
        XCTAssertTrue(s.isSessionRunning)
        XCTAssertFalse(s.isSuggested())

        let longAgo = ClaudeSessionScanner.ProcessInfo(
            pid: 7, arguments: "claude", cwd: nil, startTime: born.addingTimeInterval(-3600), isClaude: true)
        let notClaude = ClaudeSessionScanner.ProcessInfo(
            pid: 8, arguments: "vim", cwd: nil, startTime: born, isClaude: false)
        XCTAssertFalse(try XCTUnwrap(scan(processes: [longAgo, notClaude]).sessions.first).isSessionRunning)
    }

    func testLiveSessionWorkingInsideTheFolderKeepsItUnsuggested() throws {
        let folder = try makeFolder("\(slug)/\(ended)")
        try writeTranscript(id: ended, cwd: "/Users/me/proj")
        let json = #"{"pid":42,"sessionId":"33333333-3333-3333-3333-333333333333","cwd":"\#(folder.path)/scratchpad"}"#
        try json.write(to: claudeHome.appendingPathComponent("sessions/42.json"), atomically: true, encoding: .utf8)
        let s = try XCTUnwrap(scan(alive: [42]).sessions.first)
        XCTAssertEqual(s.cautions(), [.usedByProcess])
    }

    func testFoldersInUseRechecksProcessesAndSessions() throws {
        let busy = try makeFolder("s/111")
        let idle = try makeFolder("s/222")
        let entries = [busy, idle].map {
            GitWorktreeEntry(url: $0, repoURL: URL(fileURLWithPath: "/p"), branch: nil, totalBytes: 1,
                             lastActivity: old, isLocked: false, status: .init(), kind: .claudeSession)
        }
        let inside = ClaudeSessionScanner.ProcessInfo(pid: 9, arguments: "node server.js", cwd: busy.path + "/app")
        XCTAssertEqual(ClaudeSessionScanner.foldersInUse(entries, claudeHome: claudeHome, processes: [inside]), [busy])
        XCTAssertEqual(ClaudeSessionScanner.foldersInUse(entries, claudeHome: claudeHome, processes: []), [])
    }

    func testUnreadableProcessListIsNeverSuggested() {
        var e = GitWorktreeEntry(url: URL(fileURLWithPath: "/x"), repoURL: URL(fileURLWithPath: "/p"), branch: nil,
                                 totalBytes: 1, lastActivity: .distantPast, isLocked: false, status: .init(), kind: .claudeSession)
        XCTAssertTrue(e.isSuggested())
        e.isLivenessUnknown = true
        XCTAssertEqual(e.cautions(), [.statusUnknown])
    }

    func testRecognisesClaudeProcesses() {
        XCTAssertTrue(ClaudeSessionScanner.isClaudeProcess(comm: "claude", arguments: ""))
        XCTAssertTrue(ClaudeSessionScanner.isClaudeProcess(comm: "node", arguments: "/usr/local/bin/claude --resume x"))
        XCTAssertTrue(ClaudeSessionScanner.isClaudeProcess(
            comm: "node", arguments: "node /x/node_modules/@anthropic-ai/claude-code/cli.js"))
        XCTAssertFalse(ClaudeSessionScanner.isClaudeProcess(comm: "node", arguments: "node server.js"))
        XCTAssertFalse(ClaudeSessionScanner.isClaudeProcess(comm: "zsh", arguments: "zsh -c claude-ish"))
    }

    func testRecentWriteDeepUnderABigSiblingIsStillSeen() throws {
        // Breadth-first: every level-1 folder is read before any deeper
        // one, so a huge sibling can't use up the budget first.
        let folder = try makeFolder("s/999")
        let big = folder.appendingPathComponent("zzz-big", isDirectory: true)
        for i in 0..<60 {
            let d = big.appendingPathComponent("d\(i)", isDirectory: true)
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            for j in 0..<4 { try Data().write(to: d.appendingPathComponent("f\(j)")) }
        }
        try setMtimeTree(big, old)
        let fresh = folder.appendingPathComponent("aaa/new", isDirectory: true)
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        for url in [folder.appendingPathComponent("aaa"), folder] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        let newest = ClaudeSessionScanner.newestMtime(under: folder, depth: 3, budget: 200)
        XCTAssertGreaterThan(newest, Date().addingTimeInterval(-3600))
    }

    private func setMtimeTree(_ url: URL, _ date: Date) throws {
        let e = FileManager.default.enumerator(atPath: url.path)
        while let rel = e?.nextObject() as? String {
            try FileManager.default.setAttributes([.modificationDate: date],
                                                  ofItemAtPath: url.appendingPathComponent(rel).path)
        }
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }
}
