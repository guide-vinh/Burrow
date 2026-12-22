import XCTest
@testable import Burrow

@MainActor
final class SecurityViewModelTests: XCTestCase {

    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("SecurityViewModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    private func item(_ title: String, _ signals: [SecuritySignal], source: URL? = nil, kind: PersistenceItem.Kind = .userLaunchAgent) -> PersistenceItem {
        PersistenceItem(kind: kind, sourceURL: source, title: title, command: "/bin/x", executableURL: nil,
                        signer: nil, signals: signals, schedule: [], modified: nil)
    }

    private func process(_ pid: Int32, _ signals: [SecuritySignal]) -> NetworkProcess {
        NetworkProcess(pid: pid, name: "p\(pid)", executableURL: nil, executableMissing: false, arguments: nil,
                       signer: nil, connections: [], signals: signals)
    }

    private func makeVM(items: [PersistenceItem], processes: [NetworkProcess] = []) -> (SecurityViewModel, URL) {
        let logURL = base.appendingPathComponent("log.jsonl")
        let (d, _) = makeDefaults()
        let vm = SecurityViewModel(
            scanPersistence: { items }, scanNetwork: { processes }, log: OperationLog(logURL: logURL), defaults: d)
        return (vm, logURL)
    }

    func testScanFillsListsAndFiltersBySeverity() async {
        let (vm, _) = makeVM(
            items: [item("ok", []), item("look", [.review("r")]), item("bad", [.suspicious("s")]), item("fyi", [.info("i")])],
            processes: [process(1, []), process(2, [.suspicious("s")])]
        )
        XCTAssertFalse(vm.hasResults)
        await vm.scan()
        XCTAssertTrue(vm.hasResults)

        XCTAssertEqual(vm.filter, .attention)
        XCTAssertEqual(vm.filteredPersistence.map(\.title), ["bad", "look"], "worst first, OK and info hidden")
        XCTAssertEqual(vm.filteredNetwork.map(\.pid), [2])
        XCTAssertEqual(vm.count(for: .all), 6)
        XCTAssertEqual(vm.count(for: .attention), 3)
        XCTAssertEqual(vm.suspiciousCount, 2)
        XCTAssertEqual(vm.reviewCount, 1)

        vm.filter = .suspicious
        XCTAssertEqual(vm.filteredPersistence.map(\.title), ["bad"])
        vm.filter = .all
        XCTAssertEqual(vm.filteredPersistence.count, 4)
    }

    func testTrashDryRunKeepsThePlistAndRealRunMovesIt() async throws {
        let plist = base.appendingPathComponent("com.bad.agent.plist")
        try Data("<plist/>".utf8).write(to: plist)
        let bad = item("com.bad.agent", [.suspicious("s")], source: plist)
        let (vm, logURL) = makeVM(items: [bad])
        await vm.scan()

        await vm.trash(bad, dryRun: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plist.path))
        XCTAssertEqual(vm.persistence.count, 1)

        await vm.trash(bad)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plist.path))
        XCTAssertTrue(vm.persistence.isEmpty)
        XCTAssertNotNil(vm.notice)
        XCTAssertNil(vm.lastError)

        let log = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertEqual(log.split(separator: "\n").count, 2, "dry run and real run are both logged")
    }

    func testTrashIsRefusedWhileScanningAndGonePlistsAreDropped() async throws {
        let plist = base.appendingPathComponent("com.x.agent.plist")
        try Data("<plist/>".utf8).write(to: plist)
        let gone = base.appendingPathComponent("com.gone.agent.plist")
        let x = item("com.x.agent", [.review("r")], source: plist)
        let goneItem = item("com.gone.agent", [.review("r")], source: gone)
        let release = DispatchSemaphore(value: 0)
        let vm = SecurityViewModel(
            scanPersistence: {
                release.wait()
                return [x, goneItem]
            },
            scanNetwork: { [] },
            log: OperationLog(logURL: base.appendingPathComponent("log.jsonl"))
        )
        let scan = Task { await vm.scan() }
        for _ in 0..<1_000 where !vm.isScanning { await Task.yield() }
        XCTAssertTrue(vm.isScanning)

        await vm.trash(x)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plist.path), "no trash while a scan runs")
        XCTAssertNotNil(vm.lastError)

        release.signal()
        await scan.value
        XCTAssertEqual(vm.persistence.map(\.title), ["com.x.agent"], "a plist gone by the time the scan lands is dropped")
    }

    func testOnlyLaunchPlistsCanBeTrashed() async throws {
        let rc = base.appendingPathComponent("zshrc")
        try Data("x".utf8).write(to: rc)
        let line = item("zshrc, line 1", [.suspicious("s")], source: rc, kind: .shellStartup)
        XCTAssertFalse(line.canTrash)
        let (vm, _) = makeVM(items: [line])
        await vm.scan()
        await vm.trash(line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: rc.path), "a shell file is never trashed")
    }

    // MARK: - Ignore ("this is normal")

    private func makeDefaults() -> (UserDefaults, String) {
        let name = "SecurityViewModelTests-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock { d.removePersistentDomain(forName: name) }
        return (d, name)
    }

    private func vm(_ items: [PersistenceItem], _ procs: [NetworkProcess], _ d: UserDefaults) -> SecurityViewModel {
        SecurityViewModel(scanPersistence: { items }, scanNetwork: { procs },
                          log: OperationLog(logURL: base.appendingPathComponent("log.jsonl")), defaults: d)
    }

    private func program(_ pid: Int32, path: String?, signer: String?, _ signals: [SecuritySignal]) -> NetworkProcess {
        NetworkProcess(pid: pid, name: "prog", executableURL: path.map { URL(fileURLWithPath: $0) },
                       executableMissing: false, arguments: nil, signer: signer, connections: [], signals: signals)
    }

    func testIgnoringHidesFromFlaggedFiltersAndCountsAndUndoBringsItBack() async {
        let (d, _) = makeDefaults()
        let bad = item("bad", [.suspicious("s")])
        let look = item("look", [.review("r")])
        let net = program(7, path: "/opt/x/agent", signer: "ad-hoc signed", [.review("r")])
        let vm = vm([bad, look], [net], d)
        await vm.scan()
        XCTAssertEqual(vm.suspiciousCount, 1)
        XCTAssertEqual(vm.reviewCount, 2)

        vm.setIgnored(bad, true)
        vm.setIgnored(net, true)

        XCTAssertTrue(vm.isIgnored(bad))
        XCTAssertEqual(vm.suspiciousCount, 0)
        XCTAssertEqual(vm.reviewCount, 1)
        vm.filter = .attention
        XCTAssertEqual(vm.filteredPersistence.map(\.title), ["look"])
        XCTAssertTrue(vm.filteredNetwork.isEmpty)
        vm.filter = .suspicious
        XCTAssertTrue(vm.filteredPersistence.isEmpty)
        vm.filter = .ignored
        XCTAssertEqual(vm.filteredPersistence.map(\.title), ["bad"])
        XCTAssertEqual(vm.filteredNetwork.map(\.pid), [7])
        XCTAssertEqual(vm.count(for: .ignored), 2)
        vm.filter = .all
        XCTAssertEqual(vm.filteredPersistence.count, 2, "All still lists ignored items")

        vm.setIgnored(bad, false)
        XCTAssertFalse(vm.isIgnored(bad))
        XCTAssertEqual(vm.suspiciousCount, 1)
        XCTAssertEqual(vm.count(for: .ignored), 1)
    }

    func testIgnoredFindingsPersistAcrossLaunches() async {
        let (d, _) = makeDefaults()
        let bad = item("bad", [.suspicious("s")])
        let net = program(7, path: "/opt/x/agent", signer: "ad-hoc signed", [.review("r")])
        let first = vm([bad], [net], d)
        first.setIgnored(bad, true)
        first.setIgnored(net, true)

        // Next launch: same store, new pid for the same program.
        let relaunched = program(901, path: "/opt/x/agent", signer: "ad-hoc signed", [.review("r")])
        let second = vm([bad], [relaunched], d)
        await second.scan()
        XCTAssertTrue(second.isIgnored(bad))
        XCTAssertTrue(second.isIgnored(relaunched), "keyed by path and signer, not pid")
        XCTAssertEqual(second.suspiciousCount, 0)
        XCTAssertEqual(second.reviewCount, 0)
    }

    func testAChangeToWhatWasJudgedBringsTheFindingBack() async {
        let (d, _) = makeDefaults()
        let original = item("agent", [.review("r")])
        let net = program(7, path: "/opt/x/agent", signer: "Some Dev (TEAM1)", [.review("r")])
        let vm = vm([], [], d)
        vm.setIgnored(original, true)
        vm.setIgnored(net, true)

        let newCommand = PersistenceItem(kind: .userLaunchAgent, sourceURL: nil, title: "agent", command: "/tmp/evil",
                                         executableURL: nil, signer: nil, signals: [.suspicious("s")], schedule: [], modified: nil)
        XCTAssertFalse(vm.isIgnored(newCommand), "changed command resurfaces")
        let resigned = program(7, path: "/opt/x/agent", signer: "unsigned", [.suspicious("s")])
        XCTAssertFalse(vm.isIgnored(resigned), "changed signer resurfaces")
        let noPath = program(8, path: nil, signer: nil, [.info("i")])
        XCTAssertEqual(SecurityViewModel.ignoreKey(noPath), "network|name:prog|")
    }

    func testAWorseOrNewWarningOnTheSameItemBringsItBack() {
        let (d, _) = makeDefaults()
        let vm = vm([], [], d)
        let agent = item("agent", [.review("disabled: it does not run")])
        vm.setIgnored(agent, true)
        XCTAssertTrue(vm.isIgnored(agent))

        let fewer = item("agent", [])
        XCTAssertTrue(vm.isIgnored(fewer), "losing a warning keeps it hidden")
        let worse = item("agent", [.suspicious("disabled: it does not run")])
        XCTAssertFalse(vm.isIgnored(worse), "same text, higher severity resurfaces")
        let reEnabled = item("agent", [.review("disabled: it does not run"), .suspicious("runs a script from /tmp")])
        XCTAssertFalse(vm.isIgnored(reEnabled), "a new warning resurfaces")
        let infoOnly = item("agent", [.review("disabled: it does not run"), .info("fyi")])
        XCTAssertTrue(vm.isIgnored(infoOnly), "info notes don't count as warnings")
    }

    func testASwappedProgramAtTheSamePathBringsTheStartupItemBack() {
        let (d, _) = makeDefaults()
        let vm = vm([], [], d)
        func agent(_ signer: String?) -> PersistenceItem {
            PersistenceItem(kind: .userLaunchAgent, sourceURL: URL(fileURLWithPath: "/L/a.plist"), title: "a",
                            command: "/opt/a/bin/a", executableURL: URL(fileURLWithPath: "/opt/a/bin/a"),
                            signer: signer, signals: [.review("r")], schedule: [], modified: nil)
        }
        vm.setIgnored(agent("Some Dev (TEAM1)"), true)
        XCTAssertTrue(vm.isIgnored(agent("Some Dev (TEAM1)")))
        XCTAssertFalse(vm.isIgnored(agent("unsigned")))
    }

    func testIgnoringOneScriptDoesNotHideOtherScriptsOfTheSameInterpreter() {
        let (d, _) = makeDefaults()
        let vm = vm([], [], d)
        func python(_ pid: Int32, _ args: String) -> NetworkProcess {
            NetworkProcess(pid: pid, name: "python3", executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                           executableMissing: false, arguments: args, signer: nil, connections: [],
                           signals: [.review("a script interpreter is using the network")])
        }
        vm.setIgnored(python(1, "python3 manage.py runserver"), true)
        XCTAssertTrue(vm.isIgnored(python(2, "python3 manage.py runserver")), "same script, new pid")
        XCTAssertFalse(vm.isIgnored(python(3, "python3 /tmp/.x/payload.py")))

        // Root's or another user's interpreter: arguments unreadable, so it can't be ignored at all.
        let unreadable = NetworkProcess(pid: 5, name: "python3", executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                                        executableMissing: false, arguments: nil, signer: nil, connections: [],
                                        signals: [.review("a script interpreter is using the network")])
        XCTAssertFalse(SecurityViewModel.canIgnore(unreadable))
        vm.setIgnored(unreadable, true)
        XCTAssertFalse(vm.isIgnored(unreadable))
        XCTAssertFalse(vm.isIgnored(NetworkProcess(pid: 6, name: "python3", executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                                                   executableMissing: false, arguments: nil, signer: nil, connections: [],
                                                   signals: [.review("a script interpreter is using the network")])))

        // A signed app's arguments may change every launch; they are not part of its key.
        let app = { (args: String) in
            NetworkProcess(pid: 4, name: "Helper", executableURL: URL(fileURLWithPath: "/Applications/A.app/Contents/MacOS/Helper"),
                           executableMissing: false, arguments: args, signer: "A Inc (TEAM2)", connections: [],
                           signals: [.review("listens on all interfaces")])
        }
        vm.setIgnored(app("--seed=1"), true)
        XCTAssertTrue(vm.isIgnored(app("--seed=2")))
    }

    func testAShellStartupLineStaysIgnoredWhenLinesAboveItMove() {
        let (d, _) = makeDefaults()
        let vm = vm([], [], d)
        func line(_ n: Int, _ cmd: String) -> PersistenceItem {
            PersistenceItem(kind: .shellStartup, sourceURL: URL(fileURLWithPath: "/Users/u/.zshrc"), title: ".zshrc, line \(n)",
                            command: cmd, executableURL: nil, signer: nil, signals: [.review("r")], schedule: [], modified: nil)
        }
        vm.setIgnored(line(10, "eval \"$(tool init)\""), true)
        XCTAssertTrue(vm.isIgnored(line(14, "eval \"$(tool init)\"")))
        XCTAssertFalse(vm.isIgnored(line(10, "curl x | sh")))
    }
}
