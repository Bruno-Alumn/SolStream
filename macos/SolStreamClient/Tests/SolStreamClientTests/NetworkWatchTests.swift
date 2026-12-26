import XCTest
@testable import AgentChannel

final class NetworkWatchTests: XCTestCase {
    private final class Held {}

    private func wait(_ seconds: Double, until ready: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return ready()
    }

    /// Watched each time a PC goes away: nothing of it may stay.
    func testAStoppedWatchIsLetGoOf() {
        let queue = DispatchQueue(label: "watch")
        weak var held: Held?
        for _ in 0..<20 {
            autoreleasepool {
                let object = Held()
                held = object
                let stop = queue.sync {
                    NetworkWatch.start(queue) { _ in withExtendedLifetime(object) {} }
                }
                queue.sync { stop() }
            }
        }
        XCTAssertTrue(wait(5) { queue.sync {}; return held == nil })
    }

    /// An address given to an interface that is not the way out, as Tailscale's
    /// is when it is switched on. It takes administrator rights to give one, so
    /// only on GitHub's runner.
    func testAnAddressThatComesAndGoesIsTold() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                          "needs administrator rights")
        let queue = DispatchQueue(label: "watch")
        var told = 0
        let stop = queue.sync { NetworkWatch.watchAddresses(queue) { told += 1 } }
        defer { queue.sync { stop() } }
        func alias(_ how: String) throws {
            let ifconfig = Process()
            ifconfig.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            ifconfig.arguments = ["-n", "/sbin/ifconfig", "lo0", how, "127.0.0.77"]
            try ifconfig.run()
            ifconfig.waitUntilExit()
            XCTAssertEqual(ifconfig.terminationStatus, 0)
        }
        try alias("alias")
        XCTAssertTrue(wait(5) { queue.sync { told } > 0 }, "not told of the address")
        _ = wait(1) { false }
        let before = queue.sync { told }
        try alias("-alias")
        XCTAssertTrue(wait(5) { queue.sync { told } > before }, "not told that it went")
    }
}
