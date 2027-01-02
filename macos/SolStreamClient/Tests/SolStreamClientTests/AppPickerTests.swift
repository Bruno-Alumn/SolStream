import AppKit
import XCTest
import DesignSystem
@testable import AgentChannel
@testable import SolStreamClient

/// The picker's keys: typing with the list focused goes on searching, through
/// the field's own editor, and Escape goes back only on a fresh press.
///
/// Built off screen throughout: the window is never ordered front, so the
/// keys are handed to the list and the field's editor directly.
final class AppPickerTests: XCTestCase {
    private var cancels = 0
    private var chosen: [String] = []

    private func makePicker(filled: Bool = true) -> AppPicker {
        _ = NSApplication.shared
        cancels = 0
        chosen = []
        let picker = AppPicker(host: "pc", onChoose: { [weak self] choice in
            if case .launch(let app) = choice { self?.chosen.append(app.name) }
        }, onCancel: { [weak self] in self?.cancels += 1 })
        let apps = ["Chrome", "Chess", "Calculator", "Notepad"]
            .map { RemoteApp(name: $0, path: "C:\\\($0).lnk") }
        if filled { picker.present(windows: [], apps: apps) }
        return picker
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let match = view as? T { return match }
        for child in view.subviews {
            if let match = find(type, in: child) { return match }
        }
        return nil
    }

    private func key(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [],
                     ignoringModifiers: String? = nil, isRepeat: Bool = false,
                     in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                         windowNumber: window.windowNumber, context: nil, characters: characters,
                         charactersIgnoringModifiers: ignoringModifiers ?? characters,
                         isARepeat: isRepeat, keyCode: code)!
    }

    /// Make `event` the one the application is handling, as it is when a key
    /// arrives from the keyboard: the field's Escape asks for it. Posted to
    /// this process's own queue and taken straight back off it.
    private func makeCurrent(_ event: NSEvent) {
        NSApp.postEvent(event, atStart: true)
        let taken = NSApp.nextEvent(matching: .keyDown, until: .distantPast, inMode: .default, dequeue: true)
        XCTAssertTrue(taken === event || taken?.keyCode == event.keyCode)
    }

    // MARK: - A refresh while browsing

    /// Scrolled away from the selected row, the list stays where it is as the
    /// PC's windows change; with that row in view, it stays in view.
    func testARefreshLeavesTheListWhereItWasScrolled() throws {
        let picker = makePicker()
        let apps = (10..<90).map { RemoteApp(name: "App \($0)", path: "C:\\\($0).lnk") }
        picker.present(windows: [], apps: apps)
        let window = try XCTUnwrap(picker.window)
        window.layoutIfNeeded()
        let table = try XCTUnwrap(find(NSTableView.self, in: window.contentView))
        let clip = try XCTUnwrap(table.enclosingScrollView?.contentView)
        XCTAssertEqual(table.selectedRow, 0)
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: 900))
        picker.present(windows: [], apps: apps + [RemoteApp(name: "Zoom", path: "C:\\z.lnk")])
        XCTAssertEqual(clip.bounds.minY, 900, accuracy: 1)
        XCTAssertEqual(table.selectedRow, 0)
        // And with the selected row half out of sight.
        for y in [CGFloat(12), 900] {
            clip.scroll(to: CGPoint(x: clip.bounds.minX, y: y))
            picker.present(windows: [], apps: apps)
            XCTAssertEqual(clip.bounds.minY, y, accuracy: 1)
        }
        // A list grown short of where it was scrolled to shows its end.
        picker.present(windows: [], apps: Array(apps.prefix(3)))
        XCTAssertLessThanOrEqual(clip.bounds.minY, table.frame.height)
        XCTAssertTrue(table.rows(in: table.visibleRect).contains(0))
    }

    /// Add App's list comes up over a stream in full screen, rather than
    /// leaving it for the desktop.
    func testAddAppComesUpOverAFullScreenStream() {
        func behavior(adding: Bool) -> NSWindow.CollectionBehavior {
            AppPicker(host: "pc", adding: adding, onChoose: { _ in }, onCancel: {})
                .window.collectionBehavior
        }
        XCTAssertTrue(behavior(adding: true).isSuperset(of: [.fullScreenAuxiliary, .moveToActiveSpace]))
        XCTAssertFalse(behavior(adding: false).contains(.fullScreenAuxiliary))
    }

    /// What VoiceOver comes to in each row: the app and what the row is, once
    /// each, and no initials before them. Nor an image beside the search.
    func testVoiceOverIsToldTheAppAndWhatTheRowIs() throws {
        let picker = makePicker()
        picker.present(windows: [RemoteWindow(id: 1, pid: 1, title: "Calculator", className: "A",
                                              x: 0, y: 0, width: 800, height: 600,
                                              isOccluded: false, occludedBy: nil, captionInset: 0)],
                       apps: [RemoteApp(name: "Notepad", path: "C:\\Notepad.lnk")])
        let window = try XCTUnwrap(picker.window)
        window.layoutIfNeeded()
        let table = try XCTUnwrap(find(NSTableView.self, in: window.contentView))
        func heard(_ element: Any) -> [String] {
            guard let element = element as? NSAccessibilityProtocol else { return [] }
            if element.isAccessibilityElement(), element.accessibilityRole() != .row {
                // Both: a text with a label is read as the label and the text.
                return [element.accessibilityLabel(), element.accessibilityValue() as? String]
                    .compactMap { $0 }.filter { !$0.isEmpty }
            }
            return (element.accessibilityChildren() ?? []).flatMap(heard)
        }
        let rows = try (0..<table.numberOfRows).map {
            heard(try XCTUnwrap(table.rowView(atRow: $0, makeIfNecessary: true)))
        }
        XCTAssertTrue(rows.contains(["Calculator", "Open window"]), "\(rows)")
        XCTAssertTrue(rows.contains(["Notepad, Installed app"]), "\(rows)")
        let box = try XCTUnwrap(find(DS.FieldBox.self, in: window.contentView))
        XCTAssertEqual(heard(box), ["Search apps and windows"])
    }

    /// A search carried over to the list that takes this one's place goes on
    /// where it was: the next key adds to it.
    func testASearchCarriedOverIsNotReplacedByTheNextKey() throws {
        let picker = makePicker()
        let window = try XCTUnwrap(picker.window)
        window.layoutIfNeeded()
        window.makeFirstResponder(try XCTUnwrap(find(DS.Field.self, in: window.contentView)))
        picker.searchText = "cal"
        let editor = try XCTUnwrap(window.firstResponder as? NSText)
        editor.insertText("c")
        XCTAssertEqual(picker.searchText, "calc")
    }

    // MARK: - Back from an app that went away

    /// The reason stays over the counts as the list refreshes, until something
    /// is opened from it.
    func testWhyTheListIsBackIsSaidUntilAnAppIsOpened() {
        let picker = makePicker()
        let apps = [RemoteApp(name: "Notepad", path: "C:\\Notepad.lnk")]
        picker.note("Calculator is no longer open on the PC.")
        for _ in 0..<2 {
            picker.present(windows: [], apps: apps)
            XCTAssertEqual(picker.statusText,
                           "Calculator is no longer open on the PC.\n1 app")
        }
        picker.showBusy("Opening…")
        picker.clearBusy()
        picker.present(windows: [], apps: apps)
        XCTAssertEqual(picker.statusText, "1 app")
    }

    /// After a reconnect, a window's number may be another window's.
    func testAWindowsNumberGivenToAnotherIsNoticed() {
        func listed(_ className: String, pid: Int) -> RemoteWindow {
            RemoteWindow(id: 7, pid: pid, title: "x", className: className,
                         x: 0, y: 0, width: 100, height: 100,
                         isOccluded: false, occludedBy: nil, captionInset: 0)
        }
        func another(_ was: String, _ pid: Int, now: RemoteWindow) -> Bool {
            AppWindow.isAnotherWindow(windowClass: was, pid: pid, now: now)
        }
        XCTAssertFalse(another("Notepad", 40, now: listed("Notepad", pid: 40)))
        XCTAssertTrue(another("Notepad", 40, now: listed("CabinetWClass", pid: 40)))
        XCTAssertTrue(another("Chrome_WidgetWin_1", 40, now: listed("Chrome_WidgetWin_1", pid: 52)))
        // Calculator, listed under itself and then under its frame.
        XCTAssertFalse(another("ApplicationFrameWindow", 40,
                               now: listed("ApplicationFrameWindow", pid: 52)))
        // A console whose first program has ended, with another still running.
        XCTAssertFalse(another("ConsoleWindowClass", 40,
                               now: listed("ConsoleWindowClass", pid: 52)))
        XCTAssertFalse(another("Notepad", 0, now: listed("Notepad", pid: 52)), "unknown before")
        XCTAssertFalse(another("", 40, now: listed("Notepad", pid: 40)), "class unknown before")
    }

    // MARK: - Typing with the list focused

    func testTypingWithTheListFocusedAddsToTheSearch() throws {
        let picker = makePicker()
        let window = picker.window
        let field = try XCTUnwrap(find(DS.Field.self, in: window.contentView))
        let table = try XCTUnwrap(find(NSTableView.self, in: window.contentView))

        window.makeFirstResponder(field)
        field.currentEditor()?.insertText("ch")
        XCTAssertEqual(table.numberOfRows, 2, "Chrome and Chess")

        window.makeFirstResponder(table)
        table.keyDown(with: key("r", code: 15, in: window))
        XCTAssertEqual(field.stringValue, "chr", "added to the end, not in place of the query")
        XCTAssertEqual(table.numberOfRows, 1)
        XCTAssertTrue(field.currentEditor() != nil, "the field has the focus again")
    }

    /// The key is what reaches the field, not the characters it made: Delete
    /// takes a letter back, where inserting its character would add one.
    func testDeleteWithTheListFocusedTakesBackALetter() throws {
        let picker = makePicker()
        let window = picker.window
        let field = try XCTUnwrap(find(DS.Field.self, in: window.contentView))
        let table = try XCTUnwrap(find(NSTableView.self, in: window.contentView))

        window.makeFirstResponder(field)
        field.currentEditor()?.insertText("chr")
        window.makeFirstResponder(table)
        table.keyDown(with: key("\u{7f}", code: 51, in: window))
        XCTAssertEqual(field.stringValue, "ch")
        XCTAssertEqual(table.numberOfRows, 2)
    }

    func testWhatCountsAsTyping() throws {
        let window = makePicker().window
        XCTAssertTrue(AppPicker.isTyping(key("r", code: 15, in: window)))
        XCTAssertTrue(AppPicker.isTyping(key(" ", code: 49, in: window)))
        XCTAssertTrue(AppPicker.isTyping(key("R", code: 15, modifiers: .shift, in: window)))
        XCTAssertTrue(AppPicker.isTyping(key("å", code: 0, modifiers: .option, ignoringModifiers: "a",
                                             in: window)), "Option makes letters")
        XCTAssertTrue(AppPicker.isTyping(key("", code: 14, modifiers: .option, ignoringModifiers: "e",
                                             in: window)), "a dead key types nothing yet")
        XCTAssertTrue(AppPicker.isTyping(key("\u{7f}", code: 51, in: window)), "Delete")

        XCTAssertFalse(AppPicker.isTyping(key("c", code: 8, modifiers: .command, in: window)))
        XCTAssertFalse(AppPicker.isTyping(key("a", code: 0, modifiers: .control, in: window)))
        XCTAssertFalse(AppPicker.isTyping(key("\t", code: 48, in: window)), "Tab moves the focus")
        XCTAssertFalse(AppPicker.isTyping(key("\u{F701}", code: 125, modifiers: [.numericPad, .function],
                                              in: window)), "the arrows move the highlight")
        XCTAssertFalse(AppPicker.isTyping(key("\u{F701}", code: 125, modifiers: [.numericPad, .function, .option],
                                              in: window)), "with Option too")
        XCTAssertFalse(AppPicker.isTyping(key("\u{F704}", code: 122, modifiers: .function, in: window)),
                       "a function key")
    }

    // MARK: - Escape

    func testAHeldEscapeInTheListDoesNotGoBack() throws {
        let picker = makePicker()
        let window = picker.window
        let table = try XCTUnwrap(find(NSTableView.self, in: window.contentView))
        window.makeFirstResponder(table)

        table.keyDown(with: key("\u{1b}", code: 53, isRepeat: true, in: window))
        XCTAssertEqual(cancels, 0, "the key repeating from whatever it closed")
        table.keyDown(with: key("\u{1b}", code: 53, in: window))
        XCTAssertEqual(cancels, 1, "a fresh press goes back")
    }

    func testAHeldEscapeInTheEmptySearchDoesNotGoBack() throws {
        let picker = makePicker()
        let window = picker.window
        let field = try XCTUnwrap(find(DS.Field.self, in: window.contentView))
        window.makeFirstResponder(field)
        let editor = try XCTUnwrap(field.currentEditor())

        let held = key("\u{1b}", code: 53, isRepeat: true, in: window)
        makeCurrent(held)
        editor.keyDown(with: held)
        XCTAssertEqual(cancels, 0)

        let fresh = key("\u{1b}", code: 53, in: window)
        makeCurrent(fresh)
        editor.keyDown(with: fresh)
        XCTAssertEqual(cancels, 1)
    }

    /// Clearing what was typed is not going back, so a repeat may do it.
    func testAHeldEscapeStillClearsTheSearch() throws {
        let picker = makePicker()
        let window = picker.window
        let field = try XCTUnwrap(find(DS.Field.self, in: window.contentView))
        window.makeFirstResponder(field)
        let editor = try XCTUnwrap(field.currentEditor())
        editor.insertText("ch")

        let held = key("\u{1b}", code: 53, isRepeat: true, in: window)
        makeCurrent(held)
        editor.keyDown(with: held)
        XCTAssertEqual(field.stringValue, "")
        XCTAssertEqual(cancels, 0)

        makeCurrent(held)
        editor.keyDown(with: held)
        XCTAssertEqual(cancels, 0, "and the next repeat, with nothing left to clear, stays")
    }

    // MARK: - An open under way

    /// The titles of the rows that say an application is starting.
    private func busyTitles(in table: NSTableView) -> [String] {
        (0..<table.numberOfRows).compactMap { row in
            let label = table.view(atColumn: 0, row: row, makeIfNecessary: true)?
                .accessibilityLabel() ?? ""
            return label.contains("Starting on the PC")
                ? String(label.prefix { $0 != "," }) : nil
        }
    }

    private func search(_ text: String, in field: DS.Field) throws {
        let editor = try XCTUnwrap(field.currentEditor())
        editor.selectAll(nil)
        if text.isEmpty { editor.deleteBackward(nil) } else { editor.insertText(text) }
    }

    /// The marker stays on the application being opened while the list is
    /// searched, and a search that matches nothing does not lift the guard
    /// against opening a second one.
    func testASearchDuringAnOpenNeitherMovesTheMarkerNorAllowsASecondOpen() throws {
        let picker = makePicker()
        let window = picker.window
        let field = try XCTUnwrap(find(DS.Field.self, in: window.contentView))
        let table = try XCTUnwrap(find(NSTableView.self, in: window.contentView))
        window.makeFirstResponder(field)

        // Calculator is first, and selected.
        picker.showBusy("Opening Calculator on pc…")
        XCTAssertEqual(busyTitles(in: table), ["Calculator"])

        try search("no", in: field)
        XCTAssertEqual(table.numberOfRows, 1)
        XCTAssertEqual(busyTitles(in: table), [], "Notepad now sits where Calculator was")

        // The second half of the same open, with nothing selected.
        try search("zzz", in: field)
        XCTAssertEqual(table.numberOfRows, 0)
        picker.showBusy("Starting Calculator on pc…")

        try search("", in: field)
        XCTAssertEqual(busyTitles(in: table), ["Calculator"])
        table.keyDown(with: key("\r", code: 36, in: window))
        XCTAssertEqual(chosen, [], "one open at a time")

        picker.clearBusy()
        XCTAssertEqual(busyTitles(in: table), [])
        table.keyDown(with: key("\r", code: 36, in: window))
        XCTAssertEqual(chosen, ["Calculator"])
    }

    /// A launcher's open, with a search hiding its app: the search goes, and
    /// the app's own row is marked, not the one the search left selected.
    func testAnOpenFromOutsideMarksItsOwnRowThroughASearch() throws {
        let picker = makePicker()
        let window = picker.window
        let field = try XCTUnwrap(find(DS.Field.self, in: window.contentView))
        let table = try XCTUnwrap(find(NSTableView.self, in: window.contentView))
        window.makeFirstResponder(field)
        try search("calc", in: field)
        XCTAssertEqual(table.numberOfRows, 1)

        picker.highlight(.launch(RemoteApp(name: "Notepad", path: "C:\\Notepad.lnk")))
        picker.showBusy("Opening Notepad on pc…")
        XCTAssertEqual(busyTitles(in: table), ["Notepad"])
    }

    // MARK: - Failures on the status line

    /// The PC was asleep, then came up: its lists fill, and the red message
    /// about not reaching it goes with them.
    func testAConnectionFailureGoesWhenTheConnectionIsBack() {
        let picker = makePicker()
        picker.showFailure("Can't reach pc.", isConnection: true)
        picker.connectionIsBack()
        picker.present(windows: [], apps: [RemoteApp(name: "Notepad", path: "C:\\Notepad.lnk")])
        XCTAssertEqual(picker.statusText, "1 app")
    }

    /// Why an open failed stays until somebody acts, reconnect or not.
    func testAnOpenFailureStaysWhenTheConnectionIsBack() {
        let picker = makePicker()
        picker.showFailure("Notepad didn't open a window.")
        picker.connectionIsBack()
        picker.present(windows: [], apps: [])
        XCTAssertEqual(picker.statusText, "Notepad didn't open a window.")
    }

    /// Back before the first list: neither the failure nor a wait for the PC
    /// stays up while it is fetched, or while a token is typed.
    func testTheFirstListIsWaitedForOnceThePCAnswers() {
        let picker = makePicker(filled: false)
        picker.showFailure("Can't reach pc.", isConnection: true)
        picker.connectionIsBack()
        XCTAssertEqual(picker.statusText, "")
        XCTAssertEqual(spinning(in: picker), 1)

        // The same with something typed meanwhile.
        picker.showFailure("Can't reach pc.", isConnection: true)
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        picker.connectionIsBack()
        XCTAssertEqual(picker.statusText, "")
        XCTAssertEqual(spinning(in: picker), 1)

        picker.showWaiting("No answer from pc yet.")
        picker.connectionIsBack(toOpen: true)
        XCTAssertEqual(picker.statusText, "No answer from pc yet.", "a launcher's wait goes on")
        picker.connectionIsBack()
        XCTAssertEqual(picker.statusText, "")
        XCTAssertEqual(spinning(in: picker), 1)

        // With a list up, its counts.
        picker.present(windows: [], apps: [RemoteApp(name: "Notepad", path: "C:\\Notepad.lnk")])
        picker.showWaiting("Reconnecting to pc…")
        picker.connectionIsBack()
        XCTAssertEqual(picker.statusText, "1 app")
        XCTAssertEqual(spinning(in: picker), 0)

        // Not over an app being opened.
        picker.showBusy("Opening…")
        picker.connectionIsBack()
        XCTAssertEqual(picker.statusText, "Opening…")
    }

    private func views(in view: NSView?) -> [NSView] {
        (view?.subviews ?? []).flatMap { [$0] + views(in: $0) }
    }

    private func spinning(in picker: AppPicker) -> Int {
        views(in: picker.window.contentView).filter { $0 is NSProgressIndicator && !$0.isHidden }.count
    }

    // MARK: - What VoiceOver is told

    private func recorded(_ picker: AppPicker) -> () -> [String] {
        var said: [String] = []
        picker.speak = { text, _ in said.append(text) }
        return { said }
    }

    private func editable(in picker: AppPicker) -> NSTextField? {
        views(in: picker.window.contentView).compactMap { $0 as? NSTextField }.first { $0.isEditable }
    }

    private func press(_ selector: Selector, in picker: AppPicker) throws {
        let field = try XCTUnwrap(editable(in: picker))
        XCTAssertTrue(picker.control(field, textView: NSTextView(), doCommandBy: selector))
    }

    func testTheRowTheArrowsReachIsSaid() throws {
        let picker = makePicker()
        let said = recorded(picker)
        try press(#selector(NSResponder.moveDown(_:)), in: picker)
        XCTAssertEqual(said(), ["Chess, Installed app"])
        try press(#selector(NSResponder.moveUp(_:)), in: picker)
        try press(#selector(NSResponder.moveUp(_:)), in: picker)
        XCTAssertEqual(said(), ["Chess, Installed app", "Calculator, Installed app"], "nothing new at the top")
    }

    func testWhatASearchFindsIsSaidOnceItSettles() throws {
        let picker = makePicker()
        let said = recorded(picker)
        let field = try XCTUnwrap(editable(in: picker))
        func type(_ text: String) {
            field.stringValue = text
            picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        }
        type("n")
        type("note")
        XCTAssertEqual(said(), [])
        let end = Date().addingTimeInterval(10)
        while said().isEmpty, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(said(), ["Notepad, Installed app"])
        type("zzz")
        while said().count < 2, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(said().last?.contains("zzz") == true, "\(said())")
    }

    /// Typed before the list came, the app it finds is said when it has; and
    /// again only when a refresh leaves Return opening another.
    func testWhatWasTypedIsAnsweredByTheListThatComes() throws {
        let picker = makePicker(filled: false)
        var inFront = true
        picker.isInFront = { inFront }
        let said = recorded(picker)
        let field = try XCTUnwrap(editable(in: picker))
        picker.window.makeFirstResponder(field)
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(1.2)) }
        field.stringValue = "ch"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        settle()
        XCTAssertEqual(said(), [])
        func list(_ names: String...) {
            picker.present(windows: [], apps: names.map { RemoteApp(name: $0, path: "C:\\\($0).lnk") })
        }
        func wait(for lines: Int) {
            let end = Date().addingTimeInterval(10)
            while said().count < lines, Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
        }
        list("Chess", "Chrome")
        wait(for: 1)
        list("Chess", "Chrome", "Paint")
        settle()
        XCTAssertEqual(said(), ["Chess, Installed app"])
        list("Chrome", "Paint")
        wait(for: 2)
        XCTAssertEqual(said(), ["Chess, Installed app", "Chrome, Installed app"])
        // Behind the stream, a refresh is nobody's news until the list is
        // back in front.
        let window = Notification(name: NSWindow.didResignKeyNotification, object: picker.window)
        inFront = false
        picker.windowDidResignKey(window)
        list("Chess", "Paint")
        settle()
        XCTAssertEqual(said().count, 2)
        inFront = true
        picker.windowDidBecomeKey(window)
        wait(for: 3)
        XCTAssertEqual(said().last, "Chess, Installed app")
        inFront = false
        picker.windowDidResignKey(window)
        inFront = true
        picker.windowDidBecomeKey(window)
        settle()
        XCTAssertEqual(said().count, 3, "the same app, said already")
        // Nor is a line still to be said when the stream comes in front.
        list("Chrome", "Paint")
        inFront = false
        picker.windowDidResignKey(window)
        settle()
        XCTAssertEqual(said().count, 3)
    }

    /// Said, then not selected any more, then selected again: said again.
    func testARowSelectedAgainIsSaidAgain() throws {
        let picker = makePicker(filled: false)
        picker.isInFront = { true }
        let said = recorded(picker)
        let field = try XCTUnwrap(editable(in: picker))
        picker.window.makeFirstResponder(field)
        let apps = ["Chess", "Chrome"].map { RemoteApp(name: $0, path: "C:\\\($0).lnk") }
        picker.present(windows: [], apps: apps)
        field.stringValue = "ch"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        let end = Date().addingTimeInterval(20)
        while said().isEmpty, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertEqual(said(), ["Chess, Installed app"])
        let table = try XCTUnwrap(find(NSTableView.self, in: picker.window.contentView))
        table.deselectAll(nil)
        picker.present(windows: [], apps: apps)
        XCTAssertEqual(table.selectedRow, -1)
        _ = picker.control(field, textView: NSTextView(),
                           doCommandBy: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(said(), ["Chess, Installed app", "Chess, Installed app"])
    }

    /// An open that failed leaves no row selected among those the search
    /// found: not the same as finding none.
    func testRowsWithNoneSelectedAreNotSaidToBeNone() throws {
        let picker = makePicker(filled: false)
        picker.isInFront = { true }
        let said = recorded(picker)
        let field = try XCTUnwrap(editable(in: picker))
        let apps = ["Chess", "Chrome", "Notepad"].map { RemoteApp(name: $0, path: "C:\\\($0).lnk") }
        picker.showBusy("Opening Notepad…", key: "not in the list")
        field.stringValue = "ch"
        picker.present(windows: [], apps: apps)
        let table = try XCTUnwrap(find(NSTableView.self, in: picker.window.contentView))
        XCTAssertEqual(table.numberOfRows, 2)
        XCTAssertEqual(table.selectedRow, -1)
        picker.clearBusy()
        picker.present(windows: [], apps: apps)
        XCTAssertEqual(table.selectedRow, -1)
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        XCTAssertEqual(said(), [])
    }

    func testTheSameFailureAfterTryAgainIsSaidAgain() throws {
        let picker = makePicker(filled: false)
        let said = recorded(picker)
        picker.onAskAgain = {}
        picker.listFailed("No list came.", wayOut: "Go back.")
        try XCTUnwrap(views(in: picker.window.contentView).compactMap { $0 as? NSButton }
            .first { $0.title == "Try Again" }).performClick(nil)
        picker.listFailed("No list came.", wayOut: "Go back.")
        XCTAssertEqual(said(), ["No list came. Go back.", "Asking the PC what it can run…",
                                "No list came. Go back."])
    }

    /// An icon that comes redraws its row in place; the row is still selected.
    func testTheSelectedRowStillSaysOpenWhenItsIconComes() throws {
        let picker = makePicker()
        let table = try XCTUnwrap(find(NSTableView.self, in: picker.window.contentView))
        picker.window.layoutIfNeeded()
        func verb() -> [String] {
            views(in: table.view(atColumn: 0, row: 0, makeIfNecessary: true))
                .compactMap { ($0 as? NSTextField)?.stringValue }.filter { $0.contains("↩") }
        }
        XCTAssertEqual(verb(), ["↩"])
        table.reloadData(forRowIndexes: [0], columnIndexes: [0])
        picker.window.layoutIfNeeded()
        XCTAssertEqual(verb(), ["↩"])
    }

    /// With an app opening, Return and a click do nothing: no row offers them,
    /// the one opening or another selected meanwhile.
    func testNoRowOffersToOpenWhileOneOpens() throws {
        let picker = makePicker()
        let table = try XCTUnwrap(find(NSTableView.self, in: picker.window.contentView))
        picker.window.layoutIfNeeded()
        func verbs() -> [String] {
            picker.window.layoutIfNeeded()
            return (0..<table.numberOfRows).flatMap { views(in: table.view(atColumn: 0, row: $0, makeIfNecessary: true)) }
                .compactMap { ($0 as? NSTextField)?.stringValue }.filter { $0.contains("↩") }
        }
        XCTAssertEqual(verbs().count, 1)
        picker.showBusy("Opening…")
        XCTAssertEqual(verbs(), [])
        table.selectRowIndexes([2], byExtendingSelection: false)
        XCTAssertEqual(verbs(), [])
        picker.clearBusy()
        XCTAssertEqual(verbs().count, 1)
    }

    /// The end of a failure says what to do: all of it shows at any width.
    /// And a long PC name does not hold the window wide.
    func testALongFailureShowsWholeInTheSmallestWindow() throws {
        let host = "a-very-long-machine-name-studio-pc.tailnet-1234.ts.net"
        let picker = AppPicker(host: host, onChoose: { _ in }, onCancel: {})
        let window = picker.window
        let message = AppDelegate.launchTroubleText(.needsApproval, app: "Registry Editor", host: "STUDIO-PC")
        for width in [440, 480, 600] as [CGFloat] {
            for waits in [false, true] {
                window.setContentSize(NSSize(width: width, height: 600))
                if waits { picker.showWaiting(message) } else { picker.showFailure(message) }
                window.layoutIfNeeded()
                XCTAssertEqual(window.frame.width, width)
                let label = try XCTUnwrap(views(in: window.contentView)
                    .compactMap { $0 as? NSTextField }.first { $0.stringValue == message })
                let needs = try XCTUnwrap(label.cell).cellSize(
                    forBounds: NSRect(x: 0, y: 0, width: label.frame.width, height: 10_000)).height
                XCTAssertGreaterThanOrEqual(label.frame.height, needs - 0.5, "cut off at \(width), waits \(waits): \(label.frame.width) laid out for \(label.preferredMaxLayoutWidth)")
            }
        }
    }

    func testALongTitleIsCutAtItsEnd() {
        XCTAssertEqual(AppDelegate.closedOnPCNote("Excel"), "Excel is no longer open on the PC.")
        let forty = String(repeating: "a", count: 40)
        XCTAssertEqual(AppDelegate.closedOnPCNote(forty), forty + " is no longer open on the PC.")
        XCTAssertEqual(AppDelegate.closedOnPCNote("Quarterly forecast, consolidated by all regions - Word"),
                       "Quarterly forecast, consolidated by all… is no longer open on the PC.")
    }

    /// All there can be to say at once shows at any width, and leaves the
    /// list a row.
    func testAllThatIsSaidAtOnceShowsInTheSmallestWindow() throws {
        let picker = AppPicker(host: "STUDIO-PC", onChoose: { _ in }, onCancel: {})
        let window = picker.window
        picker.note(AppDelegate.closedOnPCNote(
            "Quarterly forecast, consolidated with regional adjustments - Google Chrome"))
        picker.present(windows: [RemoteWindow(id: 1, pid: 1, title: "Inbox", className: "A", x: 0, y: 0,
                                              width: 800, height: 600, isOccluded: false,
                                              occludedBy: nil, captionInset: 0)],
                       apps: [RemoteApp(name: "Notepad", path: "C:\\n.lnk")])
        picker.tell("Couldn't save Screen Recor…13.mov: there isn't enough room on this Mac. "
                    + "Free up some space and send it again.")
        picker.receiving = AppDelegate.receivingNote(
            FileReceiver.receivingText(name: "Screen Recording 2026-12-31 at 13.13.13.mov", percent: 100,
                                       queued: 12), stops: true)
        for width in [440, 480, 600] as [CGFloat] {
            window.setContentSize(NSSize(width: width, height: window.minSize.height))
            window.layoutIfNeeded()
            XCTAssertEqual(window.frame.size, NSSize(width: width, height: window.minSize.height))
            let label = try XCTUnwrap(views(in: window.contentView)
                .compactMap { $0 as? NSTextField }.first { $0.stringValue == picker.statusText })
            let whole = NSTextField(wrappingLabelWithString: label.stringValue)
            whole.font = label.font
            let needs = try XCTUnwrap(whole.cell).cellSize(
                forBounds: NSRect(x: 0, y: 0, width: label.frame.width, height: 10_000)).height
            XCTAssertGreaterThanOrEqual(label.frame.height, needs - 0.5, "cut off at \(width)")
            let list = try XCTUnwrap(views(in: window.contentView).compactMap { $0 as? NSTableView }.first)
            XCTAssertGreaterThanOrEqual(list.visibleRect.height, list.rect(ofRow: 0).height - 0.5,
                                        "no row to see at \(width)")
        }
    }

    func testAnOpenThatFailedOfflineBlamesTheConnection() {
        XCTAssertTrue(AppDelegate.openFailedOffline(host: "pc", reconnecting: true)
            .contains("reconnecting"))
        XCTAssertTrue(AppDelegate.openFailedOffline(host: "pc", reconnecting: false)
            .contains("connect again"))
        // What ended it, said again rather than a guess.
        let busy = "pc is already streaming to another Mac. Disconnect there first."
        XCTAssertEqual(AppDelegate.openFailedOffline(host: "pc", reconnecting: false,
                                                     lastFailure: busy), busy)
        // Reconnecting says so, whatever failed last.
        XCTAssertTrue(AppDelegate.openFailedOffline(host: "pc", reconnecting: true,
                                                    lastFailure: busy).contains("reconnecting"))
    }

    /// Escape while the list has focus clears an active search and returns
    /// focus to the search field instead of disconnecting immediately; a
    /// second fresh Escape then goes back.
    func testEscapeInListClearsSearchFirstAndReturnsFocus() throws {
        let picker = makePicker()
        let window = picker.window
        let field = try XCTUnwrap(find(DS.Field.self, in: window.contentView))
        let table = try XCTUnwrap(find(NSTableView.self, in: window.contentView))
        picker.searchText = "ch"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertEqual(table.numberOfRows, 2)

        window.makeFirstResponder(table)
        let esc = key("\u{1b}", code: 53, in: window)
        table.keyDown(with: esc)
        XCTAssertEqual(cancels, 0, "first Escape must clear the filter instead of disconnecting")
        XCTAssertEqual(picker.searchText, "")
        XCTAssertEqual(table.numberOfRows, 4)
        XCTAssertNotNil(field.currentEditor(), "focus must return to the search field")

        // Second fresh Escape with empty search goes back.
        window.makeFirstResponder(table)
        table.keyDown(with: esc)
        XCTAssertEqual(cancels, 1)
    }

    /// Escape when focus is on a button (Full Keyboard Access) clears an
    /// active search first, and goes back on an empty search.
    func testEscapeOnFocusedButtonClearsSearchThenGoesBack() throws {
        let picker = makePicker()
        let window = picker.window
        let table = try XCTUnwrap(find(NSTableView.self, in: window.contentView))
        let back = try XCTUnwrap(views(in: window.contentView).compactMap { $0 as? NSButton }.first)
        picker.searchText = "ch"
        picker.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertEqual(table.numberOfRows, 2)
        window.makeFirstResponder(back)

        let esc = key("\u{1b}", code: 53, in: window)
        makeCurrent(esc)
        window.cancelOperation(nil)
        XCTAssertEqual(cancels, 0)
        XCTAssertEqual(picker.searchText, "")
        XCTAssertEqual(table.numberOfRows, 4)

        window.makeFirstResponder(back)
        makeCurrent(esc)
        window.cancelOperation(nil)
        XCTAssertEqual(cancels, 1)
    }

    /// Bare ⌘W closes the picker window (while ⌃⌘W / ⇧⌘W are left alone).
    func testCommandWClosesPickerWhileModifiedCommandWDoesNot() {
        _ = NSApplication.shared
        var closed = 0
        let picker = AppPicker(host: "pc", adding: true, onChoose: { _ in }, onCancel: {})
        picker.onCloseButton = { closed += 1 }
        let window = picker.window

        XCTAssertFalse(window.performKeyEquivalent(with: key("w", code: 13, modifiers: [.command, .control], in: window)))
        XCTAssertFalse(window.performKeyEquivalent(with: key("w", code: 13, modifiers: [.command, .shift], in: window)))
        XCTAssertEqual(closed, 0)

        XCTAssertTrue(window.performKeyEquivalent(with: key("w", code: 13, modifiers: .command, in: window)))
        XCTAssertEqual(closed, 1)
    }
}
