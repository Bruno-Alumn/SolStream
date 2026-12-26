import XCTest
@testable import MediaSession
@testable import SolStreamClient

/// What the PC says is wrong at its end, off the wire and into words.
final class HostNotesTests: XCTestCase {
    /// The bytes TestHostStat in updater_tests.cpp packs.
    private func stat(_ conditions: UInt8) -> Data {
        Data([0x41, conditions, 0, 0, 1, 2, 3, 4,
              0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])
    }

    func testTheReportIsReadAsTheHostWritesIt() throws {
        let well = try XCTUnwrap(SMTHostStat(plaintext: stat(0)))
        XCTAssertEqual(well.inputAck, 0x01020304)
        XCTAssertEqual(well.conditions, [], "what every host before the conditions sends")
        XCTAssertEqual(SMTHostStat(plaintext: stat(1))?.conditions, .noSoundDevice)
        XCTAssertEqual(SMTHostStat(plaintext: stat(2))?.conditions, .softwareEncoder)
        XCTAssertEqual(SMTHostStat(plaintext: stat(3))?.conditions,
                       [.noSoundDevice, .softwareEncoder])
    }

    func testTheCountOfLettingsGoIsReadAndOnlyANewerOneIsNews() {
        XCTAssertEqual(SMTHostStat(plaintext: stat(0))?.lettingsGo, 0, "what an older host sends")
        XCTAssertEqual(SMTHostStat(plaintext: Data([0x41, 0, 1, 2, 0, 0, 0, 7]))?.lettingsGo, 0x0102)
        XCTAssertTrue(SMTHostStat.hasLetGo(1, since: 0))
        XCTAssertFalse(SMTHostStat.hasLetGo(1, since: 1))
        XCTAssertFalse(SMTHostStat.hasLetGo(0, since: 1), "a report that came late")
        XCTAssertTrue(SMTHostStat.hasLetGo(0, since: 0xFFFF))
    }

    /// A newer host's conditions are neither shown nor in the way of the
    /// acknowledgement, and one too short for that is refused, as before.
    func testUnknownConditionsAndShortReports() throws {
        let newer = try XCTUnwrap(SMTHostStat(plaintext: stat(0xFE)))
        XCTAssertEqual(newer.conditions, .softwareEncoder)
        XCTAssertEqual(newer.inputAck, 0x01020304)
        XCTAssertNotNil(SMTHostStat(plaintext: stat(1).prefix(8)))
        XCTAssertNil(SMTHostStat(plaintext: stat(1).prefix(7)))
        XCTAssertNil(SMTHostStat(plaintext: Data()))
        // A slice whose indices do not start at zero.
        XCTAssertEqual(SMTHostStat(plaintext: (Data([9, 9]) + stat(1)).dropFirst(2))?.inputAck,
                       0x01020304)
    }

    func testEachIsSaidOnceAStream() {
        var notes = HostNotes()
        XCTAssertNil(notes.next)
        notes.conditions = [.noSoundDevice, .softwareEncoder]
        XCTAssertEqual(notes.next, .noSoundDevice)
        XCTAssertEqual(notes.next, .noSoundDevice, "offered until it has been seen")
        notes.told(.noSoundDevice)
        XCTAssertEqual(notes.next, .softwareEncoder)
        notes.told(.softwareEncoder)
        XCTAssertNil(notes.next)

        // A restarted session says it all again; the person has heard it.
        notes.conditions = []
        notes.conditions = [.noSoundDevice, .softwareEncoder]
        XCTAssertNil(notes.next)
        // The next stream starts afresh.
        notes = HostNotes()
        notes.conditions = .softwareEncoder
        XCTAssertEqual(notes.next, .softwareEncoder)
    }

    func testOneThatPassedUnseenIsNotSaid() {
        var notes = HostNotes()
        notes.conditions = .noSoundDevice
        notes.conditions = []
        XCTAssertNil(notes.next)
        notes.conditions = .noSoundDevice
        XCTAssertEqual(notes.next, .noSoundDevice, "never shown, so still to say")
    }

    func testEachHasItsOwnWords() {
        XCTAssertEqual(HostNotes.text(for: .noSoundDevice),
                       "The PC has no sound output it can use, so the stream is silent. Connect "
                       + "headphones, speakers or a monitor with sound to the PC.")
        XCTAssertEqual(HostNotes.text(for: .softwareEncoder),
                       "The PC is encoding this stream on its processor, not its graphics card, so "
                       + "it may be slow. A lower frame rate in SolStream's Settings can help.")
    }
}
