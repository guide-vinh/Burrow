import AppKit
import SwiftUI

/// Section card listing what Claude Code sessions and other agents leave
/// behind: linked git worktrees under `~/`, and Claude Code's per-session
/// temp folders in `/tmp/claude-<uid>`. Each row shows the repo or project,
/// size and why it may still matter; safe ones carry a SUGGESTED pill and
/// "Select suggested" ticks exactly those.
struct GitWorktreeSection: View {
    @ObservedObject var vm: CleanViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            header
            card
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: Spacing.md) {
            SectionLabel(text: "Claude Code & git worktrees")
            Spacer(minLength: Spacing.sm)
            if !vm.worktreeEntries.isEmpty {
                suggestButton
                sortMenu
            }
        }
    }

    private var suggestButton: some View {
        let suggested = vm.suggestedWorktrees
        let bytes = suggested.reduce(Int64(0)) { $0 + $1.totalBytes }
        return Button {
            vm.selectSuggestedWorktrees()
        } label: {
            Text("Select suggested (\(suggested.count) · \(bytes.formatted(.byteCount(style: .file))))")
                .font(.bodyS)
                .foregroundStyle(suggested.isEmpty ? Color.fgMuted : Color.accentPrimary)
        }
        .buttonStyle(.plain)
        .disabled(suggested.isEmpty)
        .tooltip("Ticks the worktrees with no uncommitted changes, no commits only they hold and no lock, and the Claude Code session folders whose session has ended. Nothing touched in the last day is ticked.")
    }

    private var sortMenu: some View {
        Menu {
            ForEach(CleanViewModel.WorktreeSort.allCases) { option in
                Button {
                    vm.worktreeSort = option
                } label: {
                    HStack {
                        Text(option.label)
                        if vm.worktreeSort == option {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Text("Sort: \(vm.worktreeSort.label)")
                .font(.bodyS)
                .foregroundStyle(Color.fgSecondary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    // MARK: - Card

    @ViewBuilder
    private var card: some View {
        if vm.isScanningWorktrees && vm.worktreeEntries.isEmpty {
            placeholder(icon: nil, text: "Looking for git worktrees and Claude Code session files…")
        } else if vm.worktreeEntries.isEmpty {
            placeholder(icon: "arrow.triangle.branch",
                        text: vm.hasScannedWorktrees
                            ? "No git worktrees or Claude Code session files found."
                            : "No git worktrees or Claude Code session files found yet. Click Scan above to look for them.")
        } else {
            let sorted = vm.sortedWorktrees
            VStack(spacing: 0) {
                ForEach(sorted) { entry in
                    GitWorktreeRow(
                        entry: entry,
                        isSelected: binding(for: entry.url),
                        onReveal: { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
                    )
                    if entry.url != sorted.last?.url {
                        Divider().background(Color.borderSubtle)
                    }
                }
                Divider().background(Color.borderSubtle)
                footnote
            }
            .cardStyle()
        }
    }

    private var footnote: some View {
        Text("Removing a worktree keeps its branch in the repository. Once you've emptied the Trash, run `git worktree prune` there to drop the stale entry. Session files are each Claude Code session's scratchpad in /tmp; macOS also clears them when it restarts.")
            .font(.captionS)
            .foregroundStyle(Color.fgMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Spacing.md)
            .padding(.vertical, Spacing.sm)
    }

    private func placeholder(icon: String?, text: String) -> some View {
        HStack(spacing: Spacing.sm) {
            if let icon {
                Image(systemName: icon).foregroundStyle(Color.fgMuted)
            } else {
                ProgressView().progressViewStyle(.circular).controlSize(.small)
            }
            Text(text)
                .font(.bodyS)
                .foregroundStyle(Color.fgSecondary)
            Spacer(minLength: 0)
        }
        .padding(Spacing.md)
        .cardStyle()
    }

    private func binding(for url: URL) -> Binding<Bool> {
        Binding(
            get: { vm.worktreeSelection.contains(url) },
            set: { isOn in
                if isOn { vm.worktreeSelection.insert(url) }
                else    { vm.worktreeSelection.remove(url) }
            }
        )
    }
}

// MARK: - Row

private struct GitWorktreeRow: View {
    let entry: GitWorktreeEntry
    @Binding var isSelected: Bool
    let onReveal: () -> Void

    var body: some View {
        let cautions = entry.cautions()
        HStack(alignment: .top, spacing: Spacing.md) {
            BurrowCheckbox(isOn: $isSelected)
                .padding(.top, 2)

            Image(systemName: entry.kind == .claudeSession ? "terminal" : "arrow.triangle.branch")
                .font(.system(size: 14))
                .foregroundStyle(Color.fgSecondary)
                .frame(width: 20, height: 20)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                // Line 1 — worktree name, badges, size, reveal
                HStack(spacing: Spacing.sm) {
                    Text(entry.name)
                        .font(.bodyM)
                        .foregroundStyle(Color.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if entry.isClaudeCode {
                        Pill(text: "CLAUDE CODE", bg: Color.accentSoft, fg: Color.accentPrimaryHover)
                    }
                    if cautions.isEmpty {
                        Pill(text: "SUGGESTED", bg: Color.Risk.lowBG, fg: Color.Risk.lowFG)
                    }
                    Spacer(minLength: Spacing.sm)
                    Text(entry.totalBytes, format: .byteCount(style: .file))
                        .font(.bodyS)
                        .foregroundStyle(Color.fgSecondary)
                        .monospacedDigit()
                    Button(action: onReveal) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .tooltip("Show in Finder")
                }

                // Line 2 — repository, branch, activity, git facts
                HStack(spacing: 6) {
                    if entry.kind == .claudeSession {
                        meta(entry.sessionID == nil ? "project unknown" : entry.repoName)
                        dot
                        meta(entry.isSessionRunning ? "session open" : "no open session found", fixed: true)
                        if entry.nestedWorktrees > 0 {
                            dot
                            meta("\(entry.nestedWorktrees) \(entry.nestedWorktrees == 1 ? "worktree" : "worktrees") inside", fixed: true)
                        }
                    } else {
                        meta(entry.repoName)
                        dot
                        meta(entry.isRegistered ? (entry.branch ?? "detached HEAD") : "no worktree")
                    }
                    dot
                    meta("active \(relative(entry.lastActivity))", fixed: true)
                    if let n = entry.status.unpushedCommits, n > 0 {
                        dot
                        meta("\(n) unpushed \(n == 1 ? "commit" : "commits")", fixed: true)
                    }
                }

                // Line 3 — why it isn't suggested
                if !cautions.isEmpty {
                    Text(cautions.map(describe).joined(separator: " · "))
                        .font(.captionS)
                        .foregroundStyle(Color.Risk.medFG)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .tooltip(entry.kind == .claudeSession
                ? "\(entry.url.path)\nClaude Code session temp folder" + (entry.sessionID == nil ? "" : "\nProject: \(entry.repoURL.path)")
                : "\(entry.url.path)\nRepository: \(entry.repoURL.path)")
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm)
    }

    private var dot: some View {
        Text("·").font(.captionS).foregroundStyle(Color.fgMuted)
    }

    /// Muted metadata text. `fixed` pieces (dates, counts) never truncate;
    /// the repository and branch names give way instead.
    @ViewBuilder
    private func meta(_ text: String, fixed: Bool = false) -> some View {
        let base = Text(text)
            .font(.captionS)
            .foregroundStyle(Color.fgMuted)
            .lineLimit(1)
        if fixed {
            base.fixedSize()
        } else {
            base.truncationMode(.middle)
        }
    }

    private func describe(_ caution: GitWorktreeEntry.Caution) -> String {
        switch caution {
        case .uncommittedChanges:
            let n = entry.status.changedFiles ?? 0
            return "\(n) uncommitted \(n == 1 ? "file" : "files")"
        case .orphanCommits:
            let n = entry.status.orphanCommits ?? 0
            return "\(n) \(n == 1 ? "commit" : "commits") on no branch"
        case .locked:          return "locked"
        case .recentlyActive:
            return entry.activityWindow > GitWorktreeEntry.recentWindow
                ? "used in the last week, and its session can't be told"
                : "used in the last day"
        case .unregistered:    return "left over: git no longer tracks this folder, check it before removing"
        case .brokenLink:      return "repository moved: run git worktree repair in the repository to check it"
        case .statusUnknown:   return "couldn't check git status or running programs"
        case .sessionRunning:  return "session still open"
        case .usedByProcess:   return "a running program uses this folder"
        case .holdsWorktreeWork:
            let n = entry.nestedWorktreesAtRisk
            return "\(n) \(n == 1 ? "worktree" : "worktrees") inside with work not saved elsewhere"
        }
    }

    private func relative(_ date: Date) -> String {
        guard date > .distantPast else { return "unknown" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: date, relativeTo: Date())
    }
}

/// Small uppercase capsule, same metrics as `RiskPill`.
private struct Pill: View {
    let text: String
    let bg: Color
    let fg: Color

    var body: some View {
        Text(text)
            .font(.pill)
            .tracking(0.5)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, 2)
            .background(bg)
            .foregroundStyle(fg)
            .clipShape(Capsule())
    }
}
