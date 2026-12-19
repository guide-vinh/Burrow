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
        let vm = SecurityViewModel(
            scanPersistence: { items }, scanNetwork: { processes }, log: OperationLog(logURL: logURL))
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
}
