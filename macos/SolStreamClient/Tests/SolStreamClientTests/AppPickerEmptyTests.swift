import AppKit
import XCTest
@testable import SolStreamClient

/// An empty app list says why, and how to get out of it.
final class AppPickerEmptyTests: XCTestCase {
    func testASearchThatMatchesNothingSaysSo() {
        XCTAssertEqual(AppPicker.emptyText(query: "zzz", hasPresented: true),
                       "Nothing on the PC matches \u{201C}zzz\u{201D}.")
        XCTAssertEqual(AppPicker.emptyText(query: "zzz", hasPresented: true, isIncomplete: true),
                       "Nothing listed matches \u{201C}zzz\u{201D}.")
        XCTAssertNil(AppPicker.emptyText(query: "", hasPresented: true, isIncomplete: true))
    }

    func testAnEmptyPCSaysSo() {
        XCTAssertEqual(AppPicker.emptyText(query: "", hasPresented: true),
                       "The PC has no open windows or apps to show.")
    }

    /// The footer counts what there is, and leaves the rest to the list.
    func testTheFooterDoesNotCountWhatThereIsNoneOf() {
        XCTAssertEqual(AppPicker.countsText(windows: 2, apps: 8), "2 windows open · 8 apps")
        XCTAssertEqual(AppPicker.countsText(windows: 1, apps: 0), "1 window open")
        XCTAssertEqual(AppPicker.countsText(windows: 0, apps: 1), "1 app")
        XCTAssertEqual(AppPicker.countsText(windows: 0, apps: 0), "")
    }

    private func text(in picker: AppPicker) -> [String] {
        func all(_ view: NSView) -> [String] {
            if view.isHidden { return [] }
            return ((view as? NSTextField).map { [$0.stringValue] } ?? [])
                + view.subviews.flatMap(all)
        }
        return picker.window.contentView.map(all) ?? []
    }

    /// The wait for the first list is said where the list will be, and only
    /// while nothing else has been said of it.
    func testTheWaitIsSaidInTheListAndEndsWithIt() {
        let asking = "Asking the PC what it can run…"
        func picker() -> AppPicker { AppPicker(host: "pc", onChoose: { _ in }, onCancel: {}) }

        let filled = picker()
        XCTAssertTrue(text(in: filled).contains(asking))
        XCTAssertEqual(filled.statusText, "")
        filled.present(windows: [], apps: [])
        XCTAssertFalse(text(in: filled).contains(asking))

        let failed = picker()
        failed.showFailure("Can't reach pc.", isConnection: true)
        XCTAssertFalse(text(in: failed).contains(asking))

        let waiting = picker()
        waiting.showWaiting("Waiting for pc…")
        XCTAssertFalse(text(in: waiting).contains(asking))

        let opening = picker()
        opening.showBusy("Opening…", key: "x")
        XCTAssertFalse(text(in: opening).contains(asking))
    }

    /// Nothing is said to be missing before the list arrives.
    func testNothingBeforeTheListArrives() {
        XCTAssertNil(AppPicker.emptyText(query: "", hasPresented: false))
        XCTAssertNil(AppPicker.emptyText(query: "zzz", hasPresented: false))
    }
}
