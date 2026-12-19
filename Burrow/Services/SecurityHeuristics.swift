import Foundation

/// Shared rules for the Security tab: where programs shouldn't run from,
/// what text in a script or command looks like a dropper, and how a code
/// signature reads. Pure functions, so they are tested directly.
enum SecurityHeuristics {

    // MARK: - Locations

    /// Folders anyone can write to or that macOS empties: real software is
    /// not installed there, droppers are.
    static let throwawayPrefixes = [
        "/tmp/", "/private/tmp/", "/var/tmp/", "/private/var/tmp/",
        "/var/folders/", "/private/var/folders/", "/Users/Shared/",
    ]

    /// Throwaway folders minus the per-user `/var/folders` cache, which
    /// legitimately holds sockets, databases and build products that show
    /// up in program arguments.
    static let scratchPrefixes = [
        "/tmp/", "/private/tmp/", "/var/tmp/", "/private/var/tmp/", "/Users/Shared/",
    ]

    /// Gatekeeper runs an app opened straight from Downloads from a
    /// read-only copy in `/var/folders/…/AppTranslocation/`: a normal app,
    /// judged by its signature.
    static func isTranslocated(_ path: String) -> Bool {
        path.contains("/AppTranslocation/")
    }

    static func isInThrowawayFolder(_ path: String) -> Bool {
        throwawayPrefixes.contains { path.hasPrefix($0) } && !isTranslocated(path)
    }

    /// A file named in a program's arguments sits where droppers put
    /// payloads (`/var/folders` left out, see `scratchPrefixes`).
    static func isInScratchFolder(_ path: String) -> Bool {
        scratchPrefixes.contains { path.hasPrefix($0) }
    }

    /// `go run` builds into `/var/folders/…/go-build…/exe/`.
    static func isGoBuild(_ path: String) -> Bool {
        path.contains("/go-build")
    }

    /// A folder in the path starts with a dot (`~/.config/x/run`). Common
    /// for developer tools, so it only asks for a review.
    static func isInHiddenFolder(_ path: String) -> Bool {
        path.split(separator: "/").dropLast().contains { $0.hasPrefix(".") && $0 != "." && $0 != ".." }
    }

    static func locationSignals(for path: String) -> [SecuritySignal] {
        if isInThrowawayFolder(path) {
            if isGoBuild(path) { return [.review("a program `go run` built in a temporary folder")] }
            return [.suspicious("runs from a temporary or shared folder")]
        }
        if isInHiddenFolder(path) {
            return [.review("runs from a hidden folder")]
        }
        return []
    }

    /// Homebrew's install folders. Its bottles are ad-hoc signed (Apple
    /// silicon) or unsigned (Intel), so a missing developer identity there
    /// is expected.
    static let homebrewPrefixes = [
        "/opt/homebrew/", "/usr/local/Cellar/", "/usr/local/opt/", "/usr/local/Homebrew/", "/usr/local/Caskroom/",
    ]

    /// `path`, or where its symlinks lead (`/usr/local/bin/x` → Cellar), is Homebrew's.
    static func isHomebrew(_ path: String) -> Bool {
        let resolved = (path as NSString).resolvingSymlinksInPath
        return [path, resolved].contains { p in homebrewPrefixes.contains { p.hasPrefix($0) } }
    }

    /// Folders only macOS and Apple's developer tools install into.
    static let systemPrefixes = [
        "/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/", "/usr/libexec/", "/System/", "/Library/Developer/",
        "/Applications/Xcode.app/",
    ]

    static func isSystemPath(_ path: String) -> Bool {
        systemPrefixes.contains { path.hasPrefix($0) }
    }

    // MARK: - Interpreters

    private static let interpreterNames: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh", "fish",
        "python", "python2", "python3", "perl", "ruby", "node", "php",
        "osascript", "env", "tclsh", "pwsh",
    ]

    /// `/bin/bash`, `/usr/bin/python3.12`, … — programs that run a script
    /// given to them, so their own (Apple) signature says nothing.
    static func isInterpreter(_ path: String) -> Bool {
        var name = (path as NSString).lastPathComponent.lowercased()
        while let last = name.last, last.isNumber || last == "." { name.removeLast() }
        return interpreterNames.contains(name)
    }

    /// For `bash -c "…"` / `python3 -c "…"` / `osascript -e "…"`: the inline code.
    static func inlineCode(in arguments: [String]) -> String? {
        guard arguments.count >= 2, isInterpreter(arguments[0]) else { return nil }
        if let i = arguments.firstIndex(where: { $0 == "-c" || $0 == "-e" || $0 == "-lc" }), i + 1 < arguments.count {
            return arguments[(i + 1)...].joined(separator: " ")
        }
        return nil
    }

    /// For `bash /path/run.sh` / `/usr/bin/env python3 x.py`: the script file.
    static func scriptPath(in arguments: [String]) -> String? {
        guard arguments.count >= 2, isInterpreter(arguments[0]) else { return nil }
        for arg in arguments.dropFirst() {
            if arg == "-c" || arg == "-e" || arg == "-lc" { return nil }
            if arg.hasPrefix("-") { continue }
            if arg.hasPrefix("/") || arg.hasPrefix("~") { return (arg as NSString).expandingTildeInPath }
            if isInterpreter(arg) { continue }   // `env python3 …`
        }
        return nil
    }

    // MARK: - Content

    private struct Pattern {
        let regex: NSRegularExpression
        let signal: SecuritySignal
        init(_ pattern: String, _ signal: SecuritySignal) {
            // Patterns are literals, checked by the tests.
            regex = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            self.signal = signal
        }
    }

    private static let patterns: [Pattern] = [
        Pattern(#"\b(curl|wget)\b[^|;\n]*\|\s*(sudo\s+)?(ba|z|da|k)?sh\b"#,
                .suspicious("downloads code and runs it")),
        Pattern(#"\b(curl|wget)\b[^|;\n]*\|\s*(sudo\s+)?(python[0-9.]*|perl|ruby|node|osascript)\b"#,
                .suspicious("downloads code and runs it")),
        Pattern(#"\bbase64\s+(-d|-D|--decode)\b[^\n]*\|\s*(ba|z)?sh\b"#,
                .suspicious("decodes hidden code and runs it")),
        Pattern(#"\beval\b[^\n]*\b(curl|wget|base64|xxd|openssl\s+enc)\b"#,
                .suspicious("decodes or downloads code and runs it")),
        Pattern(#"/dev/(tcp|udp)/"#,
                .suspicious("opens a raw network connection (reverse shell pattern)")),
        Pattern(#"\b(nc|ncat|netcat)\b[^\n]*\s-(e|c)\s"#,
                .suspicious("gives a remote machine a shell (netcat -e)")),
        Pattern(#"\bsocket\b[^\n]*\b(subprocess|pty\.spawn|os\.dup2)\b"#,
                .suspicious("connects a shell to a network socket")),
        Pattern(#"\bosascript\b[^\n]*(password|keystroke|do shell script[^\n]*administrator)"#,
                .suspicious("scripts a password prompt or keystrokes")),
        Pattern(#"\bxattr\s+(-d\s+com\.apple\.quarantine|-c|-cr|-rc)\b"#,
                .review("removes macOS download protection (quarantine)")),
        Pattern(#"\blaunchctl\s+(load|bootstrap|submit)\b"#,
                .review("installs a background job")),
        Pattern(#"\b(curl|wget)\b[^\n]*\s-o\s*["']?/(tmp|private/tmp|Users/Shared)/"#,
                .review("downloads a file into a temporary folder")),
        Pattern(#"[A-Za-z0-9+/]{240,}={0,2}"#,
                .review("contains a long encoded blob")),
        Pattern(#"(\\x[0-9a-f]{2}){20,}"#,
                .review("contains hex-encoded bytes")),
    ]

    /// Signals for a script, inline command or config line. Duplicate
    /// texts are dropped.
    static func contentSignals(_ text: String) -> [SecuritySignal] {
        let range = NSRange(text.startIndex..., in: text)
        var seen: Set<String> = []
        return patterns.compactMap { p in
            guard p.regex.firstMatch(in: text, range: range) != nil,
                  seen.insert(p.signal.text).inserted else { return nil }
            return p.signal
        }
    }

    // MARK: - Signatures

    static let unreadableSigner = "signature couldn't be read"
    static let homebrewSigner = "Homebrew build"

    static func describeSigner(_ info: SignatureInfo) -> String {
        if info == .unknown { return unreadableSigner }
        if info.isUnsigned { return "unsigned" }
        if info.isApple { return "Apple" }
        if info.isAdHoc { return "ad-hoc signed" }
        if !info.isValid { return "signature broken" }
        return info.developer ?? info.teamID.map { "team \($0)" } ?? "signed"
    }

    /// Signals from a Mach-O program's signature. `SignatureInfo.unknown`
    /// (not a program, or unreadable) adds nothing.
    static func signatureSignals(_ info: SignatureInfo) -> [SecuritySignal] {
        if info == .unknown { return [] }
        if info.isUnsigned { return [.suspicious("program is not code-signed")] }
        if info.isApple { return [] }
        if !info.isValid { return [.suspicious("code signature is broken (modified after signing)")] }
        if info.isAdHoc { return [.review("program is ad-hoc signed (no developer identity)")] }
        return []
    }

    /// Signer label and signals for the program at `path`: a Homebrew
    /// build with no developer identity is expected, so it only gets a note.
    static func signature(_ info: SignatureInfo, path: String) -> (signer: String, signals: [SecuritySignal]) {
        if info.isUnsigned || info.isAdHoc, isHomebrew(path) {
            return (homebrewSigner, [.info("Homebrew build (not signed by a developer)")])
        }
        return (describeSigner(info), signatureSignals(info))
    }

    /// The signer is a real developer, Apple or Homebrew.
    static func isVouched(_ signer: String?) -> Bool {
        guard let signer else { return false }
        return !["unsigned", "ad-hoc signed", "signature broken", unreadableSigner].contains(signer)
    }

    /// True when the file starts with a Mach-O or universal-binary magic,
    /// so a code signature is expected.
    static func isMachO(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4), data.count == 4 else { return false }
        let magic = data.withUnsafeBytes { $0.load(as: UInt32.self) }
        return [0xfeedface, 0xfeedfacf, 0xcefaedfe, 0xcffaedfe, 0xcafebabe, 0xbebafeca].contains(magic)
    }

    /// Reads a script's text if it is small and looks like text.
    static func scriptText(_ url: URL, limit: Int = 512 * 1024) -> String? {
        guard !isMachO(url),
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit) else { return nil }
        if data.contains(0) { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }
}
