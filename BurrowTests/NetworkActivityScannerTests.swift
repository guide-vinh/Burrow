import XCTest
@testable import Burrow

final class NetworkActivityScannerTests: XCTestCase {

    /// Trimmed real `nettop -L 1 -n -x -J state,bytes_in,bytes_out` output.
    private let sample = """
    ,state,bytes_in,bytes_out,
    launchd.1,,0,0,
    tcp6 *.5900<->*.*,Listen,,,
    tcp4 *:5900<->*:*,Listen,,,
    tcp4 127.0.0.1:8021<->*:*,Listen,,,
    apsd.579,,931956,200486,
    tcp4 192.168.1.47:52383<->17.57.145.55:5223,Established,931956,200486,
    Discord Helper (Renderer).4242,,10,20,
    tcp6 2405:4802::df36.62752<->2606:4700:4700::1001.443,Established,7800,3704,
    tcp4 127.0.0.1:50000<->127.0.0.1:8080,Established,1,1,
    udp4 *:53671<->*:*,,0,9588,
    dropper.666,,0,0,
    tcp4 192.168.1.47:50001<->203.0.113.7:4444,SynSent,0,64,
    tcp4 192.168.1.47:50002<->203.0.113.7:4444,TimeWait,0,0,
    py.777,,0,0,
    tcp4 *:8000<->*:*,Listen,,,
    """

    func testParsesProcessesSocketsAndAddresses() {
        let sockets = NetworkActivityScanner.parseNettop(sample)
        XCTAssertEqual(Set(sockets.map(\.pid)), [1, 579, 4242, 666, 777])
        let discord = sockets.first { $0.pid == 4242 }
        XCTAssertEqual(discord?.name, "Discord Helper (Renderer)")
        XCTAssertEqual(discord?.connection.remote, "[2606:4700:4700::1001]:443")
        XCTAssertEqual(discord?.connection.state, "ESTABLISHED")
        let apsd = sockets.first { $0.pid == 579 }
        XCTAssertEqual(apsd?.connection.remote, "17.57.145.55:5223")
        XCTAssertEqual(apsd?.connection.bytesIn, 931956)
        XCTAssertEqual(apsd?.connection.bytesOut, 200486)
        XCTAssertEqual(sockets.first { $0.pid == 1 }?.connection.local, "*:5900")
    }

    func testLeavesOutLoopbackUnconnectedAndClosing() {
        let kept = NetworkActivityScanner.parseNettop(sample).filter { NetworkActivityScanner.isInteresting($0.connection) }
        let remotes = kept.map(\.connection.remote)
        XCTAssertFalse(remotes.contains("127.0.0.1:8080"))
        XCTAssertFalse(kept.contains { $0.connection.local == "127.0.0.1:8021" })
        XCTAssertFalse(kept.contains { $0.connection.proto == "udp4" })
        XCTAssertEqual(kept.filter { $0.pid == 666 }.count, 1, "TimeWait dropped, SynSent kept")
    }

    private func scanner(paths: [Int32: String], args: [Int32: [String]] = [:], missing: Set<String> = [],
                         signatures: [String: SignatureInfo] = [:]) -> NetworkActivityScanner {
        var s = NetworkActivityScanner()
        s.nettop = { self.sample }
        s.processPath = { paths[$0] }
        s.processArguments = { args[$0] }
        s.fileExists = { !missing.contains($0) }
        s.inspect = { signatures[$0.path] ?? .unknown }
        return s
    }

    private let apple = SignatureInfo(isValid: true, isUnsigned: false, isAdHoc: false, isApple: true,
                                      isNotarized: nil, developer: nil, teamID: nil)
    private let unsigned = SignatureInfo(isValid: false, isUnsigned: true, isAdHoc: false, isApple: false,
                                         isNotarized: nil, developer: nil, teamID: nil)

    func testScoresProcesses() throws {
        let result = scanner(
            paths: [1: "/sbin/launchd", 579: "/usr/libexec/apsd",
                    4242: "/Applications/Discord.app/Contents/MacOS/Discord Helper",
                    666: "/private/tmp/.x/dropper", 777: "/usr/bin/python3"],
            args: [777: ["python3", "-m", "http.server"]],
            missing: ["/Applications/Discord.app/Contents/MacOS/Discord Helper"],
            signatures: ["/sbin/launchd": apple, "/usr/libexec/apsd": apple, "/private/tmp/.x/dropper": unsigned]
        ).scan()
        let byPid = Dictionary(uniqueKeysWithValues: result.map { ($0.pid, $0) })

        XCTAssertEqual(byPid[1]?.severity, .ok, "Apple listening on all interfaces is fine")
        XCTAssertEqual(byPid[579]?.severity, .ok)
        XCTAssertEqual(byPid[579]?.signer, "Apple")

        let deleted = try XCTUnwrap(byPid[4242])
        XCTAssertTrue(deleted.executableMissing)
        XCTAssertEqual(deleted.severity, .review, "an app updated while running")
        XCTAssertEqual(deleted.signals.map(\.text),
                       ["the program file was replaced or removed since it started (updated while running?)"])

        let dropper = try XCTUnwrap(byPid[666])
        XCTAssertEqual(dropper.severity, .suspicious)
        XCTAssertEqual(Set(dropper.signals.map(\.text)),
                       ["runs from a temporary or shared folder", "program is not code-signed"])
        XCTAssertEqual(dropper.outgoing.map(\.remote), ["203.0.113.7:4444"])

        let py = try XCTUnwrap(byPid[777])
        XCTAssertEqual(py.severity, .review)
        XCTAssertEqual(Set(py.signals.map(\.text)),
                       ["a script interpreter is using the network", "accepts connections from other devices"])
        XCTAssertEqual(py.arguments, "python3 -m http.server")
    }

    func testTempFileInArgumentsAndVouchedListener() throws {
        let acme = SignatureInfo(isValid: true, isUnsigned: false, isAdHoc: false, isApple: false,
                                 isNotarized: true, developer: "Acme", teamID: "T1")
        let result = scanner(
            paths: [1: "/Applications/VPN.app/Contents/MacOS/vpn", 579: "/opt/tool/runner"],
            args: [579: ["runner", "python3", "-I", "/private/tmp/x/payload.py", "8080"]],
            signatures: ["/Applications/VPN.app/Contents/MacOS/vpn": acme, "/opt/tool/runner": acme]
        ).scan()
        let byPid = Dictionary(uniqueKeysWithValues: result.map { ($0.pid, $0) })
        let vpn = try XCTUnwrap(byPid[1])
        XCTAssertEqual(vpn.severity, .info, "a signed program listening is only a note")
        let runner = try XCTUnwrap(byPid[579])
        XCTAssertEqual(runner.signals.map(\.text), ["runs a file from a temporary or shared folder"])
    }

    func testHiddenProcessDetails() {
        let result = scanner(paths: [:]).scan()
        XCTAssertTrue(result.allSatisfy { $0.signals.map(\.text).contains("ended before Burrow could look at it") })
    }

    private let adHoc = SignatureInfo(isValid: true, isUnsigned: false, isAdHoc: true, isApple: false,
                                      isNotarized: nil, developer: nil, teamID: nil)

    func testHomebrewListenerTranslocatedAppAndDeletedDropper() throws {
        let brew = "/opt/homebrew/Cellar/postgresql@14/14.9/bin/postgres"
        let translocated = "/private/var/folders/ab/T/AppTranslocation/1234/d/Zoom.app/Contents/MacOS/zoom"
        let acme = SignatureInfo(isValid: true, isUnsigned: false, isAdHoc: false, isApple: false,
                                 isNotarized: true, developer: "Acme", teamID: "T1")
        let result = scanner(
            paths: [1: brew, 579: translocated, 666: "/private/tmp/.x/dropper"],
            args: [579: ["zoom", "--socket", "/private/var/folders/ab/T/zoom.sock"]],
            missing: ["/private/tmp/.x/dropper"],
            signatures: [brew: adHoc, translocated: acme]
        ).scan()
        let byPid = Dictionary(uniqueKeysWithValues: result.map { ($0.pid, $0) })

        let pg = try XCTUnwrap(byPid[1])
        XCTAssertEqual(pg.signer, "Homebrew build")
        XCTAssertEqual(pg.severity, .info, "\(pg.signals)")
        XCTAssertEqual(byPid[579]?.signals, [], "a translocated app with a /var/folders socket is fine")
        let dropper = try XCTUnwrap(byPid[666])
        XCTAssertTrue(dropper.signals.map(\.text).contains("its program file was deleted after it started"))
        XCTAssertEqual(dropper.severity, .suspicious)
    }

    func testUnreadableSignatureListenerAndFakeInterpreter() throws {
        let fakePython = "/Users/me/Library/Application Support/x/python3"
        let result = scanner(
            paths: [1: "/Applications/Thing.app/Contents/MacOS/thing", 777: fakePython],
            signatures: [fakePython: unsigned]
        ).scan()
        let byPid = Dictionary(uniqueKeysWithValues: result.map { ($0.pid, $0) })

        let thing = try XCTUnwrap(byPid[1])
        XCTAssertEqual(thing.signer, "signature couldn't be read")
        XCTAssertEqual(Set(thing.signals.map(\.text)),
                       ["accepts connections from other devices", "couldn't check its signature"])
        XCTAssertEqual(thing.severity, .review)

        let py = try XCTUnwrap(byPid[777])
        XCTAssertTrue(py.signals.map(\.text).contains("program is not code-signed"))
        XCTAssertEqual(py.severity, .suspicious)
    }

    func testLiveSnapshotRuns() {
        // Whatever the machine is doing: the real nettop call parses and
        // nothing loopback-only comes back.
        let result = NetworkActivityScanner().scan()
        for process in result {
            XCTAssertFalse(process.connections.isEmpty)
            XCTAssertFalse(process.outgoing.contains { NetworkActivityScanner.isLoopback($0.remote) })
        }
    }
}
