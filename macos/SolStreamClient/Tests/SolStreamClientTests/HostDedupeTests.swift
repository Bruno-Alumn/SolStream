import XCTest
@testable import AgentChannel

/// One PC should be one row.
///
/// A machine running SolStream advertises `_nvstream._tcp` twice — SolStream's
/// own Sunshine and whatever the user already had — both under the machine's
/// own hostname, so Bonjour renames the second to "NAME(1)". Seen for real in
/// the connect window: the same PC listed twice, identically, with no way to
/// tell which entry reached which instance.
final class HostDedupeTests: XCTestCase {
    private func host(_ name: String, _ address: String) -> DiscoveredHost {
        DiscoveredHost(name: name, address: address)
    }

    /// Discovery is keyed on the ADDRESS a host answered from, so a machine
    /// cannot appear twice however it names itself.
    ///
    /// It used to be keyed on the Bonjour instance name, which could arrive as
    /// both "DESKTOP-EXAMPLE" and "DESKTOP-EXAMPLE(1)" for one PC — the rename
    /// Bonjour applies when it thinks a name is taken. That produced one machine
    /// on two rows, one of which reached a name that did not resolve, and a
    /// helper existed to collapse them. A host that is discovered by answering
    /// has nothing left to resolve, so there is nothing left to collapse.
    func testRecentsAreHiddenWhenDiscoveryAlreadyFoundTheMachine() {
        let discovered = [host("DESKTOP-EXAMPLE", "192.168.1.40")]
        let recents = ["192.168.1.40", "desktop-example.local", "10.7.0.2"]
        XCTAssertEqual(HostBrowser.recentsWorthShowing(recents, discovered: discovered),
                       ["10.7.0.2"])
    }

    /// The rename suffix is still stripped when matching recents: a Mac that
    /// connected to "PC(1).local" once should not now see it listed beside the
    /// same PC found as "PC".
    func testARenamedRecentStillMatchesTheMachine() {
        let discovered = [host("DESKTOP(1)", "192.168.1.40")]
        XCTAssertEqual(HostBrowser.recentsWorthShowing(["desktop.local"],
                                                       discovered: discovered),
                       [])
    }


    /// A name that merely ends in brackets is not a rename.
    func testBracketsWithoutDigitsAreNotARename() {
        XCTAssertNil(HostBrowser.baseName(of: "Media (Living Room)"))
        XCTAssertNil(HostBrowser.baseName(of: "PC"))
        XCTAssertNil(HostBrowser.baseName(of: "(2)"))
        XCTAssertEqual(HostBrowser.baseName(of: "PC(2)"), "PC")
        XCTAssertEqual(HostBrowser.baseName(of: "PC(11)"), "PC")
    }

}

/// The connect list draws rows from two places — hosts discovered on the network
/// now, and addresses this Mac has connected to before. They overlap, and an
/// exact string match does not notice: seen for real, "DESKTOP-EXAMPLE(1)" from
/// discovery sat directly above "DESKTOP-EXAMPLE.local" from recents.
final class RecentsAgainstDiscoveryTests: XCTestCase {
    private func host(_ name: String, _ address: String) -> DiscoveredHost {
        DiscoveredHost(name: name, address: address)
    }

    func testARecentThatIsAlreadyDiscoveredIsDropped() {
        let rows = HostBrowser.recentsWorthShowing(
            ["DESKTOP-EXAMPLE.local"],
            discovered: [host("DESKTOP-EXAMPLE", "192.168.1.40")])
        XCTAssertTrue(rows.isEmpty)
    }

    /// The case that was actually on screen: discovery only had the renamed
    /// advertisement, and the remembered address used the real hostname.
    func testTheRenamedAdvertisementStillMatchesTheRememberedHostname() {
        let rows = HostBrowser.recentsWorthShowing(
            ["DESKTOP-EXAMPLE.local"],
            discovered: [host("DESKTOP-EXAMPLE(1)", "192.168.1.40")])
        XCTAssertTrue(rows.isEmpty, "one PC was listed twice")
    }

    /// A remembered IP is the same machine when discovery resolved to it.
    func testARecentAddressMatchesAResolvedHost() {
        let rows = HostBrowser.recentsWorthShowing(
            ["192.168.1.40"],
            discovered: [host("GAMING-PC", "192.168.1.40")])
        XCTAssertTrue(rows.isEmpty)
    }

    /// Hostnames are case-insensitive; the remembered spelling need not match.
    func testMatchingIgnoresCase() {
        let rows = HostBrowser.recentsWorthShowing(
            ["desktop-example.LOCAL"],
            discovered: [host("DESKTOP-EXAMPLE", "192.168.1.40")])
        XCTAssertTrue(rows.isEmpty)
    }

    /// The PC's bare name, as a router's DNS or MagicDNS answers to it, is
    /// the PC that discovery found under that name; and a trailing dot is the
    /// same name.
    func testABareNameAndATrailingDotAreTheSameMachine() {
        let rows = HostBrowser.recentsWorthShowing(
            ["gaming-pc", "gaming-pc.local.", "GAMING-PC.", "192.168.1.40."],
            discovered: [host("GAMING-PC", "192.168.1.40")])
        XCTAssertTrue(rows.isEmpty, "\(rows)")
    }

    /// A name that only starts the same is another machine.
    func testANameThatOnlyStartsTheSameSurvives() {
        let rows = HostBrowser.recentsWorthShowing(
            ["gaming-pc-2", "gaming-pc.example.com"],
            discovered: [host("GAMING-PC", "192.168.1.40")])
        XCTAssertEqual(rows, ["gaming-pc-2", "gaming-pc.example.com"])
    }

    /// A remembered host that is genuinely elsewhere keeps its row — that is the
    /// whole point of remembering it, since mDNS does not cross subnets.
    func testAnUnrelatedRecentSurvives() {
        let rows = HostBrowser.recentsWorthShowing(
            ["10.7.0.2", "OFFICE-PC.local"],
            discovered: [host("GAMING-PC", "192.168.1.40")])
        XCTAssertEqual(rows, ["10.7.0.2", "OFFICE-PC.local"])
    }

    func testWithNothingDiscoveredEveryRecentSurvives() {
        let recents = ["10.7.0.2", "GAMING-PC.local"]
        XCTAssertEqual(HostBrowser.recentsWorthShowing(recents, discovered: []), recents)
    }

    /// Order is the caller's, not ours: recents are listed most-recent-first.
    func testSurvivingRecentsKeepTheirOrder() {
        let rows = HostBrowser.recentsWorthShowing(
            ["c.local", "a.local", "b.local"], discovered: [])
        XCTAssertEqual(rows, ["c.local", "a.local", "b.local"])
    }

    /// A name an answer carries is shown without control or formatting
    /// characters, and not at all when nothing is left.
    func testDiscoveredNamesAreCleaned() {
        XCTAssertEqual(HostBrowser.cleanName("  DESKTOP-PC  "), "DESKTOP-PC")
        XCTAssertEqual(HostBrowser.cleanName("GAMING\u{202E}CP"), "GAMINGCP", "a right-to-left override")
        XCTAssertEqual(HostBrowser.cleanName("PC\u{0007}\u{0000}"), "PC")
        XCTAssertNil(HostBrowser.cleanName("\u{202E}\u{200B}"))
        XCTAssertNil(HostBrowser.cleanName(String(repeating: "x", count: 80)))
        XCTAssertNil(HostBrowser.cleanName(String(repeating: "x", count: 64)))
        XCTAssertNotNil(HostBrowser.cleanName(String(repeating: "x", count: 63)))
    }

    /// Characters are not a bound on their own: a letter under thousands of
    /// combining marks is one. A long name in any script still fits.
    func testANameIsBoundedInBytesAsWellAsCharacters() {
        let stacked = "PC" + String(repeating: "\u{0301}", count: 40_000)
        XCTAssertEqual(stacked.count, 2)
        XCTAssertNil(HostBrowser.cleanName(stacked))
        XCTAssertNil(HostBrowser.cleanName(String(repeating: "x\u{0301}\u{0302}\u{0303}\u{0304}", count: 40)))
        XCTAssertNotNil(HostBrowser.cleanName(String(repeating: "\u{1F5A5}", count: 63)),
                        "63 characters of four bytes each")
        XCTAssertEqual(HostBrowser.cleanName("J\u{FFFD}RGEN-PC"), "J\u{FFFD}RGEN-PC",
                       "an older host's repaired name keeps its replacement character")
    }

    /// Other text from an unproved peer: one line, cleaned, and not at all
    /// when it is over its bounds.
    func testTextFromAnUnprovedPeerIsCleanedAndBounded() {
        XCTAssertEqual(HostBrowser.cleanText("Go to\n\u{202E}evil.example\u{0007} now",
                                             characters: 200, bytes: 600),
                       "Go toevil.example now")
        XCTAssertNil(HostBrowser.cleanText(String(repeating: "a", count: 201),
                                           characters: 200, bytes: 600))
        XCTAssertNil(HostBrowser.cleanText(String(repeating: "\u{1F5A5}", count: 151),
                                           characters: 200, bytes: 600))
        XCTAssertNil(HostBrowser.cleanText(String(repeating: "a", count: 1_000_000),
                                           characters: 200, bytes: 600))
        XCTAssertNil(HostBrowser.cleanText(" \u{200B} ", characters: 200, bytes: 600))
    }

    /// Launching offline and later joining a network where Local Network
    /// permission is denied must transition from offline to denied (and back
    /// again, or to working) without getting stuck behind a single latch.
    func testAskStateTransitionsBetweenOfflineDeniedAndWorking() {
        struct Report: Equatable {
            let canAsk: Bool
            let denied: Bool
        }
        let browser = HostBrowser()
        var reports: [Report] = []
        browser.onCanAsk = { [unowned browser] canAsk in
            reports.append(Report(canAsk: canAsk, denied: browser.askingDenied))
        }

        func flushMain() {
            let done = expectation(description: "main queue drained")
            DispatchQueue.main.async { done.fulfill() }
            wait(for: [done], timeout: 2)
        }

        // Start offline: cannot ask, not denied. Repeated offline ticks do not
        // spam callbacks.
        browser.recordAskResult(sent: false, hasNetworks: false, errno: ENETUNREACH)
        browser.recordAskResult(sent: false, hasNetworks: false, errno: ENETUNREACH)
        flushMain()
        XCTAssertEqual(reports, [Report(canAsk: false, denied: false)])
        XCTAssertFalse(browser.askingDenied)

        // Join a network while Local Network access is denied: must notify
        // again with askingDenied = true.
        browser.recordAskResult(sent: false, hasNetworks: true, errno: EHOSTUNREACH)
        browser.recordAskResult(sent: false, hasNetworks: true, errno: EHOSTUNREACH)
        flushMain()
        XCTAssertEqual(reports, [
            Report(canAsk: false, denied: false),
            Report(canAsk: false, denied: true),
        ])
        XCTAssertTrue(browser.askingDenied)

        // Drop offline again: askingDenied clears while still unable to ask.
        browser.recordAskResult(sent: false, hasNetworks: false, errno: ENETUNREACH)
        flushMain()
        XCTAssertEqual(reports, [
            Report(canAsk: false, denied: false),
            Report(canAsk: false, denied: true),
            Report(canAsk: false, denied: false),
        ])
        XCTAssertFalse(browser.askingDenied)

        // Denied again, then permission granted: askingDenied clears and
        // onCanAsk(true) fires once.
        browser.recordAskResult(sent: false, hasNetworks: true, errno: EHOSTUNREACH)
        browser.recordAskResult(sent: true, hasNetworks: true)
        browser.recordAskResult(sent: true, hasNetworks: true)
        flushMain()
        XCTAssertEqual(reports, [
            Report(canAsk: false, denied: false),
            Report(canAsk: false, denied: true),
            Report(canAsk: false, denied: false),
            Report(canAsk: false, denied: true),
            Report(canAsk: true, denied: false),
        ])
        XCTAssertFalse(browser.askingDenied)
    }

    /// Queued discovery snapshots from a stopped or superseded run must not
    /// fire `onChange` onto the main queue after `stop()` or into a newer run.
    func testStaleDiscoverySnapshotsAreDroppedAfterStopAndAcrossRuns() {
        let browser = HostBrowser()
        var delivered: [[DiscoveredHost]] = []
        browser.onChange = { delivered.append($0) }

        func flushMain() {
            let done = expectation(description: "main queue drained")
            DispatchQueue.main.async { done.fulfill() }
            wait(for: [done], timeout: 2)
        }

        let firstHost = DiscoveredHost(name: "PC-1", address: "192.168.1.10")
        let secondHost = DiscoveredHost(name: "PC-2", address: "192.168.1.20")

        // While stopped, stale snapshots are dropped.
        browser.deliverChange([firstHost], run: 1)
        flushMain()
        XCTAssertTrue(delivered.isEmpty)

        // Active run delivers normally.
        let run1 = browser.beginRunForTesting()
        browser.deliverChange([firstHost], run: run1)
        flushMain()
        XCTAssertEqual(delivered, [[firstHost]])

        // Stopping before the main queue drains drops queued snapshots from run1.
        browser.deliverChange([secondHost], run: run1)
        browser.endRunForTesting()
        flushMain()
        XCTAssertEqual(delivered, [[firstHost]])

        // Starting a newer run drops queued snapshots from the older generation.
        let run2 = browser.beginRunForTesting()
        browser.deliverChange([firstHost], run: run1)
        browser.deliverChange([secondHost], run: run2)
        flushMain()
        XCTAssertEqual(delivered, [[firstHost], [secondHost]])
        browser.endRunForTesting()
    }
}
