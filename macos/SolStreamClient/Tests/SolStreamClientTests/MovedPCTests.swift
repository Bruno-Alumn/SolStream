@testable import AgentChannel
import XCTest
@testable import SolStreamClient

/// Finding a launcher's PC at another address than the one it was kept with.
/// Discovery and the knock are stood in for: nothing here uses the network.
final class MovedPCTests: XCTestCase {
    private func wait(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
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
        let search = MovedPC(host: "192.168.1.20", name: "DESK", others: [], headStart: 0,
                             patience: 0.1, discover: { $0([other]); return {} },
                             isNamesake: { asked.append($0); return true },
                             reach: { _ in false }) { _ in XCTFail("the other PC") }
        wait(0.2)
        XCTAssertEqual(asked, ["192.168.1.30"])
        XCTAssertFalse(search.isRunning)
    }

    /// Found on the network at once, and told only when the kept address has
    /// had its time; discovery is stopped with it.
    func testFoundOnTheNetworkAfterTheHeadStart() {
        var found: [String] = []
        var stopped = 0
        let search = MovedPC(host: "192.168.1.20", name: "DESK", others: [],
                             headStart: 0.15, patience: 1,
                             discover: { tell in
                                 tell([DiscoveredHost(name: "DESK", address: "192.168.1.40")])
                                 return { stopped += 1 }
                             },
                             reach: { _ in false }) { found.append($0) }
        wait(0.05)
        XCTAssertEqual(found, [])
        wait(0.25)
        XCTAssertEqual(found, ["192.168.1.40"])
        XCTAssertFalse(search.isRunning)
        XCTAssertEqual(stopped, 1)
    }

    /// Away from home: no name answers, and its Tailscale address does.
    func testFoundAtAnotherAddressItIsPairedAt() {
        var found: [String] = []
        let search = MovedPC(host: "192.168.1.20", name: nil,
                             others: ["192.168.1.20", "192.168.7.7", "100.101.102.103"],
                             headStart: 0, patience: 1,
                             discover: { _ in XCTFail("no name to look for"); return {} },
                             reach: {
                                 XCTAssertNotEqual($0, "192.168.1.20", "already being tried")
                                 return $0 == "100.101.102.103"
                             }) { found.append($0) }
        wait(0.3)
        XCTAssertEqual(found, ["100.101.102.103"])
        XCTAssertFalse(search.isRunning)
    }

    func testNotFoundIsToldOnceItIsOver() {
        var notFound = 0
        let search = MovedPC(host: "192.168.1.20", name: "DESK", others: ["192.168.1.21"],
                             headStart: 0, patience: 0.15, discover: { _ in {} },
                             reach: { _ in false }) { _ in XCTFail("nothing is there") }
        search.onNotFound = { notFound += 1 }
        XCTAssertTrue(search.isRunning)
        wait(0.35)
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
