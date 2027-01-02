import AppKit
import XCTest
import DesignSystem
@testable import SolStreamClient

/// The host list, open: what it holds can change under it, and an address
/// being typed into its last row stays.
///
/// Built in a window that is never ordered front, so the list, a child of
/// it, is never on screen either.
final class HostDropdownTests: XCTestCase {
    private func makeDropdown() -> (HostDropdown, NSWindow) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 120),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let dropdown = HostDropdown()
        dropdown.frame = NSRect(x: 20, y: 20, width: 400, height: DS.Metric.rowHeight)
        window.contentView?.addSubview(dropdown)
        dropdown.items = [Self.item("192.168.1.20")]
        dropdown.isDiscovering = false
        addTeardownBlock { dropdown.listWindow.map { window.removeChildWindow($0); $0.orderOut(nil) } }
        return (dropdown, window)
    }

    private static func item(_ address: String) -> HostDropdown.Item {
        HostDropdown.Item(address: address, name: nil, detail: [.words("Used before")],
                          dotState: .idle, kind: .recent)
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let match = view as? T { return match }
        for child in view.subviews {
            if let match = find(type, in: child) { return match }
        }
        return nil
    }

    /// The rows marked as the host on show, by their titles.
    private func checkedRows(in panel: NSWindow) -> [String] {
        var found: [String] = []
        func walk(_ view: NSView) {
            // "chosen", the row's value: selected is where the arrows are.
            if view.accessibilityValue() as? String == "chosen",
               let title = view.subviews.lazy.compactMap({ $0 as? NSTextField }).first {
                found.append(title.stringValue)
            }
            view.subviews.forEach(walk)
        }
        panel.contentView.map(walk)
        return found
    }

    private func returnKey(in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                         windowNumber: window.windowNumber, context: nil, characters: "\r",
                         charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
    }

    /// A long address ran the closed control's second line on to a third that
    /// was cut off, state and all. It stays one line, and what is shortened is
    /// the address.
    func testALongAddressKeepsItsStateOnOneLine() throws {
        let (dropdown, window) = makeDropdown()
        let parts: [HostDropdown.Detail] = [.data("living-room-gaming.tail1a2b3c4d.ts.net"),
                                            .words("Not paired"), .data("<1 ms")]
        dropdown.setSelection(address: "living-room-gaming.tail1a2b3c4d.ts.net",
                              name: "LIVING-ROOM", detail: parts, dotState: .live)
        window.contentView?.layoutSubtreeIfNeeded()
        let label = try XCTUnwrap(dropdown.subviews.compactMap { $0 as? NSTextField }
            .first { $0.stringValue.contains("Not paired") })
        let oneLine = NSTextField(labelWithAttributedString: HostDropdown.Detail.line(
            [.data("a"), .words("b")], colour: DS.textMuted))
        XCTAssertLessThanOrEqual(label.frame.height, oneLine.fittingSize.height + 1)
        let style = label.attributedStringValue.attribute(.paragraphStyle, at: 0,
                                                          effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(style?.lineBreakMode, .byTruncatingMiddle)
        XCTAssertLessThanOrEqual(label.frame.maxX, dropdown.bounds.maxX)
    }

    /// A second click on the control closes its list. The list's own watch on
    /// clicks closed it first, and the click then opened it again.
    func testASecondClickClosesTheList() throws {
        let (dropdown, window) = makeDropdown()
        func click(at point: CGPoint) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: 1))
            // The watch first, then where it was made, as AppKit has it.
            dropdown.clicked(event)
            if dropdown.frame.contains(point) { dropdown.mouseDown(with: event) }
        }
        dropdown.openForTesting()
        XCTAssertNotNil(dropdown.listWindow)
        try click(at: CGPoint(x: 100, y: 30))
        XCTAssertNil(dropdown.listWindow, "opened again")
        dropdown.openForTesting()
        try click(at: CGPoint(x: 5, y: 5))
        XCTAssertNil(dropdown.listWindow, "a click beside it closes it as well")
    }

    /// The host on show changes under the open list while its rows stay the
    /// same -- the window giving up on one address for another -- and the
    /// list follows without a rebuild: Enter chooses the new host, not the
    /// one it replaced.
    func testAnOpenListFollowsTheHostOnShow() throws {
        let (dropdown, _) = makeDropdown()
        dropdown.items = [Self.item("100.101.102.103"), Self.item("192.168.1.20")]
        dropdown.setSelection(address: "100.101.102.103", name: nil, detail: [], dotState: .live)
        var picked: [String] = []
        dropdown.onPick = { picked.append($0) }
        dropdown.openForTesting()
        let panel = try XCTUnwrap(dropdown.listWindow)
        XCTAssertEqual(checkedRows(in: panel), ["100.101.102.103"])

        dropdown.setSelection(address: "192.168.1.20", name: nil, detail: [], dotState: .live)
        XCTAssertTrue(dropdown.listWindow === panel, "not rebuilt")
        XCTAssertEqual(checkedRows(in: panel), ["192.168.1.20"])
        panel.contentView?.keyDown(with: returnKey(in: panel))
        XCTAssertEqual(picked, ["192.168.1.20"])
    }

    /// VoiceOver hears the arrows: the list's selected child is the row the
    /// highlight is on, and moves with ↓.
    func testTheHighlightIsTheListsSelectionToVoiceOver() throws {
        let (dropdown, _) = makeDropdown()
        dropdown.items = [Self.item("192.168.1.10"), Self.item("192.168.1.20")]
        dropdown.setSelection(address: "192.168.1.10", name: nil, detail: [], dotState: .live)
        dropdown.openForTesting()
        let panel = try XCTUnwrap(dropdown.listWindow)
        XCTAssertTrue(dropdown.accessibleCurrentRowForTesting?.hasPrefix("192.168.1.10") == true)
        let down = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "\u{F701}",
            charactersIgnoringModifiers: "\u{F701}", isARepeat: false, keyCode: 125))
        panel.contentView?.keyDown(with: down)
        XCTAssertTrue(dropdown.accessibleCurrentRowForTesting?.hasPrefix("192.168.1.20") == true,
                      dropdown.accessibleCurrentRowForTesting ?? "nil")
        XCTAssertEqual(panel.contentView?.accessibilityRole(), .list)
    }

    private func key(_ code: UInt16, _ characters: String, in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    /// A PC found while the arrows were on another row moved the highlight
    /// back to the PC on show, and Return chose that one. The keypad's Enter,
    /// which did nothing at all, chooses as Return does.
    func testARebuiltListKeepsTheRowTheArrowsWereOn() throws {
        let (dropdown, _) = makeDropdown()
        dropdown.items = [Self.item("192.168.1.10"), Self.item("192.168.1.20")]
        dropdown.setSelection(address: "192.168.1.10", name: nil, detail: [], dotState: .live)
        var picked: [String] = []
        dropdown.onPick = { picked.append($0) }
        dropdown.openForTesting()
        let panel = try XCTUnwrap(dropdown.listWindow)
        panel.contentView?.keyDown(with: try key(125, "\u{F701}", in: panel))

        dropdown.items = [Self.item("192.168.1.30"), Self.item("192.168.1.10"),
                          Self.item("192.168.1.20")]
        let rebuilt = try XCTUnwrap(dropdown.listWindow)
        XCTAssertFalse(rebuilt === panel, "rebuilt")
        XCTAssertTrue(dropdown.accessibleCurrentRowForTesting?.hasPrefix("192.168.1.20") == true)
        rebuilt.contentView?.keyDown(with: try key(76, "\u{3}", in: rebuilt))
        XCTAssertEqual(picked, ["192.168.1.20"])
        XCTAssertNil(dropdown.listWindow)
    }

    /// Gone from the list, the row leaves the highlight on the PC on show.
    func testARebuiltListWithoutTheHighlightedRowFallsBack() throws {
        let (dropdown, _) = makeDropdown()
        dropdown.items = [Self.item("192.168.1.10"), Self.item("192.168.1.20")]
        dropdown.setSelection(address: "192.168.1.10", name: nil, detail: [], dotState: .live)
        dropdown.openForTesting()
        let panel = try XCTUnwrap(dropdown.listWindow)
        panel.contentView?.keyDown(with: try key(125, "\u{F701}", in: panel))
        dropdown.items = [Self.item("192.168.1.10")]
        XCTAssertTrue(dropdown.accessibleCurrentRowForTesting?.hasPrefix("192.168.1.10") == true)
    }

    /// The list open, and an address half typed into its last row.
    private func typeIntoTheList(_ dropdown: HostDropdown, _ text: String) throws -> (NSWindow, DS.Field) {
        dropdown.openForTesting()
        let panel = try XCTUnwrap(dropdown.listWindow)
        let field = try XCTUnwrap(find(DS.Field.self, in: panel.contentView))
        panel.makeFirstResponder(field)
        field.currentEditor()?.insertText(text)
        return (panel, field)
    }

    /// Told the same thing again -- as on every refresh of the connect
    /// window -- the open list stays as it is, and so does what is typed.
    func testTheSameRowsAgainLeaveTheListAlone() throws {
        let (dropdown, _) = makeDropdown()
        let (panel, field) = try typeIntoTheList(dropdown, "192.168.1.")

        dropdown.items = [Self.item("192.168.1.20")]
        dropdown.isDiscovering = false
        XCTAssertTrue(dropdown.listWindow === panel, "not rebuilt")
        XCTAssertEqual(field.stringValue, "192.168.1.")
        XCTAssertNotNil(field.currentEditor(), "still being typed into")
    }

    /// New rows rebuild the list, and the address being typed goes over to
    /// the new one, still being typed, with the caret where it was.
    func testANewRowKeepsWhatIsBeingTyped() throws {
        let (dropdown, _) = makeDropdown()
        let (panel, field) = try typeIntoTheList(dropdown, "192.168.1.")
        field.currentEditor()?.selectedRange = NSRange(location: 4, length: 0)

        dropdown.items = [Self.item("192.168.1.20"), Self.item("100.101.102.103")]
        let rebuilt = try XCTUnwrap(dropdown.listWindow)
        XCTAssertFalse(rebuilt === panel, "rebuilt")
        let newField = try XCTUnwrap(find(DS.Field.self, in: rebuilt.contentView))
        XCTAssertEqual(newField.stringValue, "192.168.1.")
        XCTAssertNotNil(newField.currentEditor(), "still being typed into")
        XCTAssertEqual(newField.currentEditor()?.selectedRange, NSRange(location: 4, length: 0))
    }

    /// A list nobody was typing into is rebuilt as it was: on its rows, with
    /// an empty field.
    func testARebuiltListNobodyWasTypingInStaysOnItsRows() throws {
        let (dropdown, _) = makeDropdown()
        dropdown.openForTesting()
        let panel = try XCTUnwrap(dropdown.listWindow)

        dropdown.isDiscovering = true
        let rebuilt = try XCTUnwrap(dropdown.listWindow)
        XCTAssertFalse(rebuilt === panel, "rebuilt")
        let field = try XCTUnwrap(find(DS.Field.self, in: rebuilt.contentView))
        XCTAssertEqual(field.stringValue, "")
        XCTAssertNil(field.currentEditor())
    }
    // MARK: - Keys in the address field

    /// Escape with the caret in the address field closes the list and
    /// chooses nothing: the field's editor took the key, and the list could
    /// only be closed with the mouse.
    func testEscapeInTheAddressFieldClosesTheList() throws {
        let (dropdown, _) = makeDropdown()
        dropdown.setSelection(address: "192.168.1.20", name: nil, detail: [], dotState: .live)
        var picked: [String] = []
        dropdown.onPick = { picked.append($0) }
        let (_, field) = try typeIntoTheList(dropdown, "10.0")
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)

        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertNil(dropdown.listWindow, "the list is still open")
        XCTAssertTrue(picked.isEmpty)
        XCTAssertEqual(dropdown.selectedAddress, "192.168.1.20", "the half-typed address was taken")
    }

    /// ↓ and ↑ in the empty field go back to the rows, where Return chooses
    /// the highlighted one. With an address typed they are the field's.
    func testTheArrowsLeaveAnEmptyAddressFieldForTheRows() throws {
        let (dropdown, _) = makeDropdown()
        var picked: [String] = []
        dropdown.onPick = { picked.append($0) }
        let (panel, field) = try typeIntoTheList(dropdown, "10")
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let up = #selector(NSResponder.moveUp(_:))

        XCTAssertFalse(dropdown.control(field, textView: editor, doCommandBy: up))
        XCTAssertNotNil(field.currentEditor(), "an address being typed keeps the caret")

        editor.selectAll(nil)
        editor.deleteBackward(nil)
        XCTAssertTrue(dropdown.control(field, textView: editor, doCommandBy: up))
        XCTAssertTrue(panel.firstResponder === panel.contentView, "the rows have the keys again")
        panel.contentView?.keyDown(with: returnKey(in: panel))
        XCTAssertEqual(picked, ["192.168.1.20"])
    }

    /// Return and the rest are still the field's own.
    func testOtherKeysInTheAddressFieldAreLeftToIt() throws {
        let (dropdown, _) = makeDropdown()
        let (_, field) = try typeIntoTheList(dropdown, "10.0")
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        for selector in [#selector(NSResponder.insertNewline(_:)),
                         #selector(NSResponder.deleteBackward(_:)),
                         #selector(NSResponder.moveLeft(_:))] {
            XCTAssertFalse(dropdown.control(field, textView: editor, doCommandBy: selector))
        }
        XCTAssertNotNil(dropdown.listWindow)
    }

    // MARK: - ⌘K

    private func key(_ characters: String, _ flags: NSEvent.ModifierFlags, in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: window.windowNumber, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 40)!
    }

    /// ⌘K alone is the address field's; ⌃⌘K is Mute Sound, and a plain k is
    /// a letter.
    func testOnlyCommandKIsTheAddressShortcut() {
        let (_, window) = makeDropdown()
        XCTAssertTrue(HostDropdown.isAddressShortcut(key("k", .command, in: window)))
        XCTAssertTrue(HostDropdown.isAddressShortcut(key("K", [.command, .capsLock], in: window)))
        XCTAssertFalse(HostDropdown.isAddressShortcut(key("k", [.command, .control], in: window)))
        XCTAssertFalse(HostDropdown.isAddressShortcut(key("k", [.command, .shift], in: window)))
        XCTAssertFalse(HostDropdown.isAddressShortcut(key("k", [.command, .option], in: window)))
        XCTAssertFalse(HostDropdown.isAddressShortcut(key("k", [], in: window)))
        XCTAssertFalse(HostDropdown.isAddressShortcut(key("j", .command, in: window)))
    }

    /// What ⌘K does from the connect window: the list open, and the caret
    /// in its address field. Again with the list open, it only moves there.
    func testTheShortcutOpensTheListInItsAddressField() throws {
        let (dropdown, _) = makeDropdown()
        XCTAssertNil(dropdown.listWindow)
        XCTAssertTrue(dropdown.focusAddressField())
        let panel = try XCTUnwrap(dropdown.listWindow)
        let field = try XCTUnwrap(find(DS.Field.self, in: panel.contentView))
        XCTAssertNotNil(field.currentEditor(), "the caret is not in the address field")

        XCTAssertTrue(dropdown.focusAddressField())
        XCTAssertTrue(dropdown.listWindow === panel, "not opened a second time")
    }

    /// A window that is not in front leaves the key alone: the shortcut is
    /// for the window the person is typing in.
    func testAWindowBehindLeavesTheShortcutAlone() {
        let (dropdown, window) = makeDropdown()
        XCTAssertFalse(window.isKeyWindow)
        XCTAssertFalse(dropdown.performKeyEquivalent(with: key("k", .command, in: window)))
        XCTAssertNil(dropdown.listWindow)
    }

    /// Resigning key (e.g. ⌘, for Settings), deactivating the app, or closing
    /// the ConnectWindow must dismiss an open dropdown so no orphan panel
    /// floats above other windows.
    func testOpenListDismissesOnResignKeyResignActiveAndConnectWindowClose() throws {
        let (dropdown, _) = makeDropdown()
        dropdown.openForTesting()
        let firstPanel = try XCTUnwrap(dropdown.listWindow)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: firstPanel)
        XCTAssertNil(dropdown.listWindow)

        dropdown.openForTesting()
        XCTAssertNotNil(dropdown.listWindow)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        XCTAssertNil(dropdown.listWindow)

        let connect = ConnectWindow { _ in }
        XCTAssertNotNil(connect.openDropdownForTesting())
        connect.close()
        XCTAssertNil(connect.dropdownListWindowForTesting)
    }

    /// Clicking the closed control while the panel is open makes ConnectWindow
    /// key (posting didResignKey for the panel) before mouseDown arrives at
    /// HostDropdown; that same click must not immediately reopen the list.
    func testSecondClickThatResignsPanelKeyDoesNotReopenList() throws {
        let (dropdown, window) = makeDropdown()
        dropdown.openForTesting()
        let panel = try XCTUnwrap(dropdown.listWindow)

        let clickPoint = dropdown.convert(NSPoint(x: dropdown.bounds.midX, y: dropdown.bounds.midY), to: nil)
        let firstClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: clickPoint, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))

        // Real AppKit dispatch sequence: local monitor -> window key change -> view mouseDown.
        dropdown.clicked(firstClick)
        XCTAssertNotNil(dropdown.listWindow, "monitor leaves closing to mouseDown / resign-key")
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        XCTAssertNil(dropdown.listWindow)
        dropdown.mouseDown(with: firstClick)
        XCTAssertNil(dropdown.listWindow, "the same click must not reopen the list it just closed")

        // A subsequent fresh click opens the list normally.
        let secondClick = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: clickPoint, modifierFlags: [], timestamp: 1,
            windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 1))
        dropdown.mouseDown(with: secondClick)
        XCTAssertNotNil(dropdown.listWindow)
    }

    /// Inside the open list, ⌃⌘K must not hijack Mute Sound, while ⌘K with
    /// Caps Lock still focuses the address field.
    func testOpenListShortcutHonorsCapsLockCommandKAndPassesControlCommandK() throws {
        let (dropdown, _) = makeDropdown()
        dropdown.openForTesting()
        let panel = try XCTUnwrap(dropdown.listWindow)
        let field = try XCTUnwrap(find(DS.Field.self, in: panel.contentView))

        panel.contentView?.keyDown(with: key("k", [.command, .control], in: panel))
        XCTAssertNil(field.currentEditor(), "⌃⌘K must pass through to Mute Sound")

        panel.contentView?.keyDown(with: key("K", [.command, .capsLock], in: panel))
        XCTAssertNotNil(field.currentEditor(), "⌘K with Caps Lock must focus the address field")
    }

    /// Moving with arrows or closing the list clears any earlier type-ahead
    /// prefix so subsequent typing into the manual field is not corrupted.
    func testArrowMoveAndCloseClearTypeAhead() throws {
        let (dropdown, _) = makeDropdown()
        dropdown.items = [
            HostDropdown.Item(address: "192.168.1.10", name: "DESKTOP",
                              detail: [.words("Paired")], dotState: .live, kind: .discovered),
            HostDropdown.Item(address: "192.168.1.20", name: "OFFICE-PC",
                              detail: [.words("Paired")], dotState: .live, kind: .discovered),
        ]
        dropdown.openForTesting()
        let panel = try XCTUnwrap(dropdown.listWindow)
        let field = try XCTUnwrap(find(DS.Field.self, in: panel.contentView))

        let dKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                    windowNumber: panel.windowNumber, context: nil, characters: "d",
                                    charactersIgnoringModifiers: "d", isARepeat: false, keyCode: 2)!
        let downKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: panel.windowNumber, context: nil, characters: "",
                                       charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125)!
        let oneKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: panel.windowNumber, context: nil, characters: "1",
                                      charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18)!
        panel.contentView?.keyDown(with: dKey)
        panel.contentView?.keyDown(with: downKey)
        panel.contentView?.keyDown(with: oneKey)
        XCTAssertEqual(field.stringValue, "1")

        // Close and reopen: stale type-ahead must not survive across sessions.
        dropdown.closeList()
        dropdown.openForTesting()
        let secondPanel = try XCTUnwrap(dropdown.listWindow)
        let secondField = try XCTUnwrap(find(DS.Field.self, in: secondPanel.contentView))
        secondPanel.contentView?.keyDown(with: dKey)
        dropdown.closeList()
        dropdown.openForTesting()
        let thirdPanel = try XCTUnwrap(dropdown.listWindow)
        let thirdField = try XCTUnwrap(find(DS.Field.self, in: thirdPanel.contentView))
        thirdPanel.contentView?.keyDown(with: oneKey)
        XCTAssertEqual(secondField.stringValue, "")
        XCTAssertEqual(thirdField.stringValue, "1")
    }

    /// Clicking the closed control over its labels or dot hits the control
    /// itself and never starts a window-background drag.
    func testClosedControlDoesNotDragWindowAndHitTestsItself() throws {
        let (dropdown, window) = makeDropdown()
        dropdown.setSelection(address: "192.168.1.20", name: "DESKTOP",
                              detail: [.words("Paired")], dotState: .live)
        let container = try XCTUnwrap(window.contentView)
        container.layoutSubtreeIfNeeded()
        XCTAssertFalse(dropdown.mouseDownCanMoveWindow)
        for child in dropdown.subviews {
            let center = child.convert(NSPoint(x: child.bounds.midX, y: child.bounds.midY), to: container)
            XCTAssertTrue(container.hitTest(center) === dropdown,
                          "hitTest over \(type(of: child)) must return HostDropdown itself")
        }
    }
}
