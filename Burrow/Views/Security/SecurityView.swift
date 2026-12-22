import SwiftUI

/// Security tab: what starts on its own, and which processes are using
/// the network right now. Heuristic flags, not an antivirus verdict.
struct SecurityView: View {

    @ObservedObject var vm: SecurityViewModel
    @State private var pendingTrash: PersistenceItem?

    var body: some View {
        Group {
            if vm.hasResults {
                scannedState
            } else if vm.isScanning {
                scanningState
            } else {
                EmptyState(
                    icon: "shield.lefthalf.filled",
                    title: "Check for hidden startup scripts",
                    subtitle: "Lists what starts on its own (launch agents, daemons, cron, shell startup files, hosts file) and which programs are using the network right now, and flags anything that looks like malware.",
                    action: ("Scan", { Task { await vm.scan() } })
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.surfacePrimary)
            }
        }
        .alert(
            "Move \(pendingTrash?.sourceURL?.lastPathComponent ?? "") to the Trash?",
            isPresented: Binding(get: { pendingTrash != nil }, set: { if !$0 { pendingTrash = nil } }),
            presenting: pendingTrash
        ) { item in
            Button("Move to Trash", role: .destructive) { Task { await vm.trash(item) } }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            Text("\(item.title) will no longer start at login. Items in /Library need your admin password. You can put the file back from the Trash.")
        }
    }

    // MARK: - States

    private var scanningState: some View {
        VStack(spacing: Spacing.lg) {
            ProgressView()
            Text("Checking startup items and network activity…")
                .font(.bodyS).foregroundStyle(Color.fgSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.surfacePrimary)
    }

    private var scannedState: some View {
        VStack(alignment: .leading, spacing: Spacing.lg) {
            header
            if let error = vm.lastError { banner(error, color: Color.Risk.highFG, bg: Color.Risk.highBG) { vm.lastError = nil } }
            if let notice = vm.notice { banner(notice, color: Color.Risk.lowFG, bg: Color.Risk.lowBG) { vm.notice = nil } }
            filterBar
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.xl) {
                    section(
                        "Starts on its own",
                        empty: vm.filter == .ignored ? "No startup item is marked as normal." : "Nothing here matches this filter.",
                        count: vm.filteredPersistence.count
                    ) {
                        ForEach(vm.filteredPersistence) { item in
                            PersistenceRow(
                                item: item, isIgnored: vm.isIgnored(item),
                                onReveal: vm.reveal, onTrash: { pendingTrash = item },
                                onToggleIgnore: { vm.setIgnored(item, !vm.isIgnored(item)) }
                            )
                            if item.id != vm.filteredPersistence.last?.id { Divider().background(Color.borderSubtle) }
                        }
                    }
                    section(
                        "Using the network now",
                        empty: vm.filter == .ignored
                            ? "No program is marked as normal."
                            : "No program matches this filter. Loopback traffic is left out.",
                        count: vm.filteredNetwork.count
                    ) {
                        ForEach(vm.filteredNetwork) { process in
                            NetworkRow(
                                process: process, isIgnored: vm.isIgnored(process), onReveal: vm.reveal,
                                onToggleIgnore: { vm.setIgnored(process, !vm.isIgnored(process)) }
                            )
                            if process.id != vm.filteredNetwork.last?.id { Divider().background(Color.borderSubtle) }
                        }
                    }
                    Text("These are pattern checks, not an antivirus: a flag means \"look at this\", not \"this is malware\". Burrow sends nothing over the network for this check.")
                        .font(.captionS)
                        .foregroundStyle(Color.fgMuted)
                }
                .padding(.bottom, Spacing.lg)
            }
        }
        .padding(.horizontal, Spacing.xxl + Spacing.sm)
        .padding(.vertical, Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.surfacePrimary)
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                Text("Security")
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.fgPrimary)
                Text(summary)
                    .font(.bodyM)
                    .foregroundStyle(vm.suspiciousCount > 0 ? Color.destructive : Color.fgSecondary)
            }
            Spacer(minLength: Spacing.sm)
            if vm.isScanning {
                ProgressView().controlSize(.small).padding(.trailing, Spacing.xs)
            }
            OutlineButton("Rescan") { Task { await vm.scan() } }
        }
    }

    private var summary: String {
        var checked = "\(vm.persistence.count) startup items and \(vm.network.count) networked programs checked"
        let ignored = vm.count(for: .ignored)
        if ignored > 0 { checked += " · \(ignored) marked as normal" }
        switch (vm.suspiciousCount, vm.reviewCount) {
        case (0, 0): return "Nothing flagged · \(checked)"
        case (0, let r): return "\(r) to review · \(checked)"
        case (let s, let r): return "\(s) suspicious, \(r) to review · \(checked)"
        }
    }

    private var filterBar: some View {
        HStack(spacing: Spacing.sm) {
            ForEach(SecurityViewModel.Filter.allCases) { f in
                let selected = vm.filter == f
                Button { vm.filter = f } label: {
                    HStack(spacing: Spacing.xs + 2) {
                        Text(f.label).font(.captionM.weight(.medium))
                        Text("\(vm.count(for: f))")
                            .font(.captionS)
                            .foregroundStyle(selected ? Color.accentPrimary : Color.fgMuted)
                    }
                    .foregroundStyle(selected ? Color.accentPrimary : Color.fgSecondary)
                    .padding(.horizontal, Spacing.md - 2)
                    .padding(.vertical, Spacing.sm - 2)
                    .background(Capsule().fill(selected ? Color.accentSoft : Color.surfaceSecondary))
                    .overlay(Capsule().stroke(Color.borderSubtle, lineWidth: selected ? 0 : 1))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func section<Content: View>(
        _ title: String, empty: String, count: Int, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            SectionLabel(text: title)
            if count == 0 {
                Text(empty)
                    .font(.bodyS)
                    .foregroundStyle(Color.fgSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Spacing.md)
                    .cardStyle()
            } else {
                VStack(spacing: 0) { content() }.cardStyle()
            }
        }
    }

    private func banner(_ text: String, color: Color, bg: Color, dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: Spacing.sm) {
            Text(text).font(.bodyS).foregroundStyle(color).lineLimit(3)
            Spacer(minLength: 0)
            Button(action: dismiss) { Image(systemName: "xmark").foregroundStyle(color) }
                .buttonStyle(.plain)
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm)
        .background(RoundedRectangle(cornerRadius: 8).fill(bg))
    }
}

// MARK: - Rows

private struct PersistenceRow: View {
    let item: PersistenceItem
    let isIgnored: Bool
    let onReveal: (URL) -> Void
    let onTrash: () -> Void
    let onToggleIgnore: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.md) {
            Image(systemName: icon)
                .font(.system(size: 14))
                .foregroundStyle(Color.fgSecondary)
                .frame(width: 20, height: 20)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Spacing.sm) {
                    Text(item.title)
                        .font(.bodyM).foregroundStyle(Color.fgPrimary)
                        .lineLimit(1).truncationMode(.middle)
                    SeverityPill(severity: item.severity, isIgnored: isIgnored)
                    Spacer(minLength: Spacing.sm)
                    IgnoreButton(isIgnored: isIgnored, action: onToggleIgnore)
                    if let url = item.sourceURL {
                        IconButton(symbol: "info.circle", tip: "Show in Finder") { onReveal(url) }
                    }
                    if item.canTrash {
                        IconButton(symbol: "trash", tip: "Move to Trash") { onTrash() }
                    }
                }
                Text(meta)
                    .font(.captionS).foregroundStyle(Color.fgMuted)
                    .lineLimit(1).truncationMode(.middle)
                if !item.command.isEmpty {
                    Text(item.command)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.fgSecondary)
                        .lineLimit(2).truncationMode(.middle)
                        .textSelection(.enabled)
                }
                SignalLines(signals: item.signals, muted: isIgnored)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm)
        .tooltip(item.sourceURL?.path ?? item.kind.label)
    }

    private var icon: String {
        switch item.kind {
        case .userLaunchAgent, .systemLaunchAgent: return "person.badge.clock"
        case .launchDaemon:  return "gearshape.2"
        case .cron:          return "clock.arrow.circlepath"
        case .shellStartup:  return "terminal"
        case .hostsEntry:    return "network"
        }
    }

    private var meta: String {
        var parts = [item.kind.label]
        if let signer = item.signer { parts.append(signer) }
        parts += item.schedule
        return parts.joined(separator: " · ")
    }
}

private struct NetworkRow: View {
    let process: NetworkProcess
    let isIgnored: Bool
    let onReveal: (URL) -> Void
    let onToggleIgnore: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.md) {
            Image(systemName: "network")
                .font(.system(size: 14))
                .foregroundStyle(Color.fgSecondary)
                .frame(width: 20, height: 20)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Spacing.sm) {
                    Text(process.name)
                        .font(.bodyM).foregroundStyle(Color.fgPrimary)
                        .lineLimit(1).truncationMode(.middle)
                    SeverityPill(severity: process.severity, isIgnored: isIgnored)
                    Spacer(minLength: Spacing.sm)
                    if process.bytesOut > 0 || process.bytesIn > 0 {
                        Text("↑ \(process.bytesOut.formatted(.byteCount(style: .file)))  ↓ \(process.bytesIn.formatted(.byteCount(style: .file)))")
                            .font(.captionS).foregroundStyle(Color.fgSecondary).monospacedDigit()
                            .fixedSize()
                            .tooltip("Sent and received on the open connections")
                    }
                    if SecurityViewModel.canIgnore(process) {
                        IgnoreButton(isIgnored: isIgnored, action: onToggleIgnore)
                    }
                    if let url = process.executableURL, !process.executableMissing {
                        IconButton(symbol: "info.circle", tip: "Show in Finder") { onReveal(url) }
                    }
                }
                Text(meta)
                    .font(.captionS).foregroundStyle(Color.fgMuted)
                    .lineLimit(1).truncationMode(.middle)
                Text(endpoints)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color.fgSecondary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                SignalLines(signals: process.signals, muted: isIgnored)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.sm)
        .tooltip([process.executableURL?.path, process.arguments].compactMap { $0 }.joined(separator: "\n"))
    }

    private var meta: String {
        var parts = ["pid \(process.pid)"]
        if let signer = process.signer { parts.append(signer) }
        if let path = process.executableURL?.path { parts.append(path) }
        return parts.joined(separator: " · ")
    }

    /// Distinct remote endpoints, then listeners.
    private var endpoints: String {
        var seen: Set<String> = []
        let out = process.outgoing.map(\.remote).filter { seen.insert($0).inserted }
        // tcp4 and tcp6 often listen on the same port: show it once.
        let listen = process.listeners.map { "listening on \($0.local)" }.filter { seen.insert($0).inserted }
        let all = out.prefix(6).map { "→ \($0)" } + (out.count > 6 ? ["… \(out.count - 6) more"] : []) + listen
        return all.joined(separator: "   ")
    }
}

private struct SignalLines: View {
    let signals: [SecuritySignal]
    /// Marked as normal: the reasons stay readable but no longer alarm.
    var muted = false

    var body: some View {
        let shown = signals.filter { $0.severity >= .info }.sorted { $0.severity > $1.severity }
        if !shown.isEmpty {
            Text(shown.map(\.text).joined(separator: " · "))
                .font(.captionS)
                .foregroundStyle(muted ? Color.fgMuted : color(shown[0].severity))
                .lineLimit(3)
        }
    }

    private func color(_ s: SecuritySeverity) -> Color {
        switch s {
        case .suspicious: return Color.Risk.highFG
        case .review:     return Color.Risk.medFG
        default:          return Color.fgMuted
        }
    }
}

private struct SeverityPill: View {
    let severity: SecuritySeverity
    var isIgnored = false

    var body: some View {
        if isIgnored {
            // Marked as normal: a muted pill, the original verdict kept as text.
            HStack(spacing: Spacing.xs) {
                Text("IGNORED")
                    .font(.pill)
                    .tracking(0.5)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, Spacing.sm)
                    .padding(.vertical, 2)
                    .background(Color.surfaceSecondary)
                    .foregroundStyle(Color.fgMuted)
                    .clipShape(Capsule())
                if severity >= .review {
                    Text("was \(severity.label.lowercased())")
                        .font(.captionS)
                        .foregroundStyle(Color.fgMuted)
                        .fixedSize()
                }
            }
        } else if severity >= .review {
            Text(severity.label)
                .font(.pill)
                .tracking(0.5)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, Spacing.sm)
                .padding(.vertical, 2)
                .background(severity == .suspicious ? Color.Risk.highBG : Color.Risk.medBG)
                .foregroundStyle(severity == .suspicious ? Color.Risk.highFG : Color.Risk.medFG)
                .clipShape(Capsule())
        }
    }
}

/// Marks a finding as normal, or shows an ignored one again.
private struct IgnoreButton: View {
    let isIgnored: Bool
    let action: () -> Void

    var body: some View {
        IconButton(
            symbol: isIgnored ? "eye" : "eye.slash",
            tip: isIgnored ? "Show it again" : "Mark as normal: hide it from the list",
            action: action
        )
    }
}

private struct IconButton: View {
    let symbol: String
    let tip: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(Color.fgMuted)
        }
        .buttonStyle(.plain)
        .tooltip(tip)
    }
}
