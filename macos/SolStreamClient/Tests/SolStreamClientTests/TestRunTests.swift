import XCTest
import SolStreamLogging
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
}
