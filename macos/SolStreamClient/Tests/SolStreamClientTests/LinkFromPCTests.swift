import XCTest
@testable import AgentChannel

/// Which links from the PC this Mac opens: web and mail, nothing else.
final class LinkFromPCTests: XCTestCase {
    /// The link this Mac's browser or mail app is given, if it is given one.
    private func opened(_ text: String) -> URL? {
        guard case .open(let url) = AgentConnection.linkFromHost(text) else { return nil }
        return url
    }

    func testWebAndMailLinksOpen() {
        XCTAssertNotNil(opened("https://example.com/a?b=c"))
        XCTAssertNotNil(opened("HTTP://example.com"))
        XCTAssertNotNil(opened("mailto:someone@example.com"))
    }

    /// Whatever the host sends, nothing that runs or reads something on the Mac.
    func testAnythingElseIsRefused() {
        for text in ["file:///etc/passwd", "javascript:alert(1)", "ssh://host",
                     "x-apple.systempreferences:", "smb://server/share", "https://",
                     "mailto:", "https://example.com/a b", "https://example.com/\n", "",
                     "https://example.com/" + String(repeating: "a", count: 9000)] {
            XCTAssertNil(opened(text), text)
        }
    }

    /// A link to the PC's own machine reaches this Mac's if opened here, and
    /// a name and password in a link are only ever a disguise: refused.
    func testLinksToThisMachineOrWithCredentialsAreRefused() {
        for text in ["http://localhost:8080/", "http://LOCALHOST/", "http://127.0.0.1/admin",
                     "http://127.1.2.3/", "http://[::1]:3000/", "http://0.0.0.0/",
                     "http://app.localhost/", "http://[::ffff:127.0.0.1]/",
                     "https://user:pass@example.com/", "https://user@example.com/",
                     "https://@example.com/", "http://localhost:3000@evil.com/",
                     // Bytes that are no text, and a name all the same.
                     "https://bank.example%FF@evil.com/", "https://a:%C3@evil.com/", "https://%FF@evil.com/",
                     // Every spelling a browser reads as loopback.
                     "http://2130706433/", "http://0x7f000001/", "http://0177.0.0.1/",
                     "http://127.1/", "http://0x7f.1/", "http://0/", "http://localhost./",
                     "http://127.0.0.1./", "http://[0:0::1]/",
                     "http://[0000:0000:0000:0000:0000:0000:0000:0001]/",
                     "http://[::ffff:7f00:1]/", "http://[::127.0.0.1]/", "http://[::1%25lo0]/",
                     "http://[::]/"] {
            XCTAssertNil(opened(text), text)
        }
        // Other machines on the network, and names merely starting alike, open.
        for text in ["http://192.168.1.1/", "http://nas.local/", "http://127.example.com/",
                     "https://localhostel.com/", "http://10.0.0.5:8080/", "http://cafe/",
                     "http://deadbeef.de/", "http://[2001:db8::1]/", "http://[::ffff:c0a8:101]/",
                     "http://3232235777/"] {
            XCTAssertNotNil(opened(text), text)
        }
    }

    /// What a browser reads is what counts. It undoes the encoding of a host
    /// and takes its odd letters for plain ones: each of these is "localhost",
    /// 127.0.0.1 or 0.0.0.0 to one, and most were opened.
    func testAnAddressSpelledOddlyIsReadAsABrowserReadsIt() {
        for text in ["http://%EF%BD%8Cocalhost/",       // a full-width l
                     "http://%EF%BC%AC%EF%BC%AFCALHOST:3000/",
                     "http://local%C2%ADhost/",         // a soft hyphen
                     "http://local%E2%81%A0host/",      // a word joiner
                     "http://localhost%E3%80%82/",      // an ideographic full stop
                     "http://app.%E2%93%9Bocalhost/",   // a circled l
                     "http://127%E3%80%820%E3%80%820%E3%80%821/", "http://127%EF%BC%8E1/",
                     "http://%EF%BC%91%EF%BC%92%EF%BC%97.1/",
                     "http://%6c%6f%63%61%6c%68%6f%73%74/", "http://127.0.0.1%2E/",
                     "http://0%787f.1/",
                     "http://\u{24DB}\u{24DE}\u{24D2}\u{24D0}\u{24DB}\u{24D7}\u{24DE}\u{24E2}\u{24E3}/",
                     "http://\u{FF11}\u{FF12}\u{FF17}\u{3002}0\u{3002}0\u{3002}1/",
                     // "0x" with nothing after it is 0.
                     "http://0x/", "http://0X./", "http://0.0x.0x/", "http://0x7f.0x.0X.1/"] {
            XCTAssertEqual(AgentConnection.linkFromHost(text), .hostItself, text)
        }
    }

    /// And other names, spelled any way, still open: as the plain name, with
    /// the rest of the link as it came.
    func testOtherNamesOpenHoweverSpelled() {
        for (text, url) in [
            ("https://m%C3%BCnchen.de/a%2Fb?x=%20#y", "https://xn--mnchen-3ya.de/a%2Fb?x=%20#y"),
            ("https://münchen.de/", "https://xn--mnchen-3ya.de/"),
            ("https://%77%77%77.example.com/", "https://www.example.com/"),
            ("https://example%2Ecom:8443/", "https://example.com:8443/"),
        ] {
            XCTAssertEqual(opened(text)?.absoluteString, url)
        }
        for text in ["https://example.com/a%2Fb/../c?q=%C3%BC&r=http://localhost/#/x",
                     "http://my_host.Example.com:8080", "http://[2001:db8::1]:8080/a",
                     "https://xn--mnchen-3ya.de/", "https://0x.example.com/"] {
            XCTAssertEqual(opened(text)?.absoluteString, text)
        }
    }

    /// A link often comes half escaped: the PC makes each space "%20" and
    /// leaves the rest. Where `URL` had to escape a "[" it escaped that "%" as
    /// well, and the site was asked for "foo%20bar".
    func testALinksOwnEscapesAreKept() {
        for (text, url) in [
            ("https://example.com/items?filter[name]=foo%20bar",
             "https://example.com/items?filter%5Bname%5D=foo%20bar"),
            ("https://example.com/Café%20menu.pdf", "https://example.com/Caf%C3%A9%20menu.pdf"),
            ("https://example.com?q=100%&x=a%20b%2", "https://example.com?q=100%25&x=a%20b%252"),
            ("https://example.com/a#/docs#part%20two", "https://example.com/a#/docs%23part%20two"),
            ("https://m%C3%BCnchen.de/%C3%BC|%20", "https://xn--mnchen-3ya.de/%C3%BC%7C%20"),
            // Accents over the "/", the "?" and the "#".
            ("https://example.com/\u{301}%20?\u{301}%20#\u{301}%20",
             "https://example.com/%CC%81%20?%CC%81%20#%CC%81%20"),
            ("mailto:a@example.com?subject=[Ticket%2012]%20Help",
             "mailto:a@example.com?subject=%5BTicket%2012%5D%20Help"),
        ] {
            XCTAssertEqual(opened(text)?.absoluteString, url)
        }
    }

    /// To a browser "\" is "/" up to the query, and it ends the host.
    func testABackslashIsASlash() {
        for (text, url) in [
            ("https://example.com/files\\report%202.pdf?a\\b", "https://example.com/files/report%202.pdf?a%5Cb"),
            ("https://example.com\\files", "https://example.com/files"),
            ("https://example.com\\@localhost/", "https://example.com/@localhost/"),
        ] {
            XCTAssertEqual(opened(text)?.absoluteString, url)
        }
        XCTAssertEqual(AgentConnection.linkFromHost("http://localhost\\.example.com/"), .hostItself)
    }

    /// No name at all once decoded: a browser refuses these, or would read
    /// another address than the one checked.
    func testAHostWithNoPlainSpellingIsRefused() {
        for text in ["http://a%2Fb.com/", "http://localhost%2F.example.com/",
                     "http://example.com%40localhost/", "http://localhost%23.example.com/",
                     "http://localhost%3A80/", "http://a%253a.com/", "http://a%00b/",
                     "http://a%20b/", "http://[::1%25en0]/", "http://[::1%25%CC%81en0]/",
                     "http://[::1%25%E2%80%8C]/", "http://%5B::1%5D/"] {
            XCTAssertEqual(AgentConnection.linkFromHost(text), .refused, text)
        }
    }

    /// The person is told why: a link to the PC itself, or one that opens
    /// nowhere here.
    func testALinkToThePCIsToldFromOneThatIsRefused() {
        for text in ["http://localhost:3000/", "https://127.0.0.1/", "http://[::1]/"] {
            XCTAssertEqual(AgentConnection.linkFromHost(text), .hostItself, text)
        }
        for text in ["https://user@example.com/", "file:///etc/passwd", "https://", "mailto:"] {
            XCTAssertEqual(AgentConnection.linkFromHost(text), .refused, text)
        }
    }

    /// A host asking for no token may be talked to only at this machine's
    /// own loopback -- judged by the address dialled.
    func testOnlyLoopbackMayGoWithoutAToken() {
        for address in ["127.0.0.1", "::1", "localhost", "127.0.0.2"] {
            XCTAssertTrue(AgentConnection.mayGoWithoutToken(dialled: address), address)
        }
        for address in ["192.168.1.5", "100.64.0.7", "desktop-pc", "desktop-pc.local",
                        "fd7a:115c::1", "10.0.0.1"] {
            XCTAssertFalse(AgentConnection.mayGoWithoutToken(dialled: address), address)
        }
    }
}
