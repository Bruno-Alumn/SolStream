@testable import AgentChannel
import XCTest
@testable import SolStreamClient

/// Finding a launcher's PC at another address than the one it was kept with.
/// Discovery and the knock are stood in for: nothing here uses the network.
final class MovedPCTests: XCTestCase {
    /// The main queue's turn, for something that is not to come.
    private func wait(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func wait(until done: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !done(), Date() < end { wait(0.01) }
    }

    /// Time that passes when told to: a slow machine cannot run ahead of it.
    private final class Clock {
        private var now: TimeInterval = 0
        private var due: [(at: TimeInterval, run: () -> Void)] = []

        func after(_ seconds: TimeInterval, _ run: @escaping () -> Void) {
            due.append((now + seconds, run))
        }

        func pass(_ seconds: TimeInterval) {
            now += seconds
            let ready = due.filter { $0.at <= now }.sorted { $0.at < $1.at }
            due.removeAll { $0.at <= now }
            ready.forEach { $0.run() }
        }
    }

    func testMatchesByNameAndNotTheKeptAddress() {
        let desk = DiscoveredHost(name: "DESK", address: "192.168.1.40")
        let other = DiscoveredHost(name: "LAPTOP", address: "192.168.1.41")
        XCTAssertEqual(MovedPC.match([other, desk], name: "desk", not: "192.168.1.20"), "192.168.1.40")
        XCTAssertNil(MovedPC.match([other], name: "DESK", not: "192.168.1.20"))
        XCTAssertNil(MovedPC.match([desk], name: "DESK", not: "192.168.1.40"),
                     "still there, and only slow")
        XCTAssertNil(MovedPC.match([desk, DiscoveredHost(name: "DESK", address: "192.168.1.20")],
                                   name: "DESK", not: "192.168.1.20"), "at both: the kept one")
    }

    /// Two PCs by one name: the other one is never where this one went.
    func testANamesakeIsNotIt() {
        let other = DiscoveredHost(name: "DESK", address: "192.168.1.30")
        let desk = DiscoveredHost(name: "DESK", address: "192.168.1.40")
        XCTAssertEqual(MovedPC.match([other, desk], name: "DESK", not: "192.168.1.20",
                                     isNamesake: { $0 == "192.168.1.30" }), "192.168.1.40")
        XCTAssertNil(MovedPC.match([other], name: "DESK", not: "192.168.1.20",
                                   isNamesake: { $0 == "192.168.1.30" }))
        var asked: [String] = []
        let clock = Clock()
        let search = MovedPC(host: "192.168.1.20", name: "DESK", others: [], headStart: 0,
                             patience: 4, after: clock.after, discover: { $0([other]); return {} },
                             isNamesake: { asked.append($0); return true },
                             reach: { _ in false }) { _ in XCTFail("the other PC") }
        clock.pass(5)
        XCTAssertEqual(asked, ["192.168.1.30"])
        XCTAssertFalse(search.isRunning)
    }

    /// Found on the network at once, and told only when the kept address has
    /// had its time; discovery is stopped with it.
    func testFoundOnTheNetworkAfterTheHeadStart() {
        var found: [String] = []
        var stopped = 0
        let clock = Clock()
        let search = MovedPC(host: "192.168.1.20", name: "DESK", others: [],
                             headStart: 1.5, patience: 4, after: clock.after,
                             discover: { tell in
                                 tell([DiscoveredHost(name: "DESK", address: "192.168.1.40")])
                                 return { stopped += 1 }
                             },
                             reach: { _ in false }) { found.append($0) }
        clock.pass(1.4)
        XCTAssertEqual(found, [])
        clock.pass(0.2)
        XCTAssertEqual(found, ["192.168.1.40"])
        XCTAssertFalse(search.isRunning)
        XCTAssertEqual(stopped, 1)
    }

    /// Away from home: no name answers, and its Tailscale address does.
    func testFoundAtAnotherAddressItIsPairedAt() {
        var found: [String] = []
        let clock = Clock()
        let search = MovedPC(host: "192.168.1.20", name: nil,
                             others: ["192.168.1.20", "192.168.7.7", "100.101.102.103"],
                             headStart: 0, patience: 4, after: clock.after,
                             discover: { _ in XCTFail("no name to look for"); return {} },
                             reach: {
                                 XCTAssertNotEqual($0, "192.168.1.20", "already being tried")
                                 return $0 == "100.101.102.103"
                             }) { found.append($0) }
        clock.pass(0)
        wait { !found.isEmpty }
        XCTAssertEqual(found, ["100.101.102.103"])
        XCTAssertFalse(search.isRunning)
    }

    func testNotFoundIsToldOnceItIsOver() {
        var notFound = 0
        let clock = Clock()
        let search = MovedPC(host: "192.168.1.20", name: "DESK", others: ["192.168.1.21"],
                             headStart: 0, patience: 4, after: clock.after, discover: { _ in {} },
                             reach: { _ in false }) { _ in XCTFail("nothing is there") }
        search.onNotFound = { notFound += 1 }
        clock.pass(3.9)
        XCTAssertTrue(search.isRunning)
        XCTAssertEqual(notFound, 0)
        clock.pass(0.2)
        XCTAssertEqual(notFound, 1)
        XCTAssertFalse(search.isRunning)
    }

    /// Stopped, as when the kept address answers: neither is told.
    func testStoppedTellsNothing() {
        let search = MovedPC(host: "192.168.1.20", name: nil, others: ["192.168.1.21"],
                             headStart: 0.05, patience: 0.1, discover: { _ in {} },
                             reach: { _ in true }) { _ in XCTFail("stopped") }
        search.onNotFound = { XCTFail("stopped") }
        search.stop()
        wait(0.25)
        XCTAssertFalse(search.isRunning)
    }
}
