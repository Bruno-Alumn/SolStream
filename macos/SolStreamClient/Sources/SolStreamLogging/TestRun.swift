import Foundation

/// Whether this process is a test: XCTest, or the real app started by one.
///
/// The Mac the tests run on is somebody's. What SolStream keeps on it between
/// runs, a test run keeps in a folder of its own, in the temporary one.
public enum TestRun {
    /// XCTest is loaded into the test runner and never into the app -- so the
    /// app the UI tests launch says so with `SOLSTREAM_TOKEN_DIR`, which keeps
    /// its pairing tokens apart too (see TokenStore).
    public static let isOn = NSClassFromString("XCTestCase") != nil
        || ProcessInfo.processInfo.environment["SOLSTREAM_TOKEN_DIR"].map { !$0.isEmpty } == true

    /// This process's own, standing in for the home folder; nil in the app.
    public static let home: URL? = isOn
        ? FileManager.default.temporaryDirectory
            .appendingPathComponent("SolStreamTests/\(UUID().uuidString)", isDirectory: true)
        : nil

    /// Whether this process may use the Mac as the app does: play through its
    /// speakers, keep it awake, enter a file in its record of downloads. Of the
    /// test runs only those on GitHub, whose Macs are nobody's, and where the
    /// real thing is tested.
    public static let mayUseTheMac = !isOn
        || ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"
}

public extension UserDefaults {
    /// Where SolStream keeps its settings: the app's own, and those of nobody
    /// in a test run. Tests set and clear settings all the time, several runs
    /// of them at once.
    static let solStream: UserDefaults = {
        // By its path: a suite with a plain name is a file in ~/Library/Preferences.
        guard let home = TestRun.home else { return .standard }
        return UserDefaults(suiteName: home.appendingPathComponent("settings").path)!
    }()
}
