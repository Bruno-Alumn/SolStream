import AudioToolbox
import IOKit.pwr_mgt
import XCTest
import SolStreamLogging
@testable import AgentChannel
@testable import AudioRenderer
@testable import InputCapture
@testable import SolStreamClient

extension XCTestCase {
    /// Settings of this test's own, gone when it ends. Named by a path: a suite
    /// with a plain name leaves a file in ~/Library/Preferences, emptied or not.
    func ownDefaults() throws -> UserDefaults {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SolStreamTests/\(UUID().uuidString)", isDirectory: true)
        let path = folder.appendingPathComponent("defaults").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: path))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: path)
            try? FileManager.default.removeItem(at: folder)
        }
        return defaults
    }
}

/// The tests run on somebody's Mac, and leave what is theirs alone.
final class TestRunTests: XCTestCase {
    func testSettingsAreNotTheMacs() {
        let own = UserDefaults.solStream
        XCTAssertFalse(own === UserDefaults.standard)
        // Different from what the Mac has, whatever that is.
        let key = "SolStream.gamingSensitivity"
        let macs = UserDefaults.standard.object(forKey: key) as? Double
        let before = InputCapture.gamingSensitivity
        defer { InputCapture.gamingSensitivity = before }
        InputCapture.gamingSensitivity = macs == 2 ? 3 : 2
        XCTAssertEqual(own.double(forKey: key), InputCapture.gamingSensitivity)
        XCTAssertEqual(UserDefaults.standard.object(forKey: key) as? Double, macs)
    }

    /// Nothing may go round `UserDefaults.solStream`.
    func testNothingUsesTheMacsSettings() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let package = tests.deletingLastPathComponent().deletingLastPathComponent()
        var looked = 0
        for folder in [package.appendingPathComponent("Sources"), tests] {
            let files = try XCTUnwrap(FileManager.default.enumerator(
                at: folder, includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                let name = file.lastPathComponent
                if ["TestRun.swift", "TestRunTests.swift"].contains(name) { continue }
                looked += 1
                let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
                for (index, line) in lines.enumerated()
                where line.contains("UserDefaults.standard") || line.contains("Defaults = .standard") {
                    XCTFail("\(name):\(index + 1) uses the Mac's own settings, not UserDefaults.solStream")
                }
            }
        }
        XCTAssertGreaterThan(looked, 100, "the sources were not found")
    }

    /// Forgetting a PC deletes its launchers, and a file from it is written
    /// where files from it go: a test that does either and gives no folder is
    /// not let near the ones in use.
    func testLaunchersAndFilesAreNotInTheHomeFolder() throws {
        let home = try XCTUnwrap(TestRun.home).path
        XCTAssertFalse(home.hasPrefix(NSHomeDirectory()))
        XCTAssertTrue(AppLauncher.folder.path.hasPrefix(home))
        XCTAssertTrue(FileReceiver.folder.path.hasPrefix(home))
    }

    /// An old token in it is this person's, and no test may come out otherwise
    /// for it.
    func testTheKeychainIsNotLookedInto() {
        let anything: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                       kSecReturnAttributes as String: true,
                                       kSecMatchLimit as String: kSecMatchLimitOne]
        XCTAssertEqual(TokenStore.keychainLookup(anything), errSecItemNotFound)
    }

    // The next three hold the other way round on GitHub's Macs, where the real
    // thing is tested.
    private let isOnGitHub = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"

    /// Nothing plays through the speakers or the headset in use, silence
    /// included.
    func testSoundGoesToNoDevice() throws {
        let renderer = AudioRenderer()
        defer { renderer.stop() }
        XCTAssertNil(renderer.failure)
        let unit = try XCTUnwrap(renderer.audioUnit)
        var output = AudioComponentDescription()
        AudioComponentGetDescription(AudioComponentInstanceGetComponent(unit), &output)
        XCTAssertEqual(output.componentSubType,
                       isOnGitHub ? kAudioUnitSubType_DefaultOutput : kAudioUnitSubType_GenericOutput)
    }

    /// Files cross and streams play in the tests, and the Mac may sleep.
    func testNothingKeepsTheMacAwake() {
        let files = TransferHold(), stream = StayAwake()
        files.set(true, for: "a file")
        stream.hold()
        defer {
            files.set(false, for: "a file")
            stream.release()
        }
        XCTAssertTrue(files.isHeld && stream.isHeld)
        var holds: Unmanaged<CFDictionary>?
        IOPMCopyAssertionsByProcess(&holds)
        let all = holds?.takeRetainedValue() as? [NSNumber: Any]
        let own = all?[NSNumber(value: ProcessInfo.processInfo.processIdentifier)]
        XCTAssertEqual(own != nil, isOnGitHub)
    }

    /// The id macOS gives a file as it enters it in the record of what this
    /// account has downloaded is the last thing in the file's mark.
    func testNoFileIsEnteredInTheRecordOfDownloads() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("hi".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        FileReceiver.markDownloaded(file)
        var mark = [UInt8](repeating: 0, count: 200)
        let length = getxattr(file.path, "com.apple.quarantine", &mark, mark.count, 0, 0)
        let fields = String(decoding: mark.prefix(max(length, 0)), as: UTF8.self).components(separatedBy: ";")
        XCTAssertEqual(fields.count, 4, "\(fields)")
        XCTAssertEqual(fields.last?.isEmpty, !isOnGitHub)
    }
}
