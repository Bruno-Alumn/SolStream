import CryptoKit
import Network
import XCTest
import SolStreamLogging
@testable import SolStreamClient
@testable import AgentChannel
@testable import MediaSession

/// Coming back to a host that is still holding this Mac's last connection, over
/// a real socket. A stand-in host on IPv6 loopback turns the Mac away, offers
/// it a takeover, and plays auth v2 and the channel keys the way the agent
/// does.
///
/// AgentReconnectTests decides each case on paper. These check that the
/// connection acts on the decision: that it knocks again or stops, says it is
/// waiting or that it has failed, and sends nothing while a takeover is out --
/// the host reads exactly one line then, and a request read in its place is
/// never answered.
final class AgentReconnectLoopbackTests: XCTestCase {

    /// Holds the tokens and the client id, so no test reads or writes the
    /// person's own.
    private var folder: URL!
    private var suite: String!
    /// The id every connection made in a test sends.
    private var clientID: String!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // A network that is there and stays as it is: this Mac's own changes
        // as a virtual machine starts, which cuts the timed backoffs short.
        AgentConnection.watchPathOverride = { queue, told in
            queue.async { told(true) }
            return {}
        }
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstream-reconnect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        TokenStore.directoryOverride = folder
        TokenStore.namesDefaults = try XCTUnwrap(
            UserDefaults(suiteName: folder.appendingPathComponent("names").path))
        // A path, not a name: a named suite leaves its plist behind in
        // ~/Library/Preferences after every run, even once emptied.
        suite = folder.appendingPathComponent("defaults").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        AgentConnection.clientIDDefaultsOverride = defaults
        clientID = AgentConnection.clientID(in: defaults)
    }

    override func tearDown() {
        AgentConnection.watchPathOverride = nil
        AgentConnection.busyTimingOverride = nil
        AgentConnection.clientIDDefaultsOverride = nil
        TokenStore.directoryOverride = nil
        TokenStore.namesDefaults = .solStream
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private static let token = "00112233445566778899aabbccddeeff"

    // MARK: - A host that predates the takeover

    /// The host has not noticed the Mac's last connection is dead, and turns
    /// it away twice before it does.
    func testABusyFromAnOlderHostOnAReconnectIsWaitedOut() throws {
        let lose = DispatchSemaphore(value: 0)
        let host = ScriptedHost { index, connection in
            switch index {
            case 0:
                connection.greetWithoutAuth()
                _ = lose.wait(timeout: .now() + 10)
                connection.close()
            case 1, 2:
                connection.send(ScriptedHost.busy())
                Thread.sleep(forTimeInterval: 0.2)
                connection.close()
            default:
                connection.greetWithoutAuth()
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let states = StateRecord(agent)
        connectAndWaitForGreeting(agent)

        let back = expectation(description: "reconnected")
        agent.onReconnected = { back.fulfill() }
        lose.signal()
        wait(for: [back], timeout: 30)
        XCTAssertEqual(states.failures, [], "a busy from an older host on a reconnect is not final")
        XCTAssertFalse(states.waits.isEmpty, "the wait is said")
        XCTAssertEqual(host.connections, 4)
    }

    func testABusyFromAnOlderHostOnAFirstConnectionIsFinal() throws {
        let host = ScriptedHost { _, connection in
            connection.send(ScriptedHost.busy())
            Thread.sleep(forTimeInterval: 0.3)
            connection.close()
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let states = StateRecord(agent)
        let failed = expectation(description: "failed")
        states.onFailure = { _ in failed.fulfill() }
        agent.connect()
        wait(for: [failed], timeout: 5)
        XCTAssertEqual(states.failures, [ScriptedHost.anotherMac],
                       "the host's own words, as a Mac that predates the takeover shows them")
        XCTAssertFalse(agent.willReconnect)
        Thread.sleep(forTimeInterval: 3)
        XCTAssertEqual(host.connections, 1, "no second knock")
    }

    /// A `busy` comes before anything is proved, and its words are shown as
    /// SolStream's own: with formatting characters taken out, and replaced
    /// by this Mac's wording when they run on.
    func testABusyMessageIsCleanedAndAnOverlongOneIsNotShown() throws {
        let long = String(repeating: "Type your pairing token at example.invalid. ", count: 2000)
        let host = ScriptedHost { index, connection in
            let fields: [String: Any] = [
                "type": "busy",
                "message": index == 0 ? "TEST-PC is\n\u{202E}busy\u{0007}." : long,
            ]
            let line = try! JSONSerialization.data(withJSONObject: fields)
            connection.send(String(decoding: line, as: UTF8.self))
            Thread.sleep(forTimeInterval: 0.3)
            connection.close()
        }
        let port = try host.start()
        defer { host.stop() }
        var said: [String] = []
        for _ in 0..<2 {
            let agent = AgentConnection(host: "::1", port: port)
            defer { agent.disconnect() }
            let states = StateRecord(agent)
            let failed = expectation(description: "failed")
            states.onFailure = { _ in failed.fulfill() }
            agent.connect()
            wait(for: [failed], timeout: 5)
            said += states.failures
        }
        XCTAssertEqual(said, ["TEST-PC isbusy.", "::1 is already streaming to another Mac."])
    }

    // MARK: - A host that will not go on in the clear

    /// The host took the token but refused because the channel was not
    /// sealed: the token was right, so it is kept, and the failure is said.
    func testARefusalToGoOnInTheClearKeepsTheToken() throws {
        let host = ScriptedHost { _, connection in
            let challenge = ScriptedHost.randomHex(32)
            connection.send(#"{"type":"hello","version":2,"host":"TEST-PC","needsAuth":true,"#
                            + #""challenge":"\#(challenge)","channelCrypto":2}"#)
            _ = connection.readLine(timeout: 5)
            connection.send(#"{"type":"auth","ok":false,"reason":"seal","#
                            + #""message":"this host only accepts an encrypted channel"}"#)
            Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start()
        defer { host.stop() }
        TokenStore.set(Self.token, for: "::1")
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let states = StateRecord(agent)
        let failed = expectation(description: "failed")
        states.onFailure = { _ in failed.fulfill() }
        agent.connect()
        wait(for: [failed], timeout: 5)
        XCTAssertEqual(TokenStore.token(for: "::1"), Self.token, "a token that works was forgotten")
        XCTAssertTrue(states.failures.first?.contains("could not agree a key") == true)
    }

    // MARK: - A host that offers a takeover

    /// The host offers the session back and this Mac asks for it. A request
    /// made before the host answers must wait for the answer: then the auth
    /// proof, and only then the request, sealed.
    func testATakeoverHoldsEveryRequestUntilTheHostAnswers() throws {
        let lose = DispatchSemaphore(value: 0)
        let asked = DispatchSemaphore(value: 0)
        let answer = DispatchSemaphore(value: 0)
        let seen = Observations()
        let host = ScriptedHost { index, connection in
            switch index {
            case 0:
                guard let greeting = connection.greetAndAuthenticate(token: Self.token) else { return }
                seen.set("firstAuthClient", greeting.auth["client"])
                _ = lose.wait(timeout: .now() + 10)
                connection.close()
            case 1:
                let challenge = ScriptedHost.randomHex(32)
                seen.set("challenge", challenge)
                connection.send(ScriptedHost.busy(offering: challenge))
                seen.set("takeover", ScriptedHost.json(connection.readLine(timeout: 5)))
                asked.signal()
                _ = answer.wait(timeout: .now() + 10)
                // Long enough for a request that was not held to have arrived.
                Thread.sleep(forTimeInterval: 0.8)
                seen.set("bytesBeforeAnswer", connection.buffered.count)
                guard let greeting = connection.greetAndAuthenticate(token: Self.token) else { return }
                seen.set("secondAuthClient", greeting.auth["client"])
                guard connection.readRecord(timeout: 3) != nil else { return }
                seen.set("sealedRequest", true)
                connection.sendRecord(ScriptedHost.windows, sealedBy: greeting.channel)
            default:
                seen.set("unexpected", index)
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let states = StateRecord(agent)
        connectAndWaitForGreeting(agent)

        let back = expectation(description: "reconnected")
        agent.onReconnected = { back.fulfill() }
        lose.signal()
        XCTAssertEqual(asked.wait(timeout: .now() + 10), .success, "no takeover was asked for")

        let answered = expectation(description: "windows answered")
        var titles: [String] = []
        agent.windows { windows in
            titles = windows?.map(\.title) ?? []
            answered.fulfill()
        }
        answer.signal()
        wait(for: [back, answered], timeout: 10)

        let takeover = try XCTUnwrap(seen.get("takeover") as? [String: Any])
        XCTAssertEqual(takeover["cmd"] as? String, "takeover")
        XCTAssertEqual(takeover["client"] as? String, clientID)
        let challenge = try XCTUnwrap(seen.get("challenge") as? String)
        let nonce = try XCTUnwrap(Data(smtHex: takeover["cnonce"] as? String ?? ""))
        let proof = try XCTUnwrap(AgentConnection.takeoverProof(
            token: Self.token, challenge: challenge, clientNonce: nonce, clientID: clientID))
        XCTAssertEqual(takeover["proof"] as? String, proof.smtHex)
        XCTAssertEqual(seen.get("bytesBeforeAnswer") as? Int, 0,
                       "nothing may follow the takeover until it is answered")
        XCTAssertEqual(seen.get("sealedRequest") as? Bool, true,
                       "the held request went after the auth, sealed")
        XCTAssertEqual(titles, ["Notepad"], "and was answered")
        XCTAssertEqual(seen.get("firstAuthClient") as? String, clientID)
        XCTAssertEqual(seen.get("secondAuthClient") as? String, clientID)
        XCTAssertNil(seen.get("unexpected"))
        XCTAssertEqual(states.failures, [])
    }

    /// A host that knows connections by name is told which one is asking: the
    /// name the last session's auth line gave, under the proof that covers it.
    /// One that does not say so is asked exactly as before, and another
    /// connection of this same Mac goes by another name.
    func testATakeoverNamesTheConnectionOnlyToAHostThatTakesOne() throws {
        let lose = DispatchSemaphore(value: 0)
        let seen = Observations()
        let host = ScriptedHost { index, connection in
            if index > 0 {
                let names = index == 1
                let challenge = ScriptedHost.randomHex(32)
                connection.send(ScriptedHost.busy(offering: challenge, namingConnections: names))
                seen.set("challenge\(index)", challenge)
                seen.set("takeover\(index)", ScriptedHost.json(connection.readLine(timeout: 5)))
            }
            guard let greeting = connection.greetAndAuthenticate(token: Self.token) else { return }
            seen.set("auth\(index)", greeting.auth["session"])
            if index == 0 {
                _ = lose.wait(timeout: .now() + 10)
                connection.close()
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)
        let back = expectation(description: "reconnected")
        agent.onReconnected = { back.fulfill() }
        lose.signal()
        wait(for: [back], timeout: 10)

        let session = try XCTUnwrap(seen.get("auth0") as? String)
        XCTAssertTrue(AgentConnection.isClientID(session), session)
        XCTAssertNotEqual(session, clientID)
        XCTAssertEqual(seen.get("auth1") as? String, session, "one connection, one name")
        let named = try XCTUnwrap(seen.get("takeover1") as? [String: Any])
        XCTAssertEqual(named["session"] as? String, session)
        XCTAssertEqual(named["proof"] as? String, try proof(for: named, at: 1, seen, session))

        let second = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { second.disconnect() }
        connectAndWaitForGreeting(second)
        let unnamed = try XCTUnwrap(seen.get("takeover2") as? [String: Any])
        XCTAssertNil(unnamed["session"], "a host that predates the name was sent one to check")
        XCTAssertEqual(unnamed["proof"] as? String, try proof(for: unnamed, at: 2, seen, nil))
        let other = try XCTUnwrap(seen.get("auth2") as? String)
        XCTAssertNotEqual(other, session, "two connections by the same name")
    }

    /// What `request`, the `index`th connection's, ought to have proved.
    private func proof(for request: [String: Any], at index: Int, _ seen: Observations,
                       _ session: String?) throws -> String {
        let challenge = try XCTUnwrap(seen.get("challenge\(index)") as? String)
        let nonce = try XCTUnwrap(Data(smtHex: request["cnonce"] as? String ?? ""))
        return try XCTUnwrap(AgentConnection.takeoverProof(
            token: Self.token, challenge: challenge, clientNonce: nonce, clientID: clientID,
            sessionID: session)).smtHex
    }

    /// A request made before the connection is greeted -- a clipboard poll
    /// in the moment after a reconnect -- is held until the host has said
    /// whether it wants a token, not sent in the clear ahead of the greeting.
    /// Held, it also cannot stand in a takeover's way.
    func testARequestMadeBeforeTheGreetingWaitsForIt() throws {
        let seen = Observations()
        let host = ScriptedHost { _, connection in
            seen.set("beforeGreeting", connection.readLine(timeout: 1))
            connection.greetWithoutAuth()
            seen.set("afterGreeting", ScriptedHost.json(connection.readLine(timeout: 5)))
            connection.send(ScriptedHost.windows)
            Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let answered = expectation(description: "windows answered")
        var titles: [String]?, apps: [String?]?
        agent.connect()
        agent.windows { windows in
            titles = windows?.map(\.title)
            apps = windows?.map(\.appPath)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 8)
        XCTAssertNil(seen.get("beforeGreeting"), "a request went out before the greeting")
        let after = try XCTUnwrap(seen.get("afterGreeting") as? [String: Any])
        XCTAssertEqual(after["cmd"] as? String, "windows")
        XCTAssertEqual(titles, ["Notepad"])
        XCTAssertEqual(apps, [#"C:\Notepad.lnk"#], "whose window it is, as the host says")
    }

    /// A PC paired at one address, greeting from another under the same name
    /// -- its router gave it a new one -- is proved the same token without
    /// asking, and the token is kept for the new address once the PC has
    /// proved it too.
    func testAPairedPCAtANewAddressIsKnownByName() throws {
        TokenStore.set(Self.token, for: "old-address.invalid")
        TokenStore.setName("TEST-PC", for: "old-address.invalid")
        let host = ScriptedHost { _, connection in
            guard connection.greetAndAuthenticate(token: Self.token) != nil else { return }
            Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let record = StateRecord(agent)
        let shown = expectation(description: "displays")
        agent.onDisplays = { _ in shown.fulfill() }
        agent.connect()
        wait(for: [shown], timeout: 8)
        agent.onDisplays = nil
        XCTAssertFalse(record.states.contains { if case .needsToken = $0 { return true }; return false },
                       "asked for a token it holds for this PC: \(record.states)")
        XCTAssertEqual(TokenStore.token(for: "::1"), Self.token)
        XCTAssertEqual(TokenStore.token(forPCNamed: "test-pc"), Self.token)
    }

    /// Another PC by the same name, holding another token: it is asked for,
    /// as an unpaired PC is -- not "the token was wrong" -- and the stored
    /// one is left where it is.
    func testATokenFoundByNameThatIsRefusedAsksWithoutBlame() throws {
        TokenStore.set(Self.token, for: "old-address.invalid")
        TokenStore.setName("TEST-PC", for: "old-address.invalid")
        let host = ScriptedHost { _, connection in
            connection.send(#"{"type":"hello","version":2,"host":"TEST-PC","needsAuth":true,"#
                            + #""challenge":"\#(ScriptedHost.randomHex(32))","channelCrypto":2}"#)
            _ = connection.readLine(timeout: 5)
            connection.send(#"{"type":"auth","ok":false}"#)
            Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        var asked: Bool?
        let askedForToken = expectation(description: "asked for a token")
        agent.onState = { state in
            if case .needsToken(_, let rejected) = state, asked == nil {
                asked = rejected
                askedForToken.fulfill()
            }
        }
        agent.connect()
        wait(for: [askedForToken], timeout: 8)
        XCTAssertEqual(asked, false)
        XCTAssertEqual(TokenStore.token(for: "old-address.invalid"), Self.token)
        XCTAssertNil(TokenStore.token(for: "::1"))
    }

    // MARK: - A refusal of the token stored for the address

    private static let otherToken = "ffeeddccbbaa99887766554433221100"

    /// Greets as TEST-PC and refuses `refusals` proofs, one after another.
    private func refusingHost(_ refusals: Int) -> ScriptedHost {
        ScriptedHost { _, connection in
            connection.send(Self.helloAskingForAToken)
            for _ in 0..<refusals {
                guard connection.readLine(timeout: 5) != nil else { return }
                connection.send(#"{"type":"auth","ok":false}"#)
            }
            Thread.sleep(forTimeInterval: 1)
        }
    }

    /// What `agent` asks as it connects, answering each question but the last
    /// with the next of `typed`.
    private func asks(of agent: AgentConnection, typing typed: [String] = []) -> [String] {
        var asks: [String] = []
        let all = expectation(description: "asked \(typed.count + 1) time(s)")
        agent.onState = { state in
            guard case .needsToken(let name, let rejected) = state else { return }
            asks.append("\(name) \(rejected)")
            if asks.count <= typed.count {
                agent.supplyToken(typed[asks.count - 1])
            } else if asks.count == typed.count + 1 {
                all.fulfill()
            }
        }
        agent.connect()
        wait(for: [all], timeout: 8)
        return asks
    }

    /// The address now belongs to another PC: its refusal says nothing about
    /// the pairing stored there, which is kept, and nobody is told a token
    /// they never typed was wrong. A wrong one typed after that is said to
    /// be, even when it is the stored one, and still costs the pairing nothing.
    func testAnotherPCAtAReusedAddressKeepsThePairingStoredThere() throws {
        TokenStore.set(Self.token, for: "::1")
        TokenStore.setName("OFFICE-PC", for: "::1")
        let host = refusingHost(3)
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        XCTAssertEqual(asks(of: agent, typing: [Self.otherToken, Self.token]),
                       ["TEST-PC false", "TEST-PC true", "TEST-PC true"])
        XCTAssertEqual(TokenStore.token(for: "::1"), Self.token)
        XCTAssertEqual(TokenStore.name(for: "::1"), "OFFICE-PC")
    }

    /// The same PC refusing is a pairing made again on it: forgotten, and
    /// said, as is one from before names were recorded.
    func testTheSamePCRefusingForgetsThePairing() throws {
        for name in ["test-pc", nil] {
            TokenStore.set(Self.token, for: "::1")
            if let name { TokenStore.setName(name, for: "::1") }
            let host = refusingHost(1)
            let port = try host.start()
            defer { host.stop() }
            let agent = AgentConnection(host: "::1", port: port)
            defer { agent.disconnect() }
            XCTAssertEqual(asks(of: agent).map { $0.hasSuffix("true") }, [true])
            XCTAssertNil(TokenStore.token(for: "::1"))
            XCTAssertNil(TokenStore.name(for: "::1"))
        }
    }

    /// The PC now at the address is itself paired, at another one: its own
    /// token is proved on the same connection, without asking.
    func testAnotherPCAtAReusedAddressIsKnownByName() throws {
        TokenStore.set(Self.otherToken, for: "::1")
        TokenStore.setName("OFFICE-PC", for: "::1")
        TokenStore.set(Self.token, for: "old-address.invalid")
        TokenStore.setName("TEST-PC", for: "old-address.invalid")
        let host = ScriptedHost { _, connection in
            _ = connection.greetAndAuthenticate(token: Self.token, refusingFirst: true)
            Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let record = StateRecord(agent)
        let shown = expectation(description: "displays")
        agent.onDisplays = { _ in shown.fulfill() }
        agent.connect()
        wait(for: [shown], timeout: 8)
        agent.onDisplays = nil
        XCTAssertFalse(record.states.contains { if case .needsToken = $0 { return true }; return false },
                       "asked for a token it holds for this PC: \(record.states)")
        XCTAssertEqual(TokenStore.token(for: "::1"), Self.token)
        XCTAssertEqual(TokenStore.name(for: "::1"), "TEST-PC")
    }

    /// Something on the network that asks for no token -- and calls itself
    /// "localhost" in its greeting -- is refused, and nothing is asked of it:
    /// the address dialled decides, and only this machine's own loopback may
    /// go without a token.
    func testAHostOnTheNetworkThatAsksForNoTokenIsRefused() throws {
        // Not loopback to the rule, and out of the network's reach all the same:
        // the loopback interface's own address beside ::1.
        let address = "fe80::1%lo0"
        let seen = Observations()
        let host = ScriptedHost { _, connection in
            connection.send(#"{"type":"hello","version":2,"host":"localhost","needsAuth":false}"#)
            connection.send(ScriptedHost.displays)
            seen.set("asked", connection.readLine(timeout: 2))
        }
        let port = try host.start(on: NWEndpoint.Host(address))
        defer { host.stop() }
        let agent = AgentConnection(host: address, port: port)
        defer { agent.disconnect() }
        let record = StateRecord(agent)
        let refused = expectation(description: "refused")
        record.onFailure = { _ in refused.fulfill() }
        agent.connect()
        agent.windows { _ in }
        wait(for: [refused], timeout: 8)
        XCTAssertTrue(record.failures.first?.contains("didn't ask for a pairing token") == true,
                      "\(record.failures)")
        XCTAssertTrue(record.failures.first?.hasPrefix(address) == true,
                      "named by the greeting, not the address: \(record.failures)")
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertNil(seen.get("asked"), "a request reached a host that asked for no token")
    }

    // MARK: - An auth reply nobody asked for, or one that seals nothing

    private static let helloAskingForAToken =
        #"{"type":"hello","version":2,"host":"TEST-PC","needsAuth":true,"#
        + #""challenge":"\#(String(repeating: "ab", count: 32))","channelCrypto":2}"#

    /// Connect to a host whose script forges its way towards a session, with
    /// a request already asked: the connection must fail for good, with no
    /// session and no display list, and `finished` is the script saying it
    /// has read whatever the Mac sent after the forgery.
    private func connectExpectingRefusal(_ agent: AgentConnection,
                                         finished: DispatchSemaphore,
                                         file: StaticString = #filePath,
                                         line: UInt = #line) -> StateRecord {
        let record = StateRecord(agent)
        let refused = expectation(description: "refused")
        record.onFailure = { _ in refused.fulfill() }
        var listed = false
        agent.onDisplays = { _ in listed = true }
        agent.connect()
        // What a clipboard poll or the picker has waiting: held for the
        // handshake, and released in the clear by a forged acceptance.
        agent.windows { _ in }
        wait(for: [refused], timeout: 8)
        XCTAssertEqual(finished.wait(timeout: .now() + 8), .success, file: file, line: line)
        // The main queue's turn, for a display list on its way here.
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(listed, "the forged greeting's displays were taken", file: file, line: line)
        XCTAssertFalse(agent.isSessionUp, file: file, line: line)
        XCTAssertFalse(agent.willReconnect, "final, as an impersonation is", file: file, line: line)
        return record
    }

    /// A PC not paired yet, or something answering in its place, that could
    /// not be given the token safely: nobody is asked to type one in, and
    /// one typed after the refusal is not used.
    func testATokenIsNotAskedForWhereItCouldNotBeUsed() throws {
        let challenge = #","challenge":"\#(String(repeating: "ab", count: 32))""#
        for (rest, said) in [(challenge, "would not encrypt"),
                             (#","channelCrypto":2"#, "impersonating"),
                             (#","challenge":"abab","channelCrypto":2"#, "impersonating")] {
            let seen = Observations()
            let finished = DispatchSemaphore(value: 0)
            let host = ScriptedHost { _, connection in
                connection.send(#"{"type":"hello","version":2,"host":"NEW-PC","needsAuth":true"#
                                + rest + "}")
                seen.set("sent", connection.readLine(timeout: 2))
                finished.signal()
            }
            let port = try host.start()
            defer { host.stop() }
            let agent = AgentConnection(host: "::1", port: port)
            defer { agent.disconnect() }
            let record = StateRecord(agent)
            record.onFailure = { [token = Self.token] _ in agent.supplyToken(token) }
            agent.connect()
            XCTAssertEqual(finished.wait(timeout: .now() + 8), .success)
            waitUntil("it is refused: \(rest)") { !record.failures.isEmpty }
            XCTAssertTrue(record.failures.first?.contains(said) == true, "\(record.failures)")
            XCTAssertFalse(record.states.contains { if case .needsToken = $0 { return true }; return false },
                           "asked for a token: \(rest)")
            XCTAssertNil(seen.get("sent"), "a proof went out: \(rest)")
            XCTAssertFalse(agent.willReconnect)
            XCTAssertNil(TokenStore.token(for: "::1"))
        }
    }

    /// The Mac holds no token and has sent nothing: an acceptance out of
    /// nowhere is not a session.
    func testAnAcceptanceWithNoProofOutIsRefused() throws {
        let seen = Observations()
        let finished = DispatchSemaphore(value: 0)
        let host = ScriptedHost { _, connection in
            connection.send(Self.helloAskingForAToken)
            connection.send(#"{"type":"auth","ok":true}"#)
            connection.send(ScriptedHost.displays)
            seen.set("afterForgery", connection.readLine(timeout: 2))
            finished.signal()
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let record = connectExpectingRefusal(agent, finished: finished)
        XCTAssertTrue(record.failures.first?.contains("impersonating") == true, "\(record.failures)")
        XCTAssertNil(seen.get("afterForgery"), "a request went to a host that proved nothing")
        XCTAssertEqual(host.connections, 1)
    }

    /// The Mac's proof is refused, which empties the token it holds, and then
    /// accepted by a second reply: the second answers nothing.
    func testAnAcceptanceAfterARefusalIsRefused() throws {
        let seen = Observations()
        let finished = DispatchSemaphore(value: 0)
        let host = ScriptedHost { _, connection in
            connection.send(Self.helloAskingForAToken)
            seen.set("proof", ScriptedHost.json(connection.readLine(timeout: 5))?["cmd"])
            connection.send(#"{"type":"auth","ok":false}"#)
            connection.send(#"{"type":"auth","ok":true}"#)
            connection.send(ScriptedHost.displays)
            seen.set("afterForgery", connection.readLine(timeout: 2))
            finished.signal()
        }
        let port = try host.start()
        defer { host.stop() }
        TokenStore.set(Self.token, for: "::1")
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let record = connectExpectingRefusal(agent, finished: finished)
        XCTAssertEqual(seen.get("proof") as? String, "auth")
        XCTAssertTrue(record.failures.first?.contains("impersonating") == true, "\(record.failures)")
        XCTAssertNil(seen.get("afterForgery"), "a request went out in the clear")
    }

    /// The same by the name a greeting gives: the token paired with that name
    /// at another address is proved, refused, and then "accepted". Nothing
    /// stored is touched, and no session opens.
    func testAnAcceptanceAfterATokenFoundByNameIsRefusedIsRefused() throws {
        TokenStore.set(Self.token, for: "old-address.invalid")
        TokenStore.setName("TEST-PC", for: "old-address.invalid")
        let seen = Observations()
        let finished = DispatchSemaphore(value: 0)
        let host = ScriptedHost { _, connection in
            connection.send(Self.helloAskingForAToken)
            seen.set("proof", ScriptedHost.json(connection.readLine(timeout: 5))?["cmd"])
            connection.send(#"{"type":"auth","ok":false}"#)
            connection.send(#"{"type":"auth","ok":true}"#)
            connection.send(ScriptedHost.displays)
            seen.set("afterForgery", connection.readLine(timeout: 2))
            finished.signal()
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let record = connectExpectingRefusal(agent, finished: finished)
        XCTAssertEqual(seen.get("proof") as? String, "auth")
        XCTAssertTrue(record.failures.first?.contains("impersonating") == true, "\(record.failures)")
        XCTAssertNil(seen.get("afterForgery"), "a request went out in the clear")
        XCTAssertEqual(TokenStore.token(for: "old-address.invalid"), Self.token)
        XCTAssertNil(TokenStore.token(for: "::1"))
    }

    /// A proof is out and the reply accepts it with no key to seal with: the
    /// token was right or the host is not the host, and neither is a reason
    /// to go on in the clear. The token is kept.
    func testAnAcceptanceThatSealsNothingIsRefused() throws {
        let seen = Observations()
        let finished = DispatchSemaphore(value: 0)
        let host = ScriptedHost { _, connection in
            connection.send(Self.helloAskingForAToken)
            seen.set("proof", ScriptedHost.json(connection.readLine(timeout: 5))?["cmd"])
            connection.send(#"{"type":"auth","ok":true}"#)
            connection.send(ScriptedHost.displays)
            seen.set("afterForgery", connection.readLine(timeout: 2))
            finished.signal()
        }
        let port = try host.start()
        defer { host.stop() }
        TokenStore.set(Self.token, for: "::1")
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let record = connectExpectingRefusal(agent, finished: finished)
        XCTAssertEqual(seen.get("proof") as? String, "auth")
        XCTAssertTrue(record.failures.first?.contains("would not encrypt") == true,
                      "\(record.failures)")
        XCTAssertNil(seen.get("afterForgery"), "a request went out in the clear")
        XCTAssertEqual(TokenStore.token(for: "::1"), Self.token)
    }

    /// A refusal nobody asked for, ahead of any greeting, does not cost the
    /// pairing: no proof was out for it to be the answer to.
    func testARefusalWithNoProofOutLeavesTheTokenStored() throws {
        let seen = Observations()
        let finished = DispatchSemaphore(value: 0)
        let host = ScriptedHost { _, connection in
            connection.send(#"{"type":"auth","ok":false}"#)
            connection.send(Self.helloAskingForAToken)
            seen.set("afterForgery", connection.readLine(timeout: 2))
            finished.signal()
        }
        let port = try host.start()
        defer { host.stop() }
        TokenStore.set(Self.token, for: "::1")
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let record = connectExpectingRefusal(agent, finished: finished)
        XCTAssertTrue(record.failures.first?.contains("impersonating") == true, "\(record.failures)")
        XCTAssertNil(seen.get("afterForgery"), "a proof went to a host that forged a refusal")
        XCTAssertEqual(TokenStore.token(for: "::1"), Self.token, "a pairing no proof had tested")
    }

    // MARK: - Pushes from a host that has proved nothing

    private static let earlyPushes = [
        #"{"type":"openURL","url":"https://example.invalid/early"}"#,
        #"{"type":"fileOffer","id":7,"name":"Report.pdf","size":10}"#,
        #"{"type":"title","id":1,"title":"Early"}"#,
        #"{"type":"closed","id":1}"#,
        #"{"type":"windowsChanged"}"#,
        ScriptedHost.displays,
    ]

    /// What a connection's push callbacks were called with, in order.
    private func recordPushes(of agent: AgentConnection) -> Observations {
        let heard = Observations()
        agent.onOpenLink = { heard.append("pushes", "openURL \($0)") }
        agent.onFileOffer = { _, name, _ in heard.append("pushes", "fileOffer \(name)") }
        agent.onWindowTitle = { _, title in heard.append("pushes", "title \(title)") }
        agent.onWindowClosed = { heard.append("pushes", "closed \($0)") }
        agent.onWindowsChanged = { heard.append("pushes", "windowsChanged") }
        agent.onCursorShape = { heard.append("pushes", "cursor \($0)") }
        agent.onDisplays = { heard.append("pushes", "displays \($0.count)") }
        return heard
    }

    /// Ahead of the greeting, and again while the Mac's proof is unanswered,
    /// the host pushes a link, a file, a title and a display list. None is
    /// acted on; the sealed display list after the proof is the greeting's,
    /// and a link pushed after it is opened.
    func testPushesBeforeTheTokenIsProvedAreNotActedOn() throws {
        let host = ScriptedHost { _, connection in
            guard let greeting = connection.greetAndAuthenticate(
                token: Self.token, early: Self.earlyPushes) else { return }
            connection.sendRecord(#"{"type":"openURL","url":"https://example.invalid/proved"}"#,
                                  sealedBy: greeting.channel)
            Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let record = StateRecord(agent)
        let heard = recordPushes(of: agent)
        let proved = expectation(description: "the push after the proof")
        agent.onOpenLink = {
            heard.append("pushes", "openURL \($0)")
            if $0.hasSuffix("/proved") { proved.fulfill() }
        }
        agent.connect()
        wait(for: [proved], timeout: 8)
        XCTAssertEqual(heard.get("pushes") as? [String],
                       ["displays 1", "openURL https://example.invalid/proved"])
        XCTAssertTrue(agent.isSessionUp)
        XCTAssertEqual(record.failures, [])
    }

    /// The PC says its displays changed while a request is waiting: the news is
    /// heard, and the reply still goes to the request.
    func testDisplaysChangingIsNotTakenForTheReplyBeingWaitedFor() throws {
        let host = ScriptedHost { _, connection in
            guard let greeting = connection.greetAndAuthenticate(token: Self.token),
                  connection.readRecord(timeout: 5) != nil else { return }
            connection.sendRecord(#"{"type":"displaysChanged"}"#, sealedBy: greeting.channel)
            connection.sendRecord(ScriptedHost.displays, sealedBy: greeting.channel)
            Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let changed = expectation(description: "told that they changed")
        let answered = expectation(description: "the list")
        agent.onDisplaysChanged = { changed.fulfill() }
        agent.onDisplays = { [weak agent] _ in
            agent?.refreshDisplays { displays in
                XCTAssertEqual(displays?.count, 1, "the push was taken for the reply")
                answered.fulfill()
            }
        }
        agent.connect()
        wait(for: [changed, answered], timeout: 8)
    }

    /// The same with no token to prove: the question is with the user, and a
    /// display list sent meanwhile does not make a session or answer it.
    func testPushesWhileATokenIsAskedForAreNotActedOn() throws {
        let host = ScriptedHost { _, connection in
            Self.earlyPushes.forEach(connection.send)
            connection.send(Self.helloAskingForAToken)
            Self.earlyPushes.forEach(connection.send)
            Thread.sleep(forTimeInterval: 0.3)
            connection.close()
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let heard = recordPushes(of: agent)
        var asked = false
        var upWhenClosed: Bool?
        let closed = expectation(description: "closed after asking")
        closed.assertForOverFulfill = false
        agent.onState = { state in
            if case .needsToken = state { asked = true }
            // Everything the host sent has been read by the time its close is.
            if state == .disconnected, asked {
                if upWhenClosed == nil { upWhenClosed = agent.isSessionUp }
                closed.fulfill()
            }
        }
        agent.connect()
        wait(for: [closed], timeout: 8)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertNil(heard.get("pushes"), "acted on a push from a host that proved nothing")
        XCTAssertEqual(upWhenClosed, false)
    }

    /// A host on this Mac's own loopback that wants no token may push from
    /// the moment it accepts, and its cursor can reach the socket before its
    /// greeting does. That one state is kept and passed on with the greeting;
    /// a link sent as early is not.
    func testACursorAheadOfANoTokenGreetingIsKeptForIt() throws {
        let host = ScriptedHost { _, connection in
            connection.send(#"{"type":"cursor","shape":"arrow"}"#)
            connection.send(#"{"type":"openURL","url":"https://example.invalid/early"}"#)
            connection.send(#"{"type":"cursor","shape":"hidden","reportsHidden":true}"#)
            connection.greetWithoutAuth()
            Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let heard = recordPushes(of: agent)
        let greeted = expectation(description: "greeted")
        agent.onDisplays = {
            heard.append("pushes", "displays \($0.count)")
            greeted.fulfill()
        }
        agent.connect()
        wait(for: [greeted], timeout: 5)
        XCTAssertEqual(heard.get("pushes") as? [String], ["cursor hidden", "displays 1"])
        XCTAssertEqual(agent.lastCursorShape, "hidden")
        XCTAssertTrue(agent.cursorReportsHidden)
    }

    /// Back during a slow launch, and the same PC chosen again: the host is
    /// still letting go of this Mac's own session, so even a first connection
    /// waits for it rather than being told another Mac is streaming.
    func testAHostLettingGoOfThisMacsSessionIsWaitedForOnAFirstConnection() throws {
        let seen = Observations()
        let host = ScriptedHost { index, connection in
            connection.send(ScriptedHost.busy(offering: ScriptedHost.randomHex(32)))
            let takeover = ScriptedHost.json(connection.readLine(timeout: 5))
            seen.append("clients", takeover?["client"] as? String ?? "none")
            if index == 0 {
                connection.send(ScriptedHost.busy(holder: "self"))
                Thread.sleep(forTimeInterval: 0.2)
                connection.close()
            } else {
                connection.greetAndAuthenticate(token: Self.token)
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let states = StateRecord(agent)
        let greeted = expectation(description: "greeted")
        agent.onDisplays = { _ in greeted.fulfill() }
        agent.connect()
        wait(for: [greeted], timeout: 15)
        XCTAssertEqual(states.failures, [])
        XCTAssertEqual(states.waits.count, 1)
        XCTAssertEqual(host.connections, 2)
        XCTAssertEqual(seen.get("clients") as? [String], [clientID, clientID])
    }

    /// Somebody else has the PC. Final even on a reconnect, where a host that
    /// could not say would be waited for.
    func testAHostThatNamesAnotherMacIsFinalEvenWhileReconnecting() throws {
        let lose = DispatchSemaphore(value: 0)
        let host = ScriptedHost { index, connection in
            if index == 0 {
                connection.greetAndAuthenticate(token: Self.token)
                _ = lose.wait(timeout: .now() + 10)
                connection.close()
            } else {
                connection.send(ScriptedHost.busy(offering: ScriptedHost.randomHex(32)))
                _ = connection.readLine(timeout: 5)
                connection.send(ScriptedHost.busy(holder: "other"))
                Thread.sleep(forTimeInterval: 0.2)
                connection.close()
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let states = StateRecord(agent)
        connectAndWaitForGreeting(agent)

        let failed = expectation(description: "failed")
        states.onFailure = { _ in failed.fulfill() }
        lose.signal()
        wait(for: [failed], timeout: 10)
        XCTAssertEqual(states.failures, [ScriptedHost.anotherMac])
        XCTAssertEqual(states.waits, [], "not a wait: waiting will not change it")
        XCTAssertFalse(agent.willReconnect)
        XCTAssertFalse(agent.isReconnecting, "still looked for, though refused for good")
        Thread.sleep(forTimeInterval: 3)
        XCTAssertEqual(host.connections, 2, "no knock after the one that was refused")
    }

    // MARK: - A place held by a connection that has proved nothing

    /// Nobody is streaming, but something sits in the PC's one place without a
    /// token. The offer is a `busy` like any other to this Mac, which answers
    /// it with its proof and is in, on a first connection, with nothing said
    /// about another Mac.
    func testAPairedMacGetsPastAConnectionThatHasProvedNothing() throws {
        let seen = Observations()
        let host = ScriptedHost { _, connection in
            connection.send(ScriptedHost.busyUnproved(offering: ScriptedHost.randomHex(32)))
            seen.set("takeover", ScriptedHost.json(connection.readLine(timeout: 5)))
            connection.greetAndAuthenticate(token: Self.token)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let states = StateRecord(agent)
        connectAndWaitForGreeting(agent)
        let takeover = try XCTUnwrap(seen.get("takeover") as? [String: Any])
        XCTAssertEqual(takeover["cmd"] as? String, "takeover")
        XCTAssertEqual(takeover["client"] as? String, clientID)
        XCTAssertEqual(states.failures, [])
        XCTAssertEqual(states.waits, [])
        XCTAssertEqual(host.connections, 1)
    }

    /// The same offer to a Mac with no token, which cannot answer it. It says
    /// nothing back, knocks again, and is asked for the token once the place
    /// is free: being closed on arrival did the same.
    func testAnUnpairedMacGoesOnKnockingWhileThePlaceIsHeld() throws {
        AgentConnection.busyTimingOverride = .init(patience: 10, firstRetry: 0.2, longestRetry: 0.4)
        let seen = Observations()
        let host = ScriptedHost { index, connection in
            guard index >= 2 else {
                connection.send(ScriptedHost.busyUnproved(offering: ScriptedHost.randomHex(32)))
                if let line = connection.readLine(timeout: 1) { seen.append("said", line) }
                return
            }
            connection.send(Self.helloAskingForAToken)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        var failures: [String] = []
        let asked = expectation(description: "asked for a token")
        asked.assertForOverFulfill = false
        agent.onState = { state in
            switch state {
            case .needsToken: asked.fulfill()
            case .failed(let message): failures.append(message)
            default: break
            }
        }
        agent.connect()
        wait(for: [asked], timeout: 8)
        XCTAssertEqual(failures, [], "a busy it cannot answer was final")
        XCTAssertNil(seen.get("said"), "a Mac with no token answered the offer")
    }

    /// And when the place is never free, it ends on what the host says is in
    /// the way: a Mac that was never paired has no last connection there.
    func testAnUnpairedMacThatGivesUpShowsTheHostsWords() throws {
        AgentConnection.busyTimingOverride = .init(patience: 0.5, firstRetry: 0.2,
                                                   longestRetry: 0.2)
        let host = ScriptedHost { _, connection in
            connection.send(ScriptedHost.busyUnproved(offering: ScriptedHost.randomHex(32)))
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let states = StateRecord(agent)
        let failed = expectation(description: "gave up")
        states.onFailure = { _ in failed.fulfill() }
        agent.connect()
        wait(for: [failed], timeout: 8)
        XCTAssertEqual(states.failures, [ScriptedHost.unproved])
        XCTAssertFalse(agent.willReconnect)
    }

    // MARK: - The bound

    /// A host that goes on saying it is letting go of this Mac's session --
    /// stuck in a command, or held live by a second copy of the app -- is
    /// given up on once the patience has run out since the loss, and then
    /// left alone.
    ///
    /// On a shorter clock than the app's 45 seconds, so the test does not
    /// spend a minute waiting. The patience still has to outlast the two
    /// seconds the Mac waits before its first knock after the loss, or it
    /// would give up on that knock without ever having waited.
    func testAHostThatNeverLetsGoIsGivenUpOnAndLeftAlone() throws {
        let timing = AgentConnection.BusyTiming(patience: 4, firstRetry: 0.2, longestRetry: 0.6)
        AgentConnection.busyTimingOverride = timing
        let lose = DispatchSemaphore(value: 0)
        let host = ScriptedHost { index, connection in
            if index == 0 {
                connection.greetAndAuthenticate(token: Self.token)
                _ = lose.wait(timeout: .now() + 10)
                connection.close()
            } else {
                connection.send(ScriptedHost.busy(offering: ScriptedHost.randomHex(32)))
                _ = connection.readLine(timeout: 5)
                connection.send(ScriptedHost.busy(holder: "self"))
                Thread.sleep(forTimeInterval: 0.2)
                connection.close()
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let states = StateRecord(agent)
        connectAndWaitForGreeting(agent)

        let failed = expectation(description: "gave up")
        states.onFailure = { _ in failed.fulfill() }
        let lost = Date()
        lose.signal()
        wait(for: [failed], timeout: timing.patience + 10)
        let waited = Date().timeIntervalSince(lost)
        XCTAssertGreaterThanOrEqual(waited, timing.patience)
        XCTAssertLessThan(waited, timing.patience + 5,
                          "given up within a retry or so of the patience running out")
        XCTAssertFalse(agent.willReconnect)
        XCTAssertGreaterThanOrEqual(states.waits.count, 3, "it knocked again meanwhile, and said so")
        // Not the host's "still letting go", which promises a wait that is
        // over: nothing tries again after this. And by the name it paired
        // under, not the address dialled.
        XCTAssertEqual(states.failures, [AgentConnection.heldByThisMacMessage(host: "TEST-PC")])
        XCTAssertFalse(states.failures.contains { $0.contains("letting go") })

        // Longer than the longest wait between knocks, and than the two
        // seconds a reconnect would wait.
        let knocks = host.connections
        Thread.sleep(forTimeInterval: 3)
        XCTAssertEqual(host.connections, knocks, "no more knocking after giving up")
    }

    // MARK: - Asking for the displays again

    /// A reply with no list in it is no answer: the caller is told nil and the
    /// greeting's list is kept. A list with nothing in it is an answer, and
    /// replaces the list, so a display that has gone is not streamed from.
    func testADisplayAnswerWithNoListKeepsTheListAndAnEmptyOneReplacesIt() throws {
        let seen = Observations()
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            seen.set("first", ScriptedHost.json(connection.readLine(timeout: 5))?["cmd"])
            connection.send(#"{"type":"displays"}"#)
            _ = connection.readLine(timeout: 5)
            connection.send(#"{"type":"displays","displays":[]}"#)
            Thread.sleep(forTimeInterval: 2)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)
        XCTAssertEqual(agent.displays.map(\.width), [1920])

        let noList = expectation(description: "reply with no list")
        agent.refreshDisplays { displays in
            XCTAssertNil(displays, "the caller is told there was no answer")
            noList.fulfill()
        }
        wait(for: [noList], timeout: 5)
        XCTAssertEqual(seen.get("first") as? String, "displays")
        XCTAssertEqual(agent.displays.map(\.width), [1920], "the greeting's list is kept")

        let empty = expectation(description: "empty list")
        agent.refreshDisplays { displays in
            XCTAssertEqual(displays, [], "the caller is told what came")
            empty.fulfill()
        }
        wait(for: [empty], timeout: 5)
        XCTAssertEqual(agent.displays, [], "a PC with no display says so")
    }

    // MARK: - Focus

    /// With the backoff grown long, a network that comes back is tried at once
    /// -- but one that was there all along calls no backoff off.
    func testANetworkThatComesBackEndsTheBackoff() throws {
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            Thread.sleep(forTimeInterval: 0.2)
            connection.close()
        }
        let port = try host.start()
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let lock = NSLock()
        var tell: ((Bool) -> Void)?, stopped = 0
        agent.watchPath = { queue, told in
            lock.withLock { tell = { up in queue.async { told(up) } } }
            queue.async { told(true) }      // as it starts: what there is now
            return { lock.withLock { stopped += 1 } }
        }
        connectAndWaitForGreeting(agent)
        XCTAssertFalse(agent.isReconnecting)
        // Closed after its greeting, and nothing there after that.
        host.stop()
        var tries = 0
        agent.onState = { if case .connecting = $0 { tries += 1 } }
        func wait(_ seconds: Double, until ready: () -> Bool) {
            let end = Date().addingTimeInterval(seconds)
            while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        wait(5) { agent.isReconnecting && lock.withLock { tell != nil } }
        XCTAssertTrue(agent.isReconnecting)
        // Two seconds between tries, at the quickest: no try comes at once.
        let quiet = tries
        wait(0.5) { tries > quiet + 1 }
        XCTAssertLessThanOrEqual(tries, quiet + 1, "called off a backoff for a network never gone")
        wait(5) { tries > quiet + 1 }
        // That try has failed, and the next is two seconds off. More than once,
        // for a machine that stands still a while itself: waiting the backoff
        // out is never this quick.
        var quickest = Double.infinity
        for _ in 0..<4 where quickest >= 1.4 {
            wait(0.3) { false }
            let before = tries
            lock.withLock { tell }?(false)
            lock.withLock { tell }?(true)
            let asked = Date()
            wait(5) { tries > before }
            quickest = min(quickest, Date().timeIntervalSince(asked))
        }
        XCTAssertLessThan(quickest, 1.4, "waited its backoff out")
        agent.disconnect()
        wait(5) { lock.withLock { stopped > 0 } }
        XCTAssertGreaterThan(lock.withLock { stopped }, 0, "still watched after leaving")
    }

    /// A network that is there all along but changes -- a VPN comes up,
    /// Ethernet is plugged in -- is tried once it has settled, and once for
    /// changes that come together.
    func testAChangedNetworkEndsTheBackoff() throws {
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            Thread.sleep(forTimeInterval: 0.2)
            connection.close()
        }
        let port = try host.start()
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        agent.networkSettles = 0.2
        let lock = NSLock()
        var tell: ((Bool) -> Void)?
        agent.watchPath = { queue, told in
            lock.withLock { tell = { up in queue.async { told(up) } } }
            queue.async { told(true) }
            return {}
        }
        connectAndWaitForGreeting(agent)
        host.stop()
        var tries = 0
        agent.onState = { if case .connecting = $0 { tries += 1 } }
        func wait(_ seconds: Double, until ready: () -> Bool) {
            let end = Date().addingTimeInterval(seconds)
            while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        wait(5) { agent.isReconnecting && lock.withLock { tell != nil } }
        // As above: waiting the two seconds out is never this quick. A round in
        // which this machine stood still, and the wait ended by itself, says
        // nothing.
        var worked = false
        for _ in 0..<6 where !worked {
            let last = tries
            wait(5) { tries > last }
            wait(0.3) { false }
            let before = tries
            for _ in 0..<3 { lock.withLock { tell }?(true) }
            let asked = Date()
            wait(5) { tries > before }
            let took = Date().timeIntervalSince(asked)
            wait(0.5) { false }
            worked = took > 0.15 && took < 1.4 && tries == before + 1
        }
        XCTAssertTrue(worked, "waited its backoff out, or tried at once or for each change")
    }

    /// The same with a try out that nothing answers: it is not waited for.
    func testAChangedNetworkReplacesATryWithNoAnswer() throws {
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            Thread.sleep(forTimeInterval: 0.2)
            connection.close()
        }
        let port = try host.start()
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        agent.networkSettles = 0.2
        let lock = NSLock()
        var tell: ((Bool) -> Void)?
        agent.watchPath = { queue, told in
            lock.withLock { tell = { up in queue.async { told(up) } } }
            queue.async { told(true) }
            return {}
        }
        connectAndWaitForGreeting(agent)
        host.stop()
        // Loopback, but no address of this Mac's: nothing answers or refuses.
        agent.host = "127.0.0.2"
        var tries = 0
        agent.onState = { if case .connecting = $0 { tries += 1 } }
        func wait(_ seconds: Double, until ready: () -> Bool) {
            let end = Date().addingTimeInterval(seconds)
            while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        wait(5) { tries == 1 && lock.withLock { tell != nil } }
        wait(1) { false }
        XCTAssertEqual(tries, 1, "it was answered after all")
        lock.withLock { tell }?(true)
        // Its own timeout is five seconds, and the wait after it two.
        wait(3) { tries > 1 }
        XCTAssertEqual(tries, 2, "the change was forgotten")
    }

    /// Awake again, or on another Wi-Fi: the network is back and tried at
    /// once, and hangs, as the PC is only reached through Tailscale, which
    /// takes a moment more. Its coming up is tried too.
    func testAVPNThatFollowsTheNetworkIsTried() throws {
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            Thread.sleep(forTimeInterval: 0.2)
            connection.close()
        }
        let port = try host.start()
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        agent.networkSettles = 1.5
        let lock = NSLock()
        var tell: ((Bool) -> Void)?
        agent.watchPath = { queue, told in
            lock.withLock { tell = { up in queue.async { told(up) } } }
            queue.async { told(true) }
            return {}
        }
        connectAndWaitForGreeting(agent)
        host.stop()
        agent.host = "127.0.0.2"        // hangs, as in the test above
        var tries = 0
        agent.onState = { if case .connecting = $0 { tries += 1 } }
        func wait(_ seconds: Double, until ready: () -> Bool) {
            let end = Date().addingTimeInterval(seconds)
            while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        wait(5) { tries == 1 && lock.withLock { tell != nil } }
        wait(1.7) { false }
        lock.withLock { tell }?(false)
        lock.withLock { tell }?(true)
        wait(1.2) { tries > 1 }
        XCTAssertEqual(tries, 2, "the network that came back was not tried at once")
        // The VPN's interface, its address and its routes.
        for _ in 0..<3 {
            wait(0.05) { false }
            lock.withLock { tell }?(true)
        }
        wait(5) { tries > 2 }
        XCTAssertEqual(tries, 3, "the VPN was not tried")
        wait(2) { tries > 3 }
        XCTAssertEqual(tries, 3, "tried once for each of its changes")
    }

    /// The old try's last word, on its way as it was replaced, is not taken
    /// for the new one's.
    func testAReplacedTryDoesNotEndTheNewOne() throws {
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            Thread.sleep(forTimeInterval: 0.2)
            connection.close()
        }
        let port = try host.start()
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        agent.networkSettles = 0.4
        let lock = NSLock()
        var tell: ((Bool) -> Void)?
        agent.watchPath = { queue, told in
            lock.withLock { tell = { up in queue.async { told(up) } } }
            queue.async { told(true) }
            return {}
        }
        connectAndWaitForGreeting(agent)
        host.stop()
        agent.host = "127.0.0.2"
        var tries = 0, failed = false
        agent.onState = {
            if case .connecting = $0 { tries += 1 }
            if case .failed = $0, tries == 2 { failed = true }
        }
        func wait(_ seconds: Double, until ready: () -> Bool) {
            let end = Date().addingTimeInterval(seconds)
            while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        wait(5) { tries == 1 && lock.withLock { tell != nil } }
        // The try times out at five seconds, and is replaced just before, on
        // a queue kept busy over both.
        wait(4.4) { false }
        lock.withLock { tell }?(true)
        wait(0.3) { false }
        agent.queue.async { Thread.sleep(forTimeInterval: 0.8) }
        wait(4) { tries == 2 }
        XCTAssertEqual(tries, 2)
        wait(1) { failed }
        XCTAssertFalse(failed, "the old try ended the new one")
    }

    /// The connection goes in the middle of a drop's second file: both are on
    /// the PC once it is back, the first sent once, and on its clipboard.
    @MainActor
    func testADropGoesOnOnceTheConnectionIsBack() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("drop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = ["first.txt", "second.txt"].map { folder.appendingPathComponent($0) }
        try Data("one".utf8).write(to: files[0])
        let large = Data((0..<(AgentConnection.transferChunkBytes + 1000)).map { UInt8($0 & 255) })
        try large.write(to: files[1])

        let seen = Observations()
        let host = ScriptedHost { index, connection in
            connection.greetWithoutAuth()
            var parts: [String: Data] = [:]
            while let request = ScriptedHost.json(connection.readLine(timeout: 5)) {
                switch request["cmd"] as? String {
                case "upload":
                    let name = request["name"] as? String ?? "?"
                    let offset = request["offset"] as? Int ?? 0
                    if index == 0, offset > 0 { return connection.close() }
                    parts[name, default: Data()].append(
                        Data(base64Encoded: request["data"] as? String ?? "") ?? Data())
                    guard let part = parts[name], part.count == request["total"] as? Int else {
                        connection.send(#"{"type":"upload","ok":true,"received":1}"#)
                        continue
                    }
                    seen.set("\(index) \(name)", part)
                    connection.send(#"{"type":"upload","ok":true,"done":true,"path":"\#(name)"}"#)
                case "clipboardFiles":
                    seen.set("clipboard", request["paths"])
                    connection.send(#"{"type":"clipboardFiles","ok":true,"seq":7}"#)
                default:
                    connection.send(#"{"type":"pong"}"#)
                }
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)

        let window = AppWindow.unshown(agent: agent)
        var notes: Set<String> = []
        XCTAssertTrue(window.filesDropped(files))
        XCTAssertTrue(AppWindow.isSendingFiles)
        let end = Date().addingTimeInterval(15)
        while AppWindow.isSendingFiles, Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            if let note = window.shownNote { notes.insert(note) }
        }
        XCTAssertFalse(AppWindow.isSendingFiles)
        XCTAssertTrue(notes.contains(AppWindow.waitingToSendText("second.txt")), "\(notes)")
        XCTAssertEqual(seen.get("0 first.txt") as? Data, Data("one".utf8))
        XCTAssertNil(seen.get("1 first.txt"), "sent twice")
        XCTAssertEqual(seen.get("1 second.txt") as? Data, large)
        XCTAssertEqual(seen.get("clipboard") as? String, "first.txt\nsecond.txt")
        XCTAssertEqual(window.shownNote, AppWindow.sentText(received: 2, onClipboard: true))
        XCTAssertFalse(TransferHold.shared.isHeld)
    }

    /// A file kept in iCloud is downloaded to be sent, and sent again over a
    /// new connection it is not said to be downloaded again.
    @MainActor
    func testAFileDownloadedOnceIsNotSaidToBeAgain() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("drop-\(UUID().uuidString).txt")
        try Data("one".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let look = AppWindow.lookAtFile
        defer { AppWindow.lookAtFile = look }
        AppWindow.lookAtFile = {
            var found = look($0)
            found?.isElsewhere = true
            return found
        }
        // The PC takes the file once the note was seen.
        let seen = DispatchSemaphore(value: 0)
        let host = ScriptedHost { index, connection in
            connection.greetWithoutAuth()
            while let request = ScriptedHost.json(connection.readLine(timeout: 5)) {
                switch request["cmd"] as? String {
                case "upload":
                    if index == 0 { return connection.close() }
                    _ = seen.wait(timeout: .now() + 5)
                    connection.send(#"{"type":"upload","ok":true,"done":true,"path":"a.txt"}"#)
                case "clipboardFiles": connection.send(#"{"type":"clipboardFiles","ok":true,"seq":7}"#)
                default: connection.send(#"{"type":"pong"}"#)
                }
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)
        let window = AppWindow.unshown(agent: agent)
        XCTAssertTrue(window.filesDropped([file]))
        var notes: [String] = []
        let name = file.lastPathComponent
        let end = Date().addingTimeInterval(20)
        while AppWindow.isSendingFiles, Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            if let note = window.shownNote, note != notes.last { notes.append(note) }
            if notes.last == AppWindow.sendingText(1, name: name, percent: 0) { seen.signal() }
        }
        let lost = try XCTUnwrap(notes.firstIndex(of: AppWindow.waitingToSendText(name)), "\(notes)")
        XCTAssertFalse(notes[lost...].contains(AppWindow.downloadingText(name)), "\(notes)")
        XCTAssertTrue(notes[lost...].contains(AppWindow.sendingText(1, name: name, percent: 0)), "\(notes)")
        XCTAssertEqual(notes.last, AppWindow.sentText(received: 1, onClipboard: true))
    }

    /// Stopped while the connection is away: over, and nothing sent later.
    @MainActor
    func testADropWaitingForTheConnectionCanBeStopped() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("drop-\(UUID().uuidString).txt")
        try Data("one".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            while let request = ScriptedHost.json(connection.readLine(timeout: 5)) {
                if request["cmd"] as? String == "upload" { return connection.close() }
                connection.send(#"{"type":"pong"}"#)
            }
        }
        let port = try host.start()
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)
        let window = AppWindow.unshown(agent: agent)
        XCTAssertTrue(window.filesDropped([file]))
        func wait(until ready: () -> Bool) {
            let end = Date().addingTimeInterval(10)
            while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        let waiting = AppWindow.waitingToSendText(file.lastPathComponent)
        wait { window.shownNote == waiting }
        XCTAssertEqual(window.shownNote, waiting)
        XCTAssertFalse(TransferHold.shared.isHeld, "the Mac kept awake for a PC that is away")
        host.stop()
        window.stopSendingFiles()
        wait { !AppWindow.isSendingFiles }
        XCTAssertFalse(AppWindow.isSendingFiles)
        XCTAssertEqual(window.shownNote, AppWindow.stoppedText(received: 0))
    }

    /// A focus is over when the host has answered it, and not before: the
    /// click that made the window key waits for exactly this.
    func testAFocusCompletesOnlyOnceTheHostHasAnswered() throws {
        let seen = Observations()
        let answer = DispatchSemaphore(value: 0)
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            seen.set("request", ScriptedHost.json(connection.readLine(timeout: 5)))
            _ = answer.wait(timeout: .now() + 5)
            connection.send(#"{"type":"focused","ok":true,"foreground":true}"#)
            Thread.sleep(forTimeInterval: 2)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)

        var completed = false
        let done = expectation(description: "focus answered")
        agent.focus(windowID: 42) {
            completed = true
            done.fulfill()
        }
        let early = expectation(description: "before the answer")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { early.fulfill() }
        wait(for: [early], timeout: 5)
        XCTAssertFalse(completed, "the focus completed before the host answered")
        answer.signal()
        wait(for: [done], timeout: 5)
        let request = try XCTUnwrap(seen.get("request") as? [String: Any])
        XCTAssertEqual(request["cmd"] as? String, "focus")
        XCTAssertEqual(request["id"] as? Int, 42)
    }

    /// A `windowOpened` arriving while a request waits is a push, not the
    /// request's answer: it goes to `onWindowOpened`, and the request waits on.
    func testAWindowOpenedPushIsNotTakenForAReply() throws {
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            _ = connection.readLine(timeout: 5)
            connection.send(#"{"type":"windowOpened","id":263412,"parent":42,"pid":4120,"#
                            + #""owned":false,"x":10,"y":20,"w":800,"h":600,"title":"Sign in"}"#)
            Thread.sleep(forTimeInterval: 0.3)
            connection.send(#"{"type":"focused","ok":true,"foreground":true}"#)
            Thread.sleep(forTimeInterval: 2)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)

        var opened: OpenedWindow?
        var openedBeforeFocus = false
        var focused = false
        let heard = expectation(description: "windowOpened heard")
        let done = expectation(description: "focus answered")
        agent.onWindowOpened = { window in
            opened = window
            openedBeforeFocus = !focused
            heard.fulfill()
        }
        agent.focus(windowID: 42) {
            focused = true
            done.fulfill()
        }
        wait(for: [heard, done], timeout: 5, enforceOrder: true)
        XCTAssertTrue(openedBeforeFocus)
        XCTAssertEqual(opened, OpenedWindow(id: 263412, parent: 42, pid: 4120, owned: false,
                                            x: 10, y: 20, width: 800, height: 600,
                                            title: "Sign in"))
    }

    func testARecoverableWaitKeepsRepliesWithTheirRequests() throws {
        let requested = DispatchSemaphore(value: 0)
        let answer = DispatchSemaphore(value: 0)
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            _ = connection.readLine(timeout: 5)
            requested.signal()
            _ = answer.wait(timeout: .now() + 5)
            connection.send(ScriptedHost.windows)
            _ = connection.readLine(timeout: 5)
            connection.send(#"{"type":"apps","apps":[{"name":"Calculator","path":"calculator"}]}"#)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)

        let windowsAnswered = expectation(description: "windows answered")
        var titles: [String]?
        agent.windows { windows in
            titles = windows?.map(\.title)
            windowsAnswered.fulfill()
        }
        XCTAssertEqual(requested.wait(timeout: .now() + 5), .success)
        agent.queue.sync { agent.connectionDidWait(.posix(.ENETDOWN)) }
        XCTAssertNil(titles, "a socket that can recover still owes this request a reply")

        let appsAnswered = expectation(description: "apps answered")
        var names: [String]?
        agent.apps { apps in
            names = apps?.map(\.name)
            appsAnswered.fulfill()
        }
        answer.signal()
        wait(for: [windowsAnswered, appsAnswered], timeout: 5)
        XCTAssertEqual(titles, ["Notepad"])
        XCTAssertEqual(names, ["Calculator"], "the next request must not consume the older reply")
    }

    // MARK: - What the PC is called

    /// The sheet names the PC the same way each time it asks: by the name
    /// its greeting gave, after a refused token and a mistyped one as before
    /// them, not by the address dialled.
    func testEveryAskForATokenNamesThePCTheSameWay() throws {
        let host = ScriptedHost { _, connection in
            connection.send(Self.helloAskingForAToken)
            _ = connection.readLine(timeout: 5)
            connection.send(#"{"type":"auth","ok":false}"#)
            Thread.sleep(forTimeInterval: 2)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        var asks: [String] = []
        let first = expectation(description: "asked")
        let second = expectation(description: "asked again, refused")
        let third = expectation(description: "asked again, mistyped")
        agent.onState = { state in
            guard case .needsToken(let name, let rejected) = state else { return }
            asks.append("\(name) \(rejected)")
            switch asks.count {
            case 1:
                first.fulfill()
                agent.supplyToken(Self.token)
            case 2:
                second.fulfill()
                agent.supplyToken("not a token")
            case 3:
                third.fulfill()
            default:
                break
            }
        }
        agent.connect()
        wait(for: [first, second, third], timeout: 8, enforceOrder: true)
        XCTAssertEqual(asks, ["TEST-PC false", "TEST-PC true", "TEST-PC true"])
    }

    /// The name proved at pairing comes before the one a greeting gives: a
    /// refusal that says something may be impersonating the PC names the PC,
    /// not whatever the impostor called itself.
    func testARefusalNamesThePCAsItWasPairedNotAsTheGreetingHasIt() throws {
        TokenStore.set(Self.token, for: "::1")
        TokenStore.setName("OFFICE-PC", for: "::1")
        let host = ScriptedHost { _, connection in
            connection.send(#"{"type":"hello","version":2,"host":"SOMETHING-ELSE","needsAuth":false}"#)
            Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let record = StateRecord(agent)
        let failed = expectation(description: "failed")
        record.onFailure = { _ in failed.fulfill() }
        agent.connect()
        wait(for: [failed], timeout: 5)
        XCTAssertEqual(record.failures.first?.hasPrefix("OFFICE-PC did not ask for the token"), true,
                       "\(record.failures)")
    }

    /// Before any greeting, a failure names the PC as the person knows it --
    /// except a name that was not found, which is about what was dialled.
    func testAFailureToConnectNamesThePCAndANameNotFoundNamesWhatWasDialled() {
        func said(_ error: NWError) -> String {
            AgentConnection.explain(error, host: "100.101.7.42", called: "OFFICE-PC")
        }
        XCTAssertTrue(said(.posix(.ETIMEDOUT)).hasPrefix("No answer from OFFICE-PC."))
        XCTAssertTrue(said(.posix(.ECONNREFUSED)).hasPrefix("OFFICE-PC is on, but"))
        XCTAssertTrue(said(.posix(.EHOSTUNREACH)).hasPrefix("This Mac can't reach OFFICE-PC."))
        XCTAssertTrue(said(.posix(.ECONNRESET)).hasPrefix("Can't reach OFFICE-PC from this Mac."))
        let notFound = AgentConnection.explain(.dns(DNSServiceErrorType(kDNSServiceErr_NoSuchName)),
                                               host: "ofice-pc.local", called: "OFFICE-PC")
        XCTAssertTrue(notFound.hasPrefix("Couldn't find a PC called ofice-pc.local."), notFound)
    }

    // MARK: - A token asked for and not given

    /// The sheet is cancelled: the connection closes, stays closed when the
    /// host's own deadline would have had it reconnect and ask again, and
    /// says why to whoever asks later.
    func testADeclinedTokenEndsTheConnectionAndIsNotAskedForAgain() throws {
        let closed = DispatchSemaphore(value: 0)
        let host = ScriptedHost { _, connection in
            connection.send(Self.helloAskingForAToken)
            // Nothing but the Mac closing ends this read early.
            _ = connection.readLine(timeout: 6)
            closed.signal()
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        var asked = 0
        let askedOnce = expectation(description: "asked for a token")
        askedOnce.assertForOverFulfill = false
        agent.onState = { state in
            if case .needsToken = state {
                asked += 1
                askedOnce.fulfill()
            }
        }
        agent.connect()
        wait(for: [askedOnce], timeout: 5)
        XCTAssertTrue(agent.willReconnect)

        agent.declineToken(saying: "TEST-PC needs its pairing token.")
        XCTAssertEqual(closed.wait(timeout: .now() + 3), .success, "the socket was left open")
        XCTAssertFalse(agent.willReconnect)
        XCTAssertEqual(agent.lastFailureMessage, "TEST-PC needs its pairing token.")
        // Past the two seconds a reconnect would have taken.
        RunLoop.main.run(until: Date().addingTimeInterval(3))
        XCTAssertEqual(host.connections, 1, "it came back to be asked again")
        XCTAssertEqual(asked, 1)
    }

    /// A Cancel that lands after a stored token went through meanwhile ends
    /// nothing.
    func testADeclineAfterTheTokenWentThroughIsIgnored() throws {
        let host = ScriptedHost { _, connection in
            guard connection.greetAndAuthenticate(token: Self.token) != nil else { return }
            Thread.sleep(forTimeInterval: 2)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)
        agent.declineToken(saying: "TEST-PC needs its pairing token.")
        agent.queue.sync {}
        XCTAssertTrue(agent.willReconnect)
        XCTAssertTrue(agent.isSessionUp)
        XCTAssertNil(agent.lastFailureMessage)
    }

    // MARK: - A network that went away under the socket

    private func isDropped(_ agent: AgentConnection, after seconds: TimeInterval) -> Bool {
        let said = expectation(description: "answered")
        var dropped = false
        agent.dropIfUnanswered(for: seconds) {
            dropped = $0
            said.fulfill()
        }
        wait(for: [said], timeout: 5)
        return dropped
    }

    /// The socket is up and nothing comes back on it. Given up once a question
    /// has gone unanswered, and the host knocked at in the same moment, not
    /// after the question's ten seconds and a backoff.
    func testASocketThatAnswersNothingIsGivenUpForANewOne() throws {
        let host = ScriptedHost { _, connection in
            connection.greetAndAuthenticate(token: Self.token)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertFalse(isDropped(agent, after: 1), "nothing was asked, so nothing is missing")

        agent.probe()
        XCTAssertFalse(isDropped(agent, after: 1), "asked only now")
        Thread.sleep(forTimeInterval: 1.1)
        let back = expectation(description: "reconnected")
        agent.onReconnected = { back.fulfill() }
        // At once, where a backoff is two seconds. The greeting after it may
        // take what it takes.
        let knocks = expectation(description: "connecting")
        knocks.assertForOverFulfill = false
        agent.onState = { if case .connecting = $0 { knocks.fulfill() } }
        XCTAssertTrue(isDropped(agent, after: 1))
        wait(for: [knocks], timeout: 1.5)
        wait(for: [back], timeout: 10)
        XCTAssertEqual(host.connections, 2)
    }

    /// The host may take its time over work it was given, and a drop would
    /// cost it.
    func testAHostAtWorkIsNotGivenUp() throws {
        let host = ScriptedHost { _, connection in
            connection.greetAndAuthenticate(token: Self.token)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)
        // Behind a question that is out already, too.
        agent.probe()
        agent.apps { _ in }
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertFalse(isDropped(agent, after: 1))
        XCTAssertEqual(host.connections, 1)
    }

    func testAHostThatIsGoneIsTriedOftenAtFirst() {
        func waits(lately: Bool, answered: Bool) -> [TimeInterval] {
            (1...6).map {
                AgentConnection.backoff(attempt: $0, lostLately: lately, answered: answered)
            }
        }
        XCTAssertEqual(waits(lately: true, answered: false), [2, 2, 2, 2, 2, 2])
        XCTAssertEqual(waits(lately: false, answered: false), [2, 4, 8, 16, 30, 30])
        XCTAssertEqual(waits(lately: true, answered: true), [2, 4, 8, 16, 30, 30],
                       "one that takes the connection and closes it is not fed")
    }

    // MARK: - Trying again for a PC that may have woken

    /// A session is lost, the first try back gets a socket that then fails as
    /// `failure`, and the backoff after it is `retryUnanswered`'s to cut short
    /// or leave. Returns how long the next connection took to arrive after
    /// the call, or nil if none came within `limit`.
    private func arrivalAfterRetry(following failure: POSIXErrorCode,
                                   limit: TimeInterval) throws -> TimeInterval? {
        let lose = DispatchSemaphore(value: 0)
        let host = ScriptedHost { index, connection in
            if index == 0 {
                connection.greetWithoutAuth()
                _ = lose.wait(timeout: .now() + 10)
                connection.close()
            }
            // Later ones say nothing: the test fails the second by hand.
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)
        lose.signal()
        // The first try back, after a backoff of two seconds.
        let second = Date().addingTimeInterval(8)
        while host.connections < 2, Date() < second { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(host.connections, 2)
        // It stops answering: the next backoff, of four seconds, starts here.
        agent.queue.sync { agent.connectionDidWait(.posix(failure)) }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(host.connections, 2)

        let asked = Date()
        agent.retryUnanswered()
        while host.connections < 3, Date().timeIntervalSince(asked) < limit {
            Thread.sleep(forTimeInterval: 0.05)
        }
        return host.connections >= 3 ? Date().timeIntervalSince(asked) : nil
    }

    /// The PC stopped answering, as one asleep does, and may have woken: it
    /// is tried now, not when the backoff comes round.
    func testARetryCutsShortTheBackoffAfterNoAnswer() throws {
        let took = try arrivalAfterRetry(following: .ETIMEDOUT, limit: 2)
        XCTAssertNotNil(took, "the backoff ran on although the PC was asked for again")
    }

    /// A PC that refuses the connection is awake: its backoff is left alone.
    func testARetryLeavesTheBackoffAfterARefusalAlone() throws {
        let took = try arrivalAfterRetry(following: .ECONNREFUSED, limit: 2)
        XCTAssertNil(took, "a backoff that was not for a PC asleep was cut short")
    }

    /// Nor is the wait a busy host asked for: the host said when to come back.
    func testARetryLeavesTheWaitABusyHostAskedForAlone() throws {
        AgentConnection.busyTimingOverride = AgentConnection.BusyTiming(
            patience: 30, firstRetry: 3, longestRetry: 6)
        let host = ScriptedHost { index, connection in
            if index == 0 {
                connection.send(ScriptedHost.busy(holder: "self"))
                Thread.sleep(forTimeInterval: 0.2)
                connection.close()
            } else {
                connection.greetWithoutAuth()
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        let record = StateRecord(agent)
        let waiting = expectation(description: "waiting")
        waiting.assertForOverFulfill = false
        let previous = agent.onState
        agent.onState = { state in
            previous?(state)
            if case .waiting = state { waiting.fulfill() }
        }
        agent.connect()
        wait(for: [waiting], timeout: 5)
        agent.retryUnanswered()
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(host.connections, 1, "knocked again before the wait was up")
        XCTAssertEqual(record.failures, [])
    }

    // MARK: - Helpers

    /// Connect, and wait for the host's first display list.
    // MARK: - Restarting a stream

    /// A stream over, as the PC's answer to its restart is on the way, or
    /// while its next try is waited for: the stream opened since is left alone.
    @MainActor
    func testARestartThePCAnswersLateLeavesTheNextStreamAlone() throws {
        for refusedFirst in [false, true] {
            let asked = Observations()
            let answer = DispatchSemaphore(value: 0)
            let host = ScriptedHost { _, connection in
                guard let greeting = connection.greetAndAuthenticate(token: Self.token) else { return }
                while let record = connection.readRecord(timeout: 10),
                      let plain = try? greeting.channel.openAsHost(record) {
                    let request = ScriptedHost.json(String(decoding: plain, as: UTF8.self))
                    let command = request?["cmd"] as? String ?? ""
                    guard command == "media", request?["op"] as? String == "open" else {
                        // Answered, or the next answer is taken for this one's.
                        connection.sendRecord(#"{"type":"\#(command)","ok":true}"#,
                                              sealedBy: greeting.channel)
                        continue
                    }
                    asked.append("opens", "open")
                    _ = answer.wait(timeout: .now() + 10)
                    connection.sendRecord(#"{"type":"media","ok":false,"message":"not now"}"#,
                                          sealedBy: greeting.channel)
                }
            }
            let port = try host.start()
            defer { host.stop() }
            let first = AgentConnection(host: "::1", port: port, token: Self.token)
            connectAndWaitForGreeting(first)
            let display = try XCTUnwrap(first.displays.first)

            _ = NSApplication.shared
            let app = AppDelegate()
            func stream(from agent: AgentConnection) -> AppWindow {
                app.agent = agent
                app.mediaRequest = .init()
                app.streamConfig = StreamConfig(audio: false)
                app.streamDisplay = display
                let window = AppWindow.unshown(agent: agent)
                app.appWindows = [window]
                return window
            }
            _ = stream(from: first)
            app.recoverMedia(host: "::1", agent: first)
            waitUntil("the PC is asked") { asked.get("opens") != nil }
            if refusedFirst {
                answer.signal()
                waitUntil("the refusal is heard") { !app.recoveringMedia }
            }
            app.leaveHost()

            let window = stream(from: AgentConnection(host: "::1", port: 9))
            window.metalView?.hideStatus()
            answer.signal()
            // The first stream's next try was due two seconds after the refusal.
            RunLoop.main.run(until: Date().addingTimeInterval(refusedFirst ? 2.5 : 0.5))
            XCTAssertEqual(window.metalView?.isShowingStatus, false,
                           "the first stream's trouble was put over the second, refused: \(refusedFirst)")
            XCTAssertFalse(app.recoveringMedia, "the second was restarted, refused: \(refusedFirst)")
            withExtendedLifetime(first) {}
            app.leaveHost()
        }
    }

    // MARK: - Pictures and files in chunks

    /// A file goes a chunk per request, each at the offset the host has, and
    /// what arrives is the file.
    func testAnUploadGoesInChunksAndArrivesWhole() throws {
        let size = AgentConnection.transferChunkBytes * 2 + 12_345
        let bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let file = folder.appendingPathComponent("report.pdf")
        try bytes.write(to: file)
        let seen = Observations()
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            var received = Data()
            var offsets: [Int] = []
            while received.count < size,
                  let request = ScriptedHost.json(connection.readLine(timeout: 5)),
                  request["cmd"] as? String == "upload",
                  let offset = request["offset"] as? Int,
                  let chunk = (request["data"] as? String).flatMap({ Data(base64Encoded: $0) }) {
                offsets.append(offset)
                seen.set("name", request["name"])
                seen.set("total", request["total"])
                guard offset == received.count else { break }
                received.append(chunk)
                connection.send(received.count < size
                    ? #"{"type":"upload","ok":true,"received":\#(received.count)}"#
                    : #"{"type":"upload","ok":true,"done":true,"path":"C:\\\\D\\\\report.pdf"}"#)
            }
            seen.set("offsets", offsets)
            seen.set("received", received)
            Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)

        let done = expectation(description: "uploaded")
        var path: String?
        var progress: [Int64] = []
        agent.upload(file, as: "report.pdf", progress: { progress.append($0) }) {
            path = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        // The scripted host notes what it received after its last reply, so
        // the upload can finish here a moment before it has: waited for, or
        // the check raced it and failed on a slower machine.
        let noted = Date().addingTimeInterval(3)
        while seen.get("received") == nil && Date() < noted {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(path, #"C:\\D\\report.pdf"#)
        XCTAssertEqual(seen.get("offsets") as? [Int],
                       [0, AgentConnection.transferChunkBytes, 2 * AgentConnection.transferChunkBytes])
        XCTAssertEqual(seen.get("received") as? Data, bytes)
        XCTAssertEqual(seen.get("name") as? String, "report.pdf")
        XCTAssertEqual(seen.get("total") as? Int, size)
        XCTAssertEqual(progress.last, Int64(size))
    }

    /// The connection goes and comes back while the next chunk is still being
    /// read, as from a slow server. The PC dropped its part with the old one:
    /// that is the connection's doing, and the file is sent again, not refused.
    func testAnUploadWhoseConnectionWasReplacedDuringAReadIsALoss() throws {
        let file = folder.appendingPathComponent("nas.bin")
        try Data(count: AgentConnection.transferChunkBytes * 3).write(to: file)

        // The second read waits until the connection is back.
        let back = DispatchSemaphore(value: 0)
        let sample = try FileHandle(forReadingFrom: file)
        defer { try? sample.close() }
        let selector = NSSelectorFromString("readDataUpToLength:error:")
        let method = try XCTUnwrap(class_getInstanceMethod(type(of: sample), selector))
        typealias Read = @convention(c) (AnyObject, Selector, Int, UnsafeMutableRawPointer?) -> Unmanaged<NSData>?
        let original = method_getImplementation(method)
        let real = unsafeBitCast(original, to: Read.self)
        var reads = 0
        let slow: @convention(block) (AnyObject, Int, UnsafeMutableRawPointer?) -> Unmanaged<NSData>? = {
            if $1 == AgentConnection.transferChunkBytes {
                reads += 1
                if reads == 2 { _ = back.wait(timeout: .now() + 15) }
            }
            return real($0, selector, $1, $2)
        }
        method_setImplementation(method, imp_implementationWithBlock(slow))
        defer { method_setImplementation(method, original) }

        let host = ScriptedHost { index, connection in
            connection.greetWithoutAuth()
            var written = 0   // as transfer.cpp: dropped with the connection
            while let request = ScriptedHost.json(connection.readLine(timeout: 10)) {
                guard request["cmd"] as? String == "upload", request["abort"] == nil,
                      let offset = request["offset"] as? Int else { continue }
                guard offset == written else {
                    connection.send(#"{"type":"upload","ok":false,"message":"out of order"}"#)
                    continue
                }
                written += AgentConnection.transferChunkBytes
                connection.send(#"{"type":"upload","ok":true,"received":\#(written)}"#)
                if index == 0 {
                    Thread.sleep(forTimeInterval: 0.3)
                    connection.close()
                    return
                }
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)
        agent.onReconnected = { back.signal() }

        let done = expectation(description: "ended")
        var reason: String?
        agent.upload(file, as: "nas.bin", refused: { reason = $0 }) { XCTAssertNil($0); done.fulfill() }
        wait(for: [done], timeout: 20)
        XCTAssertEqual(reason, AgentConnection.connectionLostMidUpload)
    }

    /// A cancelled upload sends no more chunks, and tells the host to delete
    /// the part it has: the window it was dropped on has closed.
    func testACancelledUploadStopsAndAbortsOnTheHost() throws {
        let size = AgentConnection.transferChunkBytes * 3
        let file = folder.appendingPathComponent("big.bin")
        try Data(count: size).write(to: file)
        let seen = Observations()
        let cancellation = AgentConnection.UploadCancellation()
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            var requests: [String] = []
            while let request = ScriptedHost.json(connection.readLine(timeout: 2)),
                  request["cmd"] as? String == "upload" {
                if request["abort"] != nil {
                    requests.append("abort")
                    break
                }
                requests.append("chunk")
                // The window closes while the first chunk is on its way.
                cancellation.cancel()
                connection.send(#"{"type":"upload","ok":true}"#)
            }
            seen.set("requests", requests)
            Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)

        let done = expectation(description: "stopped")
        var path: String? = "unset"
        agent.upload(file, as: "big.bin", cancellation: cancellation) {
            path = $0
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertNil(path)
        let deadline = Date().addingTimeInterval(3)
        while seen.get("requests") == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(seen.get("requests") as? [String], ["chunk", "abort"])
    }

    /// A file that takes its time to be read -- in iCloud still, on a slow
    /// server -- holds up nothing else on the connection, and can be stopped.
    func testAFileSlowToReadHoldsUpNothingElse() throws {
        // A pipe nobody writes to: opening it waits, as such a file's read does.
        let file = folder.appendingPathComponent("slow.bin")
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        let seen = Observations()
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            var commands: [String] = []
            while let request = ScriptedHost.json(connection.readLine(timeout: 2)),
                  let command = request["cmd"] as? String {
                commands.append(command)
                seen.set("commands", commands)
                connection.send(#"{"type":"wakeInfo","ok":true,"adapters":[]}"#)
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)

        let cancellation = AgentConnection.UploadCancellation()
        let stopped = expectation(description: "stopped")
        agent.upload(file, as: "slow.bin", cancellation: cancellation) {
            XCTAssertNil($0)
            stopped.fulfill()
        }
        let answered = expectation(description: "another request is answered meanwhile")
        agent.wakeInfo { _ in answered.fulfill() }
        wait(for: [answered], timeout: 2)
        cancellation.cancel()
        wait(for: [stopped], timeout: 2)
        XCTAssertEqual(seen.get("commands") as? [String], ["wakeInfo"], "nothing of it was sent")
        // Let the open go, so the thread it holds ends.
        let writer = open(file.path, O_WRONLY | O_NONBLOCK)
        if writer >= 0 { close(writer) }
    }

    /// The host's picture comes a chunk at a time for one clipboard sequence,
    /// and a host that refuses midway gives nothing rather than half a PNG.
    func testAPictureIsFetchedInChunksAndAHalfOneIsNothing() throws {
        let size = AgentConnection.transferChunkBytes + 1_000
        let png = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let host = ScriptedHost { index, connection in
            connection.greetWithoutAuth()
            while let request = ScriptedHost.json(connection.readLine(timeout: 3)),
                  request["cmd"] as? String == "clipboardImage",
                  request["seq"] as? Int == 9,
                  let offset = request["offset"] as? Int {
                // The second connection's host has moved on after one chunk.
                if index == 1 && offset > 0 {
                    connection.send(#"{"type":"clipboardImage","ok":false,"message":"changed"}"#)
                    continue
                }
                let chunk = png.subdata(in: offset..<min(offset + AgentConnection.transferChunkBytes, size))
                connection.send(#"{"type":"clipboardImage","ok":true,"seq":9,"total":\#(size),"offset":\#(offset),"data":"\#(chunk.base64EncodedString())"}"#)
            }
            Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start()
        defer { host.stop() }

        for (attempt, expected) in [png, nil].enumerated() {
            let agent = AgentConnection(host: "::1", port: port)
            connectAndWaitForGreeting(agent)
            let done = expectation(description: "fetched \(attempt)")
            var fetched: Data?
            agent.clipboardImage(sequence: 9) {
                fetched = $0
                done.fulfill()
            }
            wait(for: [done], timeout: 10)
            XCTAssertEqual(fetched, expected)
            // Its mark, from the first chunk and the end, is the whole one's.
            let marked = expectation(description: "marked \(attempt)")
            agent.clipboardImageMark(sequence: 9) {
                XCTAssertEqual($0, expected.map(AgentConnection.pictureMark(of:)))
                marked.fulfill()
            }
            wait(for: [marked], timeout: 10)
            agent.disconnect()
        }
    }

    // MARK: - A PC that comes back at another address

    /// Lost at `::1`, where nothing listens any more, and there at 127.0.0.1.
    private func loseAndLook(there: @escaping (Int, ScriptedConnection) -> Void,
                             body: (AgentConnection, ScriptedHost, StateRecord) throws -> Void) throws {
        let lose = DispatchSemaphore(value: 0)
        let old = ScriptedHost { _, connection in
            _ = connection.greetAndAuthenticate(token: Self.token)
            _ = lose.wait(timeout: .now() + 10)
            connection.close()
        }
        let port = try old.start()
        TokenStore.set(Self.token, for: "::1")
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let states = StateRecord(agent)
        connectAndWaitForGreeting(agent)
        XCTAssertEqual(TokenStore.name(for: "::1"), "TEST-PC")
        old.stop()
        lose.signal()
        waitUntil("nothing answers") { states.failures.contains { !$0.contains("dropped") } }
        let new = ScriptedHost(script: there)
        _ = try new.start(on: "127.0.0.1", port: port)
        defer { new.stop() }
        try body(agent, new, states)
    }

    func testAPCAtAnotherAddressIsGoneOnWithThere() throws {
        try loseAndLook(there: { _, connection in
            _ = connection.greetAndAuthenticate(token: Self.token)
            _ = connection.readRecord(timeout: 5)
        }) { agent, new, states in
            var order: [String] = []
            let back = expectation(description: "reconnected")
            agent.onMoved = { order.append($0) }
            agent.onReconnected = { order.append("reconnected"); back.fulfill() }
            agent.look(at: "127.0.0.1")
            wait(for: [back], timeout: 10)
            XCTAssertEqual(order, ["127.0.0.1", "reconnected"])
            XCTAssertEqual(TokenStore.token(for: "127.0.0.1"), Self.token, "paired there now")
            XCTAssertEqual(TokenStore.name(for: "127.0.0.1"), "TEST-PC")
            XCTAssertEqual(new.connections, 1)
        }
    }

    /// Another PC by the same name: no token sheet, no warning, and no end to
    /// the wait for the right one.
    func testAPCThatRefusesTheTokenIsLeftAgain() throws {
        try loseAndLook(there: { _, connection in
            connection.send(#"{"type":"hello","version":2,"host":"TEST-PC","needsAuth":true,"#
                            + #""challenge":"\#(ScriptedHost.randomHex(32))","channelCrypto":2}"#)
            _ = connection.readLine(timeout: 5)
            connection.send(#"{"type":"auth","ok":false}"#)
            _ = connection.readLine(timeout: 5)
        }) { agent, new, states in
            try self.leftAgain(agent, new, states)
        }
    }

    func testAPCByAnotherNameIsLeftAgain() throws {
        let proofs = Observations()
        try loseAndLook(there: { _, connection in
            connection.send(#"{"type":"hello","version":2,"host":"OTHER-PC","needsAuth":true,"#
                            + #""challenge":"\#(ScriptedHost.randomHex(32))","channelCrypto":2}"#)
            if connection.readLine(timeout: 5) != nil { proofs.set("proof", true) }
        }) { agent, new, states in
            try self.leftAgain(agent, new, states)
            XCTAssertNil(proofs.get("proof"), "and given no proof of the token")
        }
    }

    /// In use by another Mac, which it says before it gives a name: the PC
    /// lost may still come back where it was.
    func testAPCInUseByAnotherMacIsLeftAgainAndAskedOnceMoreLater() throws {
        try loseAndLook(there: { _, connection in
            connection.send(#"{"type":"busy","holder":"other","message":"in use"}"#)
            _ = connection.readLine(timeout: 5)
        }) { agent, new, states in
            try self.leftAgain(agent, new, states)
            XCTAssertEqual(agent.ruledOutAddresses, ["127.0.0.1"])
            agent.tryInUseAgain()
            agent.look(at: "127.0.0.1")
            waitUntil("it may be free by now") { new.connections == 2 }
        }
    }

    func testAGreetingWithNoUsableChallengeIsLeftAgain() throws {
        try loseAndLook(there: { _, connection in
            connection.send(#"{"type":"hello","version":2,"host":"TEST-PC","needsAuth":true,"#
                            + #""challenge":"","channelCrypto":2}"#)
            _ = connection.readLine(timeout: 5)
        }) { agent, new, states in
            try self.leftAgain(agent, new, states)
        }
    }

    func testAnAnswerToNoProofIsLeftAgain() throws {
        try loseAndLook(there: { _, connection in
            connection.send(#"{"type":"auth","ok":true}"#)
            _ = connection.readLine(timeout: 5)
        }) { agent, new, states in
            try self.leftAgain(agent, new, states)
        }
    }

    /// The router gave the lost PC's address to another this Mac is paired
    /// with too, there at `10.9.9.9` or at `otherAt`. `stranger` is what that
    /// one does with each connection to `::1`.
    private func loseToAnother(otherAt: String = "10.9.9.9", saying said: String = "OTHER-PC",
                               stranger: @escaping (Int, ScriptedConnection) -> Void,
                               body: (AgentConnection, ScriptedHost, StateRecord, UInt16) throws -> Void) throws {
        let lose = DispatchSemaphore(value: 0)
        let old = ScriptedHost { _, connection in
            _ = connection.greetAndAuthenticate(token: Self.token)
            _ = lose.wait(timeout: .now() + 10)
            connection.close()
        }
        let port = try old.start()
        TokenStore.set(Self.token, for: "::1")
        TokenStore.set(Self.strangersToken, for: otherAt)
        TokenStore.setName("OTHER-PC", for: otherAt)
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        let states = StateRecord(agent)
        connectAndWaitForGreeting(agent)
        old.stop()
        lose.signal()
        waitUntil("nothing answers") { states.failures.contains { !$0.contains("dropped") } }
        let new = ScriptedHost(script: stranger)
        _ = try new.start(port: port)
        defer { new.stop() }
        waitUntil("it is said who answers") { states.failures.contains { $0.contains(said) } }
        try body(agent, new, states, port)
    }
    private static let strangersToken = String(repeating: "cd", count: 32)

    private static func refuseAsAnother(_ connection: ScriptedConnection, sealing: Bool = true,
                                        proofs: Observations? = nil) {
        connection.send(#"{"type":"hello","version":2,"host":"OTHER-PC","needsAuth":true,"#
                        + #""challenge":"\#(ScriptedHost.randomHex(32))""#
                        + (sealing ? #","channelCrypto":2}"# : "}"))
        while connection.readLine(timeout: 5) != nil {
            proofs?.append("proofs", "one")
            connection.send(#"{"type":"auth","ok":false}"#)
        }
    }

    /// The stream must not go on with it, nor end for it.
    private func leftAlone(_ agent: AgentConnection, _ host: ScriptedHost, _ states: StateRecord,
                           saying said: String = "OTHER-PC") {
        waitUntil("the address is tried again") { host.connections >= 2 }
        waitUntil("and left again") { states.failures.filter { $0.contains(said) }.count >= 2 }
        XCTAssertTrue(agent.willReconnect)
        XCTAssertFalse(states.states.contains { if case .needsToken = $0 { return true } else { return false } })
        XCTAssertEqual(TokenStore.token(for: "::1"), Self.token)
        XCTAssertEqual(TokenStore.name(for: "::1"), "TEST-PC")
    }

    func testAnotherPairedPCAtTheOldAddressIsNotGoneOnWith() throws {
        let proofs = Observations()
        try loseToAnother(stranger: { _, connection in
            Self.refuseAsAnother(connection, proofs: proofs)
        }) { agent, host, states, _ in
            agent.onReconnected = { XCTFail("it is another PC") }
            leftAlone(agent, host, states)
            XCTAssertEqual((proofs.get("proofs") as? [String])?.count, 1,
                           "one proof, of the lost PC's own token, and none after its refusal")
            XCTAssertTrue(agent.answeredByAnotherPC)
        }
    }

    func testAnotherPCInUseAtTheOldAddressDoesNotEndTheWait() throws {
        try loseToAnother(stranger: { count, connection in
            if count == 0 { return Self.refuseAsAnother(connection) }
            connection.send(#"{"type":"busy","holder":"other","message":"in use"}"#)
            _ = connection.readLine(timeout: 5)
        }) { agent, host, states, _ in leftAlone(agent, host, states) }
    }

    /// In use from the first knock on, so it never says its name: told by
    /// what it answers to the proof, which it is given once.
    func testAnotherPCInUseAllAlongDoesNotEndTheWait() throws {
        let requests = Observations()
        try loseToAnother(saying: "Another PC", stranger: { _, connection in
            connection.send(ScriptedHost.busy(offering: ScriptedHost.randomHex(32),
                                              namingConnections: true))
            guard connection.readLine(timeout: 5) != nil else { return }
            requests.append("takeovers", "one")
            connection.send(ScriptedHost.busy())
            _ = connection.readLine(timeout: 5)
        }) { agent, host, states, _ in
            leftAlone(agent, host, states, saying: "Another PC")
            XCTAssertEqual((requests.get("takeovers") as? [String])?.count, 1)
        }
    }

    func testAnotherPCThatDoesNotSealAtTheOldAddressDoesNotEndTheWait() throws {
        let proofs = Observations()
        try loseToAnother(stranger: { _, connection in
            Self.refuseAsAnother(connection, sealing: false, proofs: proofs)
        }) { agent, host, states, _ in
            leftAlone(agent, host, states)
            XCTAssertNil(proofs.get("proofs"))
        }
    }

    /// Each has the other's address now: the right one is asked where it is,
    /// under the other's name in this Mac's list, and neither pairing is lost.
    func testTwoPCsThatSwappedAddressesAreToldApart() throws {
        try loseToAnother(otherAt: "127.0.0.1", stranger: { _, connection in
            Self.refuseAsAnother(connection)
        }) { agent, _, _, port in
            let right = ScriptedHost { _, connection in
                _ = connection.greetAndAuthenticate(token: Self.token)
                _ = connection.readRecord(timeout: 5)
            }
            _ = try right.start(on: "127.0.0.1", port: port)
            defer { right.stop() }
            let back = expectation(description: "reconnected")
            agent.onReconnected = { back.fulfill() }
            agent.look(at: "127.0.0.1")
            wait(for: [back], timeout: 10)
            XCTAssertEqual(right.connections, 1)
            XCTAssertEqual(TokenStore.token(for: "127.0.0.1"), Self.token)
            XCTAssertEqual(TokenStore.name(for: "127.0.0.1"), "TEST-PC")
            // What a launcher made for the old address goes by.
            XCTAssertEqual(TokenStore.token(for: "::1"), Self.token)
            XCTAssertEqual(TokenStore.name(for: "::1"), "TEST-PC")
            XCTAssertEqual(TokenStore.token(forPCNamed: "OTHER-PC"), Self.strangersToken)
        }
    }

    private func waitUntil(_ what: String, _ holds: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 15)
        while !holds(), Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        XCTAssertTrue(holds(), what)
    }

    private func leftAgain(_ agent: AgentConnection, _ new: ScriptedHost,
                           _ states: StateRecord) throws {
        agent.onMoved = { _ in XCTFail("it is another PC") }
        agent.look(at: "127.0.0.1")
        waitUntil("it is asked") { new.connections == 1 }
        let failures = states.failures.count
        waitUntil("the old address is tried again") { states.failures.count > failures }
        XCTAssertTrue(agent.willReconnect)
        XCTAssertFalse(states.states.contains { if case .needsToken = $0 { return true } else { return false } },
                       "nobody is asked for a token")
        XCTAssertEqual(TokenStore.token(for: "::1"), Self.token)
        XCTAssertNil(TokenStore.token(for: "127.0.0.1"))
        agent.look(at: "127.0.0.1")
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.5))
        XCTAssertEqual(new.connections, 1, "and it is not asked twice")
    }

    /// Cancelling a dropped socket must not let its asynchronous `.cancelled`
    /// callback emit a duplicate `.disconnected` or overwrite the replacement
    /// socket's `.connecting` / `.connected` state.
    func testStaleCancelledSocketDoesNotEmitSpuriousDisconnectedOverReplacement() throws {
        let host = ScriptedHost { index, connection in
            guard let (_, channel) = connection.greetAndAuthenticate(token: Self.token) else { return }
            while let record = connection.readRecord(timeout: 5),
                  let plain = try? channel.openAsHost(record),
                  let request = ScriptedHost.json(String(decoding: plain, as: UTF8.self)) {
                if index == 0, request["cmd"] as? String == "window" {
                    // Hold the first socket unanswered so dropIfUnanswered drops it.
                    Thread.sleep(forTimeInterval: 2)
                    return
                }
                connection.sendRecord(#"{"type":"pong"}"#, sealedBy: channel)
            }
        }
        let port = try host.start()
        defer { host.stop() }
        TokenStore.set(Self.token, for: "::1")
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }

        let states = StateRecord(agent)
        connectAndWaitForGreeting(agent)

        // Put one quick request in flight that the first socket leaves unanswered.
        agent.windowStatus(id: 1) { _ in }
        var dropped = false
        let dropDone = expectation(description: "dropIfUnanswered")
        agent.dropIfUnanswered(for: 0) {
            dropped = $0
            dropDone.fulfill()
        }
        wait(for: [dropDone], timeout: 5)
        XCTAssertTrue(dropped)

        waitUntil("reconnected on replacement socket") {
            host.connections >= 2 && {
                if case .connected = states.states.last { return true }
                return false
            }()
        }
        // Let any asynchronous `.cancelled` callback from the first socket settle.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))

        let disconnectedCount = states.states.filter {
            if case .disconnected = $0 { return true }
            return false
        }.count
        XCTAssertEqual(disconnectedCount, 1,
                       "expected exactly one .disconnected from dropConnection: \(states.states)")
        if case .connected = states.states.last {} else {
            XCTFail("stale .cancelled overwrote live connection: \(states.states)")
        }
    }

    /// Cancelling an upload blocked on a slow read and then releasing the
    /// `AgentConnection` must invoke `completion` only once when the read
    /// finally unblocks.
    func testCancelledSlowReadInvokesUploadCompletionOnceEvenAfterDealloc() throws {
        let file = folder.appendingPathComponent("slow-cancel.bin")
        XCTAssertEqual(mkfifo(file.path, 0o600), 0)
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            while let _ = connection.readLine(timeout: 2) {
                connection.send(#"{"type":"pong"}"#)
            }
        }
        let port = try host.start()
        defer { host.stop() }

        let countLock = NSLock()
        var completions = 0
        let stopped = expectation(description: "upload stopped once")
        let cancellation = AgentConnection.UploadCancellation()
        var agent: AgentConnection? = AgentConnection(host: "::1", port: port)
        connectAndWaitForGreeting(try XCTUnwrap(agent))

        agent?.upload(file, as: "slow-cancel.bin", cancellation: cancellation) { path in
            XCTAssertNil(path)
            let count: Int = countLock.withLock {
                completions += 1
                return completions
            }
            if count == 1 { stopped.fulfill() }
        }
        // Let FileReader open the FIFO before cancelling.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        cancellation.cancel()
        wait(for: [stopped], timeout: 3)

        agent?.disconnect()
        agent = nil
        // Unblock the FIFO open so reader.next finishes after AgentConnection deallocated.
        let writer = open(file.path, O_WRONLY | O_NONBLOCK)
        if writer >= 0 { close(writer) }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        XCTAssertEqual(countLock.withLock { completions }, 1, "completion was invoked twice")
    }

    /// When a connection drops mid-upload, the replacement connection must not
    /// receive a stale `{"cmd":"upload","abort":1}` queued from the dead upload.
    func testMidUploadDropDoesNotSendStaleAbortOnReplacementConnection() throws {
        let file = folder.appendingPathComponent("two-chunks.bin")
        try Data(repeating: 0x41, count: AgentConnection.transferChunkBytes + 64).write(to: file)
        let seen = Observations()
        let host = ScriptedHost { index, connection in
            connection.greetWithoutAuth()
            var received: [[String: Any]] = []
            while let request = ScriptedHost.json(connection.readLine(timeout: 5)) {
                if index == 0, request["cmd"] as? String == "upload" {
                    let offset = request["offset"] as? Int ?? -1
                    if offset == 0 {
                        connection.send(#"{"type":"upload","ok":true}"#)
                    } else {
                        // Drop socket on chunk 1.
                        return connection.close()
                    }
                } else if index >= 1 {
                    received.append(request)
                    seen.set("second", received)
                    if request["cmd"] as? String == "wakeInfo" {
                        connection.send(#"{"type":"wakeInfo","ok":true,"adapters":[]}"#)
                    } else {
                        connection.send(#"{"type":"pong"}"#)
                    }
                } else {
                    connection.send(#"{"type":"pong"}"#)
                }
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        connectAndWaitForGreeting(agent)

        let failed = expectation(description: "upload failed on drop")
        agent.upload(file, as: "two-chunks.bin") { path in
            XCTAssertNil(path)
            failed.fulfill()
        }
        wait(for: [failed], timeout: 5)

        waitUntil("reconnected on second socket") { host.connections >= 2 && agent.isSessionUp }
        let wakeDone = expectation(description: "wakeInfo on second socket")
        agent.wakeInfo { _ in wakeDone.fulfill() }
        wait(for: [wakeDone], timeout: 5)

        let secondCommands = (seen.get("second") as? [[String: Any]] ?? [])
        let sentAbort = secondCommands.contains {
            $0["cmd"] as? String == "upload" && ($0["abort"] as? Int == 1 || $0["abort"] as? Bool == true)
        }
        XCTAssertFalse(sentAbort, "stale upload abort leaked onto the replacement connection: \(secondCommands)")
    }

    private func connectAndWaitForGreeting(_ agent: AgentConnection) {
        let greeted = expectation(description: "first greeting")
        greeted.assertForOverFulfill = false
        agent.onDisplays = { _ in greeted.fulfill() }
        agent.connect()
        wait(for: [greeted], timeout: 5)
        agent.onDisplays = nil
    }
}

/// What a connection reported, in order. Its callbacks arrive on the main
/// queue, where the test reads it.
final class StateRecord {
    private(set) var states: [AgentConnection.State] = []
    /// Called for the first failure only. A second is for the test to count in
    /// `failures`, not to fulfil an expectation twice.
    var onFailure: ((String) -> Void)?

    init(_ agent: AgentConnection) {
        agent.onState = { [weak self] state in
            guard let self else { return }
            self.states.append(state)
            if case .failed(let message) = state, self.failures.count == 1 {
                self.onFailure?(message)
            }
        }
    }

    var failures: [String] {
        states.compactMap { if case .failed(let message) = $0 { return message } else { return nil } }
    }

    var waits: [String] {
        states.compactMap { if case .waiting(let message) = $0 { return message } else { return nil } }
    }
}

/// What a host's connections saw, written from their threads and read by the
/// test once they are done.
final class Observations {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    func set(_ key: String, _ value: Any?) {
        lock.lock()
        defer { lock.unlock() }
        values[key] = value
    }

    func append(_ key: String, _ value: String) {
        lock.lock()
        defer { lock.unlock() }
        values[key] = (values[key] as? [String] ?? []) + [value]
    }

    func get(_ key: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return values[key]
    }
}

/// A host that serves each connection with a script of its own, on a thread of
/// its own, listening on IPv6 loopback only.
final class ScriptedHost {
    private let queue = DispatchQueue(label: "ScriptedHost")
    private let script: (Int, ScriptedConnection) -> Void
    private var listener: NWListener?
    private let lock = NSLock()
    private var accepted: [ScriptedConnection] = []

    /// - Parameter script: run for each connection, with how many came before it.
    init(script: @escaping (Int, ScriptedConnection) -> Void) {
        self.script = script
    }

    /// How many connections have arrived.
    var connections: Int {
        lock.lock()
        defer { lock.unlock() }
        return accepted.count
    }

    /// - Parameter address: where to listen; IPv6 loopback unless a test
    ///   needs an address that is not this machine's loopback.
    /// - Parameter port: one to take, for a second address of the same PC.
    func start(on address: NWEndpoint.Host = "::1", port wanted: UInt16? = nil) throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = wanted != nil
        parameters.requiredLocalEndpoint = .hostPort(
            host: address, port: wanted.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            let scripted = ScriptedConnection(connection, queue: self.queue)
            self.lock.lock()
            let index = self.accepted.count
            self.accepted.append(scripted)
            self.lock.unlock()
            DispatchQueue.global().async { self.script(index, scripted) }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, case .ready = listener.state, let port = listener.port?.rawValue else {
            throw NWError.posix(.EADDRNOTAVAIL)
        }
        return port
    }

    func stop() {
        lock.lock()
        let all = accepted
        lock.unlock()
        all.forEach { $0.close() }
        listener?.cancel()
        listener = nil
    }

    // MARK: What the agent says

    static let anotherMac = "TEST-PC is already streaming to another Mac. Disconnect there first."
    static let sameMac = "TEST-PC is still letting go of this Mac's last connection."

    static let unproved = "TEST-PC is waiting for a pairing token on another connection. If "
        + "SolStream is open on another Mac, close it there, then connect again."

    static let displays = #"{"type":"displays","displays":[{"name":"\\\\.\\DISPLAY1","adapter":"x","#
        + #""x":0,"y":0,"w":1920,"h":1080,"primary":true,"captured":true}]}"#
    static let windows = #"{"type":"windows","windows":[{"id":1,"pid":2,"title":"Notepad","#
        + #""class":"C","app":"C:\\Notepad.lnk","x":0,"y":0,"w":10,"h":10}]}"#

    /// A refusal as the agent words it: as every host has always sent it with
    /// neither argument, with the offer of a takeover, or naming the holder.
    /// - Parameter namingConnections: whether the offer is from a host that
    ///   knows a Mac's connections by name.
    static func busy(offering challenge: String? = nil, namingConnections: Bool = false,
                     holder: String? = nil, message: String? = nil) -> String {
        var fields: [String: Any] = ["type": "busy", "virtualDisplay": false]
        fields["message"] = message ?? (holder == "self" ? sameMac : anotherMac)
        if let challenge {
            fields["takeover"] = 1
            fields["challenge"] = challenge
            if namingConnections { fields["takeoverSession"] = 1 }
        }
        if let holder { fields["holder"] = holder }
        let data = try! JSONSerialization.data(withJSONObject: fields)
        return String(decoding: data, as: UTF8.self)
    }

    /// The offer while the place is held by a connection that has proved
    /// nothing.
    static func busyUnproved(offering challenge: String) -> String {
        busy(offering: challenge, namingConnections: true, holder: "self", message: unproved)
    }

    static func randomHex(_ count: Int) -> String {
        (0..<count).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    static func json(_ line: String?) -> [String: Any]? {
        guard let line else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }
}

/// One connection to the scripted host, read a line or a record at a time.
final class ScriptedConnection {
    private let connection: NWConnection
    private let condition = NSCondition()
    private var received = Data()
    private var closed = false

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        connection.start(queue: queue)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            let ended = isComplete || error != nil
            self.condition.lock()
            if let data { self.received.append(data) }
            if ended { self.closed = true }
            self.condition.broadcast()
            self.condition.unlock()
            if !ended { self.receive() }
        }
    }

    func send(_ line: String) {
        connection.send(content: Data((line + "\n").utf8), completion: .contentProcessed { _ in })
    }

    func sendRecord(_ message: String, sealedBy channel: ChannelCrypto) {
        let record = try! channel.sealAsHost(Data(message.utf8))
        connection.send(content: record, completion: .contentProcessed { _ in })
    }

    func close() {
        connection.cancel()
    }

    /// Everything received and not yet read.
    var buffered: Data {
        condition.lock()
        defer { condition.unlock() }
        return received
    }

    func readLine(timeout: TimeInterval) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let newline = received.firstIndex(of: 0x0A) {
                let line = received[received.startIndex..<newline]
                received.removeSubrange(received.startIndex...newline)
                return String(decoding: line, as: UTF8.self)
            }
            if closed || !condition.wait(until: deadline) { return nil }
        }
    }

    /// One length-prefixed record, still sealed. Nil for anything that is not
    /// one -- cleartext JSON reads as a length far past any record's.
    func readRecord(timeout: TimeInterval) -> Data? {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        while true {
            if received.count >= 4 {
                let length = received.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard length > 0, length <= ChannelCrypto.maxMessage + 64 else { return nil }
                if received.count >= 4 + length {
                    let record = received.prefix(4 + length)
                    received.removeFirst(4 + length)
                    return Data(record)
                }
            }
            if closed || !condition.wait(until: deadline) { return nil }
        }
    }

    /// The greeting of a host that asks for no token.
    func greetWithoutAuth() {
        send(#"{"type":"hello","version":2,"host":"TEST-PC","needsAuth":false}"#)
        send(ScriptedHost.displays)
    }

    /// The greeting, auth v2 and the channel keys, as the agent does them, and
    /// the display list sealed under those keys. Nil, having closed nothing,
    /// when the Mac's first line is not a proof of `token`.
    /// - Parameter early: lines to send ahead of the greeting, and again
    ///   between the Mac's proof and the reply to it.
    /// - Parameter refusingFirst: refuse the first proof, whatever it proves,
    ///   and take the next.
    /// - Parameter displays: the display list.
    /// - Parameter beforeAnswer: run with the Mac's proof in and not answered.
    @discardableResult
    func greetAndAuthenticate(token: String, early: [String] = [], refusingFirst: Bool = false,
                              displays: String = ScriptedHost.displays,
                              beforeAnswer: () -> Void = {})
        -> (auth: [String: Any], channel: ChannelCrypto)? {
        let challenge = ScriptedHost.randomHex(32)
        early.forEach(send)
        send(#"{"type":"hello","version":2,"host":"TEST-PC","needsAuth":true,"#
             + #""challenge":"\#(challenge)","channelCrypto":2}"#)
        if refusingFirst {
            guard readLine(timeout: 5) != nil else { return nil }
            send(#"{"type":"auth","ok":false}"#)
        }
        let proofLine = readLine(timeout: 5)
        beforeAnswer()
        early.forEach(send)
        guard let auth = ScriptedHost.json(proofLine),
              auth["cmd"] as? String == "auth",
              let nonce = auth["cnonce"] as? String,
              let clientPublic = Data(smtHex: auth["cpub"] as? String ?? ""),
              let proof = auth["proof"] as? String,
              let tokenBytes = Data(smtHex: token),
              let challengeBytes = Data(smtHex: challenge),
              let nonceBytes = Data(smtHex: nonce) else { return nil }
        var message = Data("SolStream agent auth v2".utf8)
        message += challengeBytes
        message += nonceBytes
        let expected = HMAC<SHA256>.authenticationCode(for: message,
                                                       using: SymmetricKey(data: tokenBytes))
        guard Data(expected).smtHex == proof,
              let peer = try? P256.KeyAgreement.PublicKey(x963Representation: clientPublic) else {
            return nil
        }
        let hostKey = P256.KeyAgreement.PrivateKey()
        guard let shared = try? hostKey.sharedSecretFromKeyAgreement(with: peer),
              let channel = ChannelCrypto(token: token, challenge: challenge, clientNonce: nonce,
                                          clientPublic: clientPublic,
                                          hostPublic: hostKey.publicKey.x963Representation,
                                          secret: shared.withUnsafeBytes { Data($0) }) else {
            return nil
        }
        send(#"{"type":"auth","ok":true,"channelCrypto":2,"#
             + #""hpub":"\#(hostKey.publicKey.x963Representation.smtHex)","#
             + #""hauth":"\#(channel.hostAuth)"}"#)
        sendRecord(displays, sealedBy: channel)
        return (auth, channel)
    }
}
