import Foundation

/// One linked git worktree found by `GitWorktreeScanner`: a checkout made
/// by `git worktree add`, which Claude Code and other agents create in
/// bulk (`<repo>/.claude/worktrees/<name>`). Pure data.
///
/// Trashing the folder never loses committed work on a branch: the branch
/// lives in the main repository, not in the worktree. What can be lost is
/// what `status` reports here — uncommitted edits, and commits on a
/// detached HEAD that no branch or remote holds.
struct GitWorktreeEntry: Hashable, Identifiable {

    /// What git says about the worktree. `nil` fields mean git couldn't be
    /// run or didn't answer — treated as "unknown", never as "clean".
    struct Status: Hashable {
        /// Modified, staged or untracked (not ignored) files.
        var changedFiles: Int?
        /// Commits on HEAD that no remote has. Informational: on a branch
        /// they stay in the main repository after the folder is trashed.
        var unpushedCommits: Int?
        /// Commits on HEAD that no branch and no remote holds. Only
        /// non-zero on a detached HEAD; these are lost once git collects them.
        var orphanCommits: Int?
        /// Committer date of HEAD.
        var lastCommitDate: Date?
    }

    /// Why a worktree is not suggested for removal. Empty → suggested.
    enum Caution: String, Hashable, CaseIterable {
        case uncommittedChanges
        case orphanCommits
        case locked
        case recentlyActive
        /// The worktree's `.git` file points at a repository folder that no
        /// longer exists (the repository was moved), so git can't read it.
        case brokenLink
        /// A folder in `.claude/worktrees/` that git doesn't list as a worktree.
        case unregistered
        case statusUnknown
        /// A Claude Code session folder whose session is still open.
        case sessionRunning
        /// A running process works in the folder or names a path in it.
        case usedByProcess
        /// A Claude Code session folder holding a git worktree that is not
        /// itself suggested (uncommitted edits, orphan commits, …).
        case holdsWorktreeWork
    }

    enum Kind: Hashable {
        /// A linked git worktree, or a leftover `.claude/worktrees` folder.
        case worktree
        /// A Claude Code session's temp folder,
        /// `/tmp/claude-<uid>/<project>/<session-id>` or `/tmp/claude-<uid>/s/<id>`,
        /// where sessions keep their scratchpad: clones, worktrees, build output.
        case claudeSession
    }

    /// The worktree's folder (the one holding its `.git` file).
    let url: URL
    /// The main repository's working folder (parent of its `.git` dir).
    let repoURL: URL
    /// Short branch name, or `nil` on a detached HEAD.
    let branch: String?
    /// Recursive allocated size of the worktree folder.
    let totalBytes: Int64
    /// Newest of HEAD's commit date and the folder's direct children's mtimes.
    let lastActivity: Date
    /// `git worktree lock` was used on it.
    let isLocked: Bool
    /// Its `.git` file names a repository folder that is gone.
    var isLinkBroken: Bool = false
    /// Listed in the repository's `.git/worktrees`. `false` for a leftover
    /// folder in `.claude/worktrees/` that git has forgotten.
    var isRegistered: Bool = true
    let status: Status
    var kind: Kind = .worktree
    /// `.claudeSession` only: the session id when the folder is named after it.
    var sessionID: String? = nil
    /// `.claudeSession` only: the session is still open.
    var isSessionRunning: Bool = false
    /// A running process works in the folder or names a path in it.
    var isUsedByProcess: Bool = false
    /// `.claudeSession` only: git worktrees and clones inside the folder,
    /// and how many of them are not suggested on their own (or, for a
    /// clone, hold uncommitted or unpushed work).
    var nestedWorktrees: Int = 0
    var nestedWorktreesAtRisk: Int = 0
    /// The running-process list couldn't be read, so whether the folder
    /// is in use is unknown. Never suggested.
    var isLivenessUnknown: Bool = false

    var id: URL { url }

    /// Display name: the worktree folder's name, or the session's for a
    /// session folder.
    var name: String {
        guard kind == .claudeSession else { return url.lastPathComponent }
        if let sessionID { return "Session \(sessionID.prefix(8))" }
        return "Scratchpad \(url.lastPathComponent)"
    }
    /// The repository, or for a session folder the project it ran in.
    var repoName: String { repoURL.lastPathComponent }

    /// Made by Claude Code: `<repo>/.claude/worktrees/<name>`, or a
    /// session's temp folder.
    var isClaudeCode: Bool {
        kind == .claudeSession
            || url.deletingLastPathComponent().path.hasSuffix("/.claude/worktrees")
    }

    /// Anything touched within this window is assumed to be in use by a
    /// running session and is not suggested.
    static let recentWindow: TimeInterval = 24 * 60 * 60
    /// For a session folder that can't be tied to a session (`s/<id>`):
    /// an open session may sit idle for days, so wait a week.
    static let unknownSessionWindow: TimeInterval = 7 * 24 * 60 * 60

    /// How long since the last activity this entry counts as in use.
    var activityWindow: TimeInterval {
        kind == .claudeSession && sessionID == nil ? Self.unknownSessionWindow : Self.recentWindow
    }

    func cautions(now: Date = Date()) -> [Caution] {
        var out: [Caution] = []
        if kind == .claudeSession {
            if isSessionRunning { out.append(.sessionRunning) }
            if isUsedByProcess { out.append(.usedByProcess) }
            if nestedWorktreesAtRisk > 0 { out.append(.holdsWorktreeWork) }
            if isLivenessUnknown { out.append(.statusUnknown) }
            if now.timeIntervalSince(lastActivity) < activityWindow { out.append(.recentlyActive) }
            return out
        }
        if !isRegistered {
            out.append(.unregistered)
        } else if isLinkBroken {
            out.append(.brokenLink)
        } else if status.changedFiles == nil || status.orphanCommits == nil || isLivenessUnknown {
            out.append(.statusUnknown)
        }
        if isUsedByProcess { out.append(.usedByProcess) }
        if let n = status.changedFiles, n > 0 { out.append(.uncommittedChanges) }
        if let n = status.orphanCommits, n > 0 { out.append(.orphanCommits) }
        if isLocked { out.append(.locked) }
        if now.timeIntervalSince(lastActivity) < Self.recentWindow { out.append(.recentlyActive) }
        return out
    }

    /// Safe to trash: nothing uncommitted, nothing only it holds, not
    /// locked, not touched in the last day, and git answered.
    func isSuggested(now: Date = Date()) -> Bool {
        cautions(now: now).isEmpty
    }
}
