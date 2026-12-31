import XCTest
@testable import SolStreamClient

/// A launcher clicked while the PC sleeps wakes it, tries the connection again
/// every few seconds, says so after a minute, and keeps trying slowly.
final class LaunchWakeTests: XCTestCase {
    func testRetriesForAMinuteThenSaysSoThenKeepsTryingSlowly() {
        XCTAssertEqual(LaunchWake.step(elapsed: LaunchWake.retryEvery, saidSo: false, tick: 1), .retry)
        XCTAssertEqual(LaunchWake.step(elapsed: LaunchWake.wait - 1, saidSo: false, tick: 11), .retry)
        XCTAssertEqual(LaunchWake.step(elapsed: LaunchWake.wait, saidSo: false, tick: 12), .sayNotWoken)
        XCTAssertLessThan(LaunchWake.retryEvery, LaunchWake.wait)
        // Said once; then every half minute, so a PC that wakes late is found.
        let later = (13...24).map { LaunchWake.step(elapsed: LaunchWake.wait + 5, saidSo: true, tick: $0) }
        XCTAssertEqual(later.filter { $0 == .retry }.count, 2)
        XCTAssertFalse(later.contains(.sayNotWoken))
    }

    func testSaysWhatIsHappeningAndWhatToCheck() {
        let waking = LaunchWake.waking("gaming-pc", app: "Excel")
        XCTAssertTrue(waking.contains("Waking gaming-pc"))
        XCTAssertTrue(waking.contains("Excel"))
        XCTAssertEqual(LaunchWake.waking("gaming-pc"),
                       "Waking gaming-pc… This can take up to a minute.")
        let notWoken = LaunchWake.notWoken("gaming-pc")
        XCTAssertTrue(notWoken.contains("Wake-on-LAN"))
        XCTAssertTrue(notWoken.contains("signed in"))
        // Away from the PC's network: not that it is asleep, which nothing
        // here knows, and only what goes on happening.
        let elsewhere = LaunchWake.otherNetwork("gaming-pc")
        XCTAssertTrue(elsewhere.hasPrefix("gaming-pc isn't answering"))
        XCTAssertTrue(elsewhere.contains("Wake can't reach it"))
        XCTAssertTrue(elsewhere.contains("keeps trying"))
        XCTAssertFalse(elsewhere.contains("asleep"))
    }

    /// A wake the Connect window sent a while ago: the minute is counted from
    /// then, not from when the list took it over.
    func testTheMinuteRunsFromTheWake() {
        let sent = Date().addingTimeInterval(-LaunchWake.wait)
        let call = WakeCall([], again: [], clock: { sent }) { _ in true }
        let said = expectation(description: "says it hasn't woken")
        let wake = LaunchWake(call, retry: { XCTFail("still within the minute") },
                              notWoken: said.fulfill)
        wait(for: [said], timeout: LaunchWake.retryEvery + 5)
        wake.stop()
    }

    func testStopsWhenTold() {
        weak var call: WakeCall?
        let wake: LaunchWake = {
            let made = WakeCall([]) { _ in true }
            call = made
            return LaunchWake(made, retry: {}, notWoken: {})
        }()
        XCTAssertTrue(wake.isRunning)
        XCTAssertNotNil(call, "the wake is sent again meanwhile")
        wake.stop()
        XCTAssertFalse(wake.isRunning)
        XCTAssertNil(call)
    }
}

import Network
@testable import AgentChannel

/// Only a PC that does not answer at all is woken: one that refused is
/// awake, and a name that did not resolve is not a PC to wake.
final class MightBeAsleepTests: XCTestCase {
    func testWakesOnlyWhatLooksAsleep() {
        XCTAssertTrue(AgentConnection.mightBeAsleep(.posix(.ETIMEDOUT)))
        XCTAssertTrue(AgentConnection.mightBeAsleep(.posix(.EHOSTDOWN)))
        XCTAssertTrue(AgentConnection.mightBeAsleep(.posix(.EHOSTUNREACH)))
        XCTAssertFalse(AgentConnection.mightBeAsleep(.posix(.ECONNREFUSED)))
        XCTAssertFalse(AgentConnection.mightBeAsleep(.posix(.ENETUNREACH)))
        XCTAssertFalse(AgentConnection.mightBeAsleep(.dns(-65554)))
    }
}
