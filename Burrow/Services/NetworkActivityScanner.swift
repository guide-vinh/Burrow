import Darwin
import Foundation
import os

private let logger = Logger(subsystem: "fun.burrow", category: "NetworkActivityScanner")

/// A snapshot of which processes have network connections open right now
/// and to where, scored with `SecurityHeuristics`. Read-only; nothing is
/// sent anywhere (no DNS or reputation lookups).
///
/// Source: one `nettop` sample, which lists every socket with its process,
/// root's included, without admin rights. (`netstat` prints no Internet
/// sockets when run from the app, and `lsof` only sees this user's.)
/// Loopback traffic and listeners bound to loopback are left out.
struct NetworkActivityScanner {

    var inspect: (URL) -> SignatureInfo = CodeSignInspector.inspect
    var nettop: () -> String = {
        Self.run("/usr/bin/nettop", ["-L", "1", "-n", "-x", "-J", "state,bytes_in,bytes_out"])
    }
    var processPath: (Int32) -> String? = ProcessInspector.path
    var processArguments: (Int32) -> [String]? = ProcessInspector.arguments
    var fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }

    struct Socket: Hashable {
        let pid: Int32
        let name: String
        let connection: NetworkProcess.Connection
    }

    func scan() -> [NetworkProcess] {
        let sockets = Self.parseNettop(nettop()).filter { Self.isInteresting($0.connection) }

        var signatureCache: [String: SignatureInfo] = [:]
        let byPid = Dictionary(grouping: sockets, by: \.pid)
        let result = byPid.compactMap { pid, sockets -> NetworkProcess? in
            guard pid > 0 else { return nil }
            let path = processPath(pid)
            let args = processArguments(pid)
            let missing = path.map { !fileExists($0) } ?? false
            var signals: [SecuritySignal] = []
            var signer: String?
            var signatureUnreadable = false

            if let path, missing {
                // Updaters and `brew upgrade` replace a running program's
                // file; a deleted program in a temp folder is a dropper sign.
                signals.append(SecurityHeuristics.isInThrowawayFolder(path)
                    ? .suspicious("its program file was deleted after it started")
                    : .review("the program file was replaced or removed since it started (updated while running?)"))
            }
            if let path {
                signals += SecurityHeuristics.locationSignals(for: path)
                if SecurityHeuristics.isInterpreter(path) {
                    signals.append(.review("a script interpreter is using the network"))
                    // Outside macOS and Homebrew, `python3` could be any binary.
                    if !missing, !SecurityHeuristics.isSystemPath(path), !SecurityHeuristics.isHomebrew(path) {
                        let info = signatureCache[path] ?? inspect(URL(fileURLWithPath: path))
                        signatureCache[path] = info
                        let verdict = SecurityHeuristics.signature(info, path: path)
                        signals += verdict.signals
                        signer = verdict.signer
                    }
                    if let args {
                        signals += SecurityHeuristics.contentSignals(args.joined(separator: " "))
                        if let script = SecurityHeuristics.scriptPath(in: args) {
                            signals += SecurityHeuristics.locationSignals(for: script)
                        }
                    }
                } else if !missing {
                    let info = signatureCache[path] ?? inspect(URL(fileURLWithPath: path))
                    signatureCache[path] = info
                    let verdict = SecurityHeuristics.signature(info, path: path)
                    signals += verdict.signals
                    signer = verdict.signer
                    signatureUnreadable = info == .unknown
                }
            } else {
                signals.append(.info("ended before Burrow could look at it"))
            }

            // A file in a temp folder named in the arguments: a script or
            // payload run from where droppers put them.
            if let args, args.dropFirst().contains(where: { arg in
                PersistenceScanner.absolutePaths(in: arg).contains(where: SecurityHeuristics.isInScratchFolder)
            }) {
                signals.append(.review("runs a file from a temporary or shared folder"))
            }

            let connections = sockets.map(\.connection)
            if signer != "Apple", connections.contains(where: \.listensOnAllInterfaces) {
                // VPNs, sync and sharing apps do this; only unvouched-for
                // programs are worth a review.
                signals.append(SecurityHeuristics.isVouched(signer)
                    ? .info("accepts connections from other devices")
                    : .review("accepts connections from other devices"))
                if signatureUnreadable {
                    signals.append(.review("couldn't check its signature"))
                }
            }
            var seen: Set<String> = []
            signals = signals.filter { seen.insert($0.text).inserted }

            return NetworkProcess(
                pid: pid,
                name: path.map { ($0 as NSString).lastPathComponent } ?? sockets[0].name,
                executableURL: path.map { URL(fileURLWithPath: $0) },
                executableMissing: missing,
                arguments: args?.joined(separator: " "),
                signer: signer,
                connections: connections,
                signals: signals
            )
        }
        logger.info("network scan: \(result.count, privacy: .public) processes")
        return result
    }

    // MARK: - Parsing

    /// Skips loopback-only traffic, loopback listeners, unconnected UDP
    /// sockets and connections already closing down.
    static func isInteresting(_ c: NetworkProcess.Connection) -> Bool {
        if c.isListening { return !isLoopback(c.local) }
        if c.remote.hasPrefix("*") { return false }
        // nettop spells states `TimeWait`, `FinWait2`, … (upper-cased here).
        if ["TIMEWAIT", "CLOSED", "LASTACK", "FINWAIT2", "CLOSING"].contains(c.state) { return false }
        return !isLoopback(c.remote)
    }

    static func isLoopback(_ address: String) -> Bool {
        let a = address.trimmingCharacters(in: CharacterSet(charactersIn: "["))
        return a.hasPrefix("127.") || a.hasPrefix("::1") || a.hasPrefix("localhost")
    }

    /// `nettop -L 1 -n -x -J state,bytes_in,bytes_out` CSV: a process row
    /// `name.pid,,in,out,` followed by its sockets
    /// `tcp4 1.2.3.4:5<->6.7.8.9:443,Established,in,out,` (IPv6 ports
    /// follow a `.`).
    static func parseNettop(_ text: String) -> [Socket] {
        var out: [Socket] = []
        var pid: Int32 = 0
        var name = ""
        for raw in text.split(separator: "\n") {
            let cols = raw.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard let first = cols.first, !first.isEmpty else { continue }
            let proto = first.split(separator: " ").first.map(String.init) ?? ""
            if ["tcp4", "tcp6", "udp4", "udp6"].contains(proto), cols.count >= 4 {
                let ends = first.dropFirst(proto.count + 1).components(separatedBy: "<->")
                guard ends.count == 2, pid > 0 else { continue }
                let state = cols[1] == "Listen" ? "LISTEN" : cols[1].uppercased()
                out.append(Socket(pid: pid, name: name, connection: .init(
                    proto: proto,
                    local: displayAddress(ends[0], v6: proto.hasSuffix("6")),
                    remote: displayAddress(ends[1], v6: proto.hasSuffix("6")),
                    state: state,
                    bytesIn: Int64(cols[2]) ?? 0,
                    bytesOut: Int64(cols[3]) ?? 0
                )))
            } else if let dot = first.lastIndex(of: "."), let p = Int32(first[first.index(after: dot)...]) {
                pid = p
                name = String(first[..<dot])
            }
        }
        return out
    }

    /// `1.2.3.4:443` stays; IPv6 `2600::1.443` → `[2600::1]:443`;
    /// wildcards become `*:*` / `*:port`.
    static func displayAddress(_ raw: String, v6: Bool) -> String {
        if raw == "*.*" || raw == "*:*" { return "*:*" }
        guard v6, let dot = raw.lastIndex(of: ".") else { return raw }
        let host = String(raw[..<dot]), port = String(raw[raw.index(after: dot)...])
        return host == "*" ? "*:\(port)" : "[\(host)]:\(port)"
    }

    static func run(_ tool: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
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
}

/// Reads a process's executable path and arguments from the kernel.
enum ProcessInspector {

    static func path(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard n > 0 else { return nil }
        return String(cString: buffer)
    }

    /// `argv` from `KERN_PROCARGS2`; `nil` for another user's process.
    static func arguments(_ pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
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
        return parts
    }
}
