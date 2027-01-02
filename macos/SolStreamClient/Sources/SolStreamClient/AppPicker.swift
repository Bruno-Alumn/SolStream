import AppKit
import DesignSystem
import SolStreamLogging
import MediaSession
import AgentChannel

/// "Which application?"
///
/// One ranked list, no modes and no group headers. Windows already open sort
/// first and carry a live dot; installed applications do not. The selected row
/// says what Return will do.
/// Typing re-ranks the whole list by match score with open windows keeping a
/// bonus, because the thing you can see is usually the thing you meant.
final class AppPicker: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {

    enum Choice: Equatable {
        case running(RemoteWindow)
        case launch(RemoteApp)
    }

    private struct Row {
        let title: String
        let subtitle: String
        /// The app's path, or its window: the same however the list is ordered.
        let key: String
        let isRunning: Bool
        let choice: Choice
        var score: Int = 0

        /// The application paints its own window buttons, which the crop cannot
        /// remove without taking its tabs with them: what the tooltip says.
        var drawsOwnControls = false
    }

    /// Not private: the token sheet hangs off it, so that asking for a token
    /// happens on the window the person is already looking at.
    let window: NSWindow
    private let searchField = DS.Field(placeholder: "")
    private let tableView = PickerTableView()
    private let scrollView = NSScrollView()
    /// Said over the list when it has nothing in it: see `emptyText`.
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    /// Over a failure said in the empty card, as on the card over a stream.
    private let failureDot = DS.Dot(state: .danger)
    private lazy var askAgainButton = DS.Button(title: "Try Again", target: self,
                                                action: #selector(askAgainTapped))
    /// Ask the PC for its list again, after `listFailed`.
    var onAskAgain: (() -> Void)?
    private let listSpinner = NSProgressIndicator()
    /// The first list is on its way and the footer has nothing to say. When it
    /// has -- a failure, "Opening…" -- that is said down there, beside the
    /// buttons, and not contradicted from up here.
    private var isAsking = true { didSet { if isAsking != oldValue { refreshEmpty() } } }
    /// The PC's list has arrived at least once.
    private var hasPresented = false
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private var hasBeenShown = false
    private let spinner = NSProgressIndicator()
    private let backButton: DS.Button
    private let openButton: DS.Button

    private var allRows: [Row] = []
    private var rows: [Row] = []
    /// An open under way, and the row it started from by its `key`. Not the
    /// row's index: the search stays live, and a query typed meanwhile moved
    /// the marker to another application -- or, matching nothing, lifted the
    /// one-open-at-a-time guard with it.
    private var isBusy = false {
        didSet {
            guard isBusy != oldValue else { return }
            tableView.enumerateAvailableRowViews { view, row in
                guard row < self.rows.count else { return }
                (view.view(atColumn: 0) as? PickerCell)?.offersOpen = self.offersOpen(self.rows[row])
            }
        }
    }
    private(set) var busyKey: String?
    private var iconCache: [String: CGImage] = [:]
    private var requestedIcons: Set<String> = []
    /// Icons asked for and not answered yet, and how many may be: enough that
    /// the PC always has the next one, over a slow connection too.
    private var iconsOut: Set<String> = []
    private static let iconsAtOnce = 4
    private var fetchesIcons = false
    /// Put away for good, or for a stream.
    private var isAway = false
    /// Set by the owner so rows can ask the host for their icon.
    weak var agent: AgentConnection?
    /// "Add to Dock" on a row's menu. Nil leaves the menu off.
    var onAddToDock: ((Choice) -> Void)?
    /// Quit, or with `force` Force Quit, an open window's app on the PC: the
    /// row's menu, its × and ⌘⌫. The owner asks the PC and marks the row with
    /// `setQuitting` meanwhile. Nil offers none of them.
    var onQuit: ((_ window: RemoteWindow, _ force: Bool) -> Void)?
    /// Rows whose app is being quit, by `key`. Apart from `busyKey`: a quit
    /// must not hold back the refresh that drops its row, nor stop an open.
    private var quittingKeys: Set<String> = []
    /// The window's own close button. Nil makes it the same as Back.
    var onCloseButton: (() -> Void)?

    /// Not private, nor is `AppDelegate.forgetPicker`, for the tests.
    let onChoose: (Choice) -> Void
    private let onCancel: () -> Void

    /// Over a stream that is running: what is chosen is added beside it, and
    /// Back only puts the picker away.
    let adding: Bool

    /// What the picker says it is for: its heading, which the window also
    /// carries as its subtitle, and its way out.
    static func wording(adding: Bool) -> (heading: String, back: String) {
        adding ? ("Add a window to the stream", "Cancel") : ("Choose an app", "Back")
    }

    init(host: String, adding: Bool = false, onChoose: @escaping (Choice) -> Void,
         onCancel: @escaping () -> Void) {
        self.adding = adding
        self.onChoose = onChoose
        self.onCancel = onCancel
        backButton = DS.Button(title: Self.wording(adding: adding).back, target: nil, action: nil)
        openButton = DS.Button(title: "Open", style: .primary, target: nil, action: nil)

        // The title bar is transparent and the content runs under it, so the
        // window is one graphite surface with the traffic lights on it, and the
        // title is the content's own heading rather than small grey text in a
        // strip. The window still carries its title and subtitle for the Window
        // menu and VoiceOver; it just does not draw them.
        let pickerWindow = PickerWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 600),
                                        styleMask: [.titled, .closable, .miniaturizable, .resizable,
                                                    .fullSizeContentView],
                                        backing: .buffered, defer: false)
        window = pickerWindow
        window.title = host
        window.subtitle = Self.wording(adding: adding).heading
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.backgroundColor = DS.ground
        window.minSize = NSSize(width: 440, height: 440)
        // Add App's comes up over the stream, on whichever Space that is, as
        // Settings does: otherwise a full-screen stream was left for the
        // desktop to show it, and not gone back to.
        if adding { window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace] }

        super.init()
        pickerWindow.onEscape = { [weak self] isRepeat in self?.handleEscape(isRepeat: isRepeat) }
        build(host: host)
        window.delegate = self
    }

    private func build(host: String) {
        let heading = DS.label(Self.wording(adding: adding).heading, font: DS.title)
        let subheading = NSTextField(labelWithString: "")
        let lead = NSMutableAttributedString(string: "Open windows and installed apps on ", attributes: [
            .font: DS.body, .foregroundColor: DS.textSecondary,
        ])
        lead.append(NSAttributedString(string: host, attributes: [
            .font: DS.mono, .foregroundColor: DS.textSecondary,
        ]))
        subheading.attributedStringValue = lead
        subheading.lineBreakMode = .byTruncatingMiddle
        // A long tailnet name is cut short, not made the window's width.
        subheading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        searchField.placeholder = "Search"
        searchField.setAccessibilityLabel("Search apps and windows")
        searchField.target = self
        searchField.action = #selector(searchChanged)
        // Filter as it is typed rather than on Return: the list is the answer,
        // so making the user commit to see it would be a step for nothing.
        searchField.delegate = self

        // The design's field rather than NSSearchField's own bezel. It used to
        // carry a "⌘F" hint at its end that nothing honoured; the field has
        // focus from the moment the window opens, so a magnifier says what it
        // is for without promising a shortcut.
        let magnifier = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass",
                                                   accessibilityDescription: nil) ?? NSImage())
        magnifier.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        magnifier.contentTintColor = DS.textMuted
        magnifier.setAccessibilityElement(false)
        magnifier.cell?.setAccessibilityElement(false)
        let searchBox = DS.FieldBox(field: searchField, leading: magnifier)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = DS.Metric.rowHeight
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        // One click opens: the list is a set of things to open, not a set of
        // things to select and then confirm, and a click that only highlighted
        // left a second step for no reason. The arrows still only move the
        // highlight, and Return opens it.
        tableView.action = #selector(rowClicked)
        tableView.onReturn = { [weak self] in self?.openTapped() }
        tableView.onEscape = { [weak self] isRepeat in self?.handleEscape(isRepeat: isRepeat) }
        tableView.onQuit = { [weak self] force in self?.quitSelected(force: force) }
        // Typing with the list focused goes on searching, as it would if the
        // focus had never left the field.
        tableView.onTyping = { [weak self] event in self?.continueSearch(with: event) }
        tableView.backgroundColor = .clear
        tableView.style = .plain
        tableView.selectionHighlightStyle = .regular
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.gridStyleMask = []
        // Rebuilt for whichever row was right-clicked; see `menuNeedsUpdate`.
        let rowMenu = NSMenu()
        rowMenu.delegate = self
        tableView.menu = rowMenu

        scrollView.documentView = tableView
        // Hover follows the pointer, not just its crossings: rows scrolled
        // under a pointer that does not move get no exit, and kept their
        // highlight; see `refreshHover`.
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(refreshHover),
                                               name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        // The list sits on a card — `surface`, a hairline edge — so it reads as
        // one object against the ground, with its rows inset by 4 so their 8px
        // corners sit concentric inside the card's 12.
        let listCard = DS.card()
        listCard.addSubview(scrollView)
        let pad = DS.Space.x1
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: listCard.leadingAnchor, constant: pad),
            scrollView.trailingAnchor.constraint(equalTo: listCard.trailingAnchor, constant: -pad),
            scrollView.topAnchor.constraint(equalTo: listCard.topAnchor, constant: pad),
            scrollView.bottomAnchor.constraint(equalTo: listCard.bottomAnchor, constant: -pad),
        ])
        emptyLabel.font = DS.body
        emptyLabel.textColor = DS.textMuted
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        // Asked for, and not here yet: said where the list will be, not in the
        // footer under a large blank card.
        listSpinner.style = .spinning
        listSpinner.controlSize = .small
        listSpinner.isDisplayedWhenStopped = false
        let middle = NSStackView(views: [listSpinner, failureDot, emptyLabel, askAgainButton])
        middle.orientation = .vertical
        middle.setCustomSpacing(DS.Space.x4, after: emptyLabel)
        middle.spacing = DS.Space.x3
        middle.translatesAutoresizingMaskIntoConstraints = false
        listCard.addSubview(middle)
        NSLayoutConstraint.activate([
            middle.centerXAnchor.constraint(equalTo: listCard.centerXAnchor),
            middle.centerYAnchor.constraint(equalTo: listCard.centerYAnchor),
            emptyLabel.widthAnchor.constraint(lessThanOrEqualTo: listCard.widthAnchor,
                                              constant: -DS.Space.x6 * 2),
        ])

        // Digits of one width: a percent counting up does not wrap the line
        // anew, and move the list with it.
        statusLabel.font = .monospacedDigitSystemFont(ofSize: DS.body.pointSize, weight: .regular)
        statusLabel.textColor = DS.textMuted
        // A failure message is a sentence, not a label. Left to size itself the
        // window grew wider than the screen to fit one on a single line, and the
        // end of the message — the part that says what to do — went off the
        // right edge where it could not be read at all.
        // And not cut short either: three lines lost the end of the longer
        // failures -- an app waiting on an administrator prompt, one that
        // can't be found -- and with it the step that gets past them. The
        // list above gives up the room. Twelve hold all there can be at once
        // in the smallest window: why the list is showing, a file that did
        // not come, the next on its way, and the counts.
        statusLabel.maximumNumberOfLines = 12
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        setSpinning(false)

        openButton.target = self
        openButton.action = #selector(openTapped)
        openButton.keyEquivalent = "\r"
        openButton.isEnabled = false
        backButton.target = self
        backButton.action = #selector(backTapped)

        // One bar along the bottom: what the PC said on the left, the two ways
        // out on the right with the primary last. The "↩ to open" hint that
        // used to sit between them is said by the primary button itself now,
        // and by the selected row.
        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let footer = NSStackView(views: [spinner, statusLabel, footerSpacer, backButton, openButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = DS.Space.x3
        footer.setCustomSpacing(DS.Space.x2, after: spinner)

        let stack = NSStackView(views: [heading, subheading, searchBox, listCard, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = DS.Space.x3
        stack.setCustomSpacing(DS.Space.x1, after: heading)
        stack.setCustomSpacing(DS.Space.x5, after: subheading)
        stack.setCustomSpacing(DS.Space.x5, after: listCard)
        let inset = DS.Metric.inset
        stack.edgeInsets = NSEdgeInsets(top: DS.Metric.titleBar + DS.Space.x5, left: inset,
                                        bottom: inset, right: inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setHuggingPriority(.defaultLow, for: .vertical)
        listCard.setContentHuggingPriority(.init(1), for: .vertical)

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        for view in [subheading, searchBox, listCard, footer] as [NSView] {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -inset * 2).isActive = true
        }
        window.contentView = content
        fitStatus()
        refreshEmpty()
    }

    /// What is typed in the search field, for the list that takes this one's
    /// place.
    var searchText: String {
        get { searchField.stringValue }
        set {
            searchField.stringValue = newValue
            // Being typed in, it is left all selected, and the next key would
            // replace it.
            searchField.currentEditor()?.selectedRange =
                NSRange(location: (newValue as NSString).length, length: 0)
        }
    }

    /// - Parameter quietly: nobody asked for it just now: the keyboard stays
    ///   where it is, and SolStream behind the app being used.
    func show(quietly: Bool = false) {
        // Centred the first time only: a Dock launcher for the PC already
        // shown called this on a picker someone had moved, and it jumped back.
        // And where the last list was put, when there was one: each return
        // from a stream is a new picker, and centring every one of them
        // undid the move just the same.
        if !hasBeenShown {
            if !WindowPlace.restore(window, as: place) { window.center() }
            hasBeenShown = true
        }
        window.makeFirstResponder(searchField)
        guard !quietly else { return window.orderFront(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        isAway = true
        MainActor.assumeIsolated { _ = TokenPrompt.withdraw(over: window) }
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        WindowPlace.remember(window, as: place)
        window.orderOut(nil)
    }

    private var place: WindowPlace.Slot { adding ? .addApp : .appList }

    func windowDidResize(_ notification: Notification) { fitStatus() }

    /// The width the footer's text is laid out for: what the buttons leave it.
    /// Held at one width, it was given too few lines in a narrow window, and
    /// the end of a failure, which says what to do, was cut off.
    private func fitStatus() {
        let buttons = backButton.fittingSize.width + openButton.fittingSize.width
        let spinning = spinner.isHidden ? 0 : spinner.fittingSize.width + DS.Space.x2
        let room = window.contentLayoutRect.width - DS.Metric.inset * 2 - buttons - spinning
            - DS.Space.x3 * 3
        let width = max(min(room, 260), 80)
        if statusLabel.preferredMaxLayoutWidth != width { statusLabel.preferredMaxLayoutWidth = width }
    }

    func windowDidMove(_ notification: Notification) {
        WindowPlace.remember(window, as: place)
    }

    // MARK: - Contents

    /// - Parameter complete: false when the PC gave no list of its apps;
    ///   `listFailed` then says so.
    func present(windows: [RemoteWindow], apps: [RemoteApp], complete: Bool = true) {
        // This is now a refresh as well as a first fill: the host says whenever a
        // window opens or closes anywhere on the PC. Two things follow.
        //
        // A launch already under way owns the list — the row is showing its
        // progress and the window it is waiting for is about to appear, which
        // would rebuild the list out from under it. A list with nothing in
        // it, or not that row, is filled all the same: it took over an open
        // from the one before it, and the PC may answer it in parts.
        guard !isBusy || allRows.isEmpty
                || busyKey.map({ key in !allRows.contains { $0.key == key } }) == true
        else { return }
        // And nobody asked for this refresh, so it must not move the selection.
        // applyFilter drops it back to the first row, which is right when the
        // person is typing and wrong when something opened Notepad on the PC
        // while they were arrowing down the list.
        let keepKey = tableView.selectedRow >= 0 && tableView.selectedRow < rows.count
            ? rows[tableView.selectedRow].key : nil
        // Nor put one where there was none: an open whose row is not here has
        // none, and Return after it failed opened the first app there was.
        let hadNone = keepKey == nil && !rows.isEmpty
        var built: [Row] = windows.map {
            Row(title: $0.title,
                subtitle: "Open window",
                key: Self.key(of: .running($0)),
                isRunning: true,
                choice: .running($0),
                drawsOwnControls: !$0.hidesCaptionWhenCropped)
        }
        built += apps.map {
            Row(title: $0.name, subtitle: "Installed app", key: Self.key(of: .launch($0)),
                isRunning: false, choice: .launch($0))
        }

        allRows = built
        // A row gone is a quit done; its marker goes with it.
        quittingKeys.formIntersection(built.map(\.key))
        hasPresented = true
        isIncomplete = !complete
        isAsking = false
        if !isBusy { setSpinning(false) }
        // Here is the list that had not come.
        if failureIsList {
            showsFailure = false
            failureIsConnection = false
            failureIsList = false
        }
        // A failure stays said until somebody does something: a refresh of
        // the lists -- which follows a failed open -- would otherwise put the
        // counts over the reason a moment after it appeared.
        if !showsFailure, !isBusy {
            sayCounts()
        }
        // Where somebody had scrolled to, they still are: the PC's windows
        // coming, going and changing their titles refresh the list every few
        // seconds, and it jumped back to the selected row each time.
        let clip = tableView.enclosingScrollView?.contentView
        let origin = clip?.bounds.origin
        let sawSelection = tableView.selectedRow < 0
            || tableView.visibleRect.contains(tableView.rect(ofRow: tableView.selectedRow))
        applyFilter()
        if let keepKey, let again = rows.firstIndex(where: { $0.key == keepKey }) {
            tableView.selectRowIndexes(IndexSet(integer: again), byExtendingSelection: false)
            if sawSelection { tableView.scrollRowToVisible(again) }
        } else if hadNone {
            tableView.deselectAll(nil)
        }
        if isBusy {
            // The row being opened, not the first: that one looked like it,
            // and was what Return opened once this had failed. When it is not
            // here, the one somebody has moved to since, or nothing.
            if let opened = rows.firstIndex(where: { $0.key == busyKey }) {
                tableView.selectRowIndexes(IndexSet(integer: opened), byExtendingSelection: false)
                tableView.scrollRowToVisible(opened)
            } else if !rows.contains(where: { $0.key == keepKey }) {
                tableView.deselectAll(nil)
            }
        }
        if !sawSelection, let clip, let origin {
            tableView.tile()    // to the height of the new list, or its end is not known
            clip.scroll(to: clip.constrainBoundsRect(CGRect(origin: origin, size: clip.bounds.size)).origin)
            tableView.enclosingScrollView?.reflectScrolledClipView(clip)
            refreshHover()
        }
        sayWhatReturnOpens()
    }

    /// What Return opens for what was typed may be another app now. Said only
    /// if it is, and by VoiceOver itself with the keyboard in the list.
    private func sayWhatReturnOpens() {
        guard isInFront() else { return MainActor.assumeIsolated { rowVoice.hush() } }
        if !isBusy, window.firstResponder !== tableView,
           !searchField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty {
            saySearchResult()
        }
    }

    /// Behind another window a line still to be said is nobody's news, and by
    /// the time it was said might not be true. It is told on coming back.
    func windowDidResignKey(_ notification: Notification) {
        MainActor.assumeIsolated { rowVoice.hush() }
    }

    func windowDidBecomeKey(_ notification: Notification) { sayWhatReturnOpens() }

    /// What there is, and nothing about what there is none of: the empty list
    /// says that itself.
    static func countsText(windows: Int, apps: Int) -> String {
        [windows > 0 ? "\(windows) window\(windows == 1 ? "" : "s") open" : nil,
         apps > 0 ? "\(apps) app\(apps == 1 ? "" : "s")" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func sayCounts() {
        let windows = allRows.filter(\.isRunning).count, apps = allRows.count - windows
        let said = [note, told].compactMap { $0 }.joined(separator: " ")
        statusLabel.stringValue = [said, receiving ?? "", Self.countsText(windows: windows, apps: apps)]
            .filter { !$0.isEmpty }.joined(separator: "\n")
        statusLabel.textColor = DS.textMuted
    }

    /// Select the row `choice` opens, so an open asked for from outside --
    /// a launcher, or the app reopened at launch -- shows its progress on
    /// the row as one clicked here would.
    func highlight(_ choice: Choice) {
        let key = Self.key(of: choice)
        // Hidden by the search: cleared, so the row can be shown. Left as it
        // was, the open's progress went on whichever row was selected -- a
        // Notepad launcher marked Calculator, under "calc", as starting.
        if !rows.contains(where: { $0.key == key }), allRows.contains(where: { $0.key == key }) {
            searchField.stringValue = ""
            applyFilter()
        }
        if let index = rows.firstIndex(where: { $0.key == key }) {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            tableView.scrollRowToVisible(index)
        } else {
            // Not in the list at all: nothing selected stands in for it.
            tableView.deselectAll(nil)
        }
    }

    static func key(of choice: Choice) -> String {
        switch choice {
        case .running(let window): return "\(window.className)/\(window.id)"
        case .launch(let app): return app.path
        }
    }

    /// An open under way from this picker, which owns the list until it ends.
    var isOpening: Bool { isBusy }

    /// What was last said of that open, which a connection's failure may have
    /// taken the place of on the status line.
    private(set) var openingText: String?

    /// What the status line says.
    var statusText: String { statusLabel.stringValue }

    /// Why this list is showing at all, over the counts, until an app is
    /// opened from it: a stream whose app had gone on the PC -- crashed,
    /// started itself again, lost to a restart -- went back here without a word.
    private(set) var note: String?
    /// The last thing `tell` said, after it.
    private var told: String?
    /// How far a file from the PC has come, under what was told, which may be
    /// why the one before it did not. Not spoken, as in a stream window: a percent is no news.
    var receiving: String? {
        didSet { if receiving != oldValue { sayCountsIfFree() } }
    }

    func note(_ text: String) {
        note = text
        MainActor.assumeIsolated { _ = statusVoice.say(text) }
    }

    /// A failure is on the status line; see `present`.
    private var showsFailure = false { didSet { if !showsFailure, oldValue { refreshEmpty() } } }
    /// The failure on the status line is the connection's, and goes when the
    /// connection comes back; one from an open stays until somebody acts.
    private var failureIsConnection = false

    /// It is `listFailed`'s, and goes when a list comes.
    private var failureIsList = false

    /// The PC has yet to give all of its list. Outlasts what is said of it,
    /// which the connection's news takes the place of: the card must not call
    /// the PC empty then either.
    private(set) var isIncomplete = false { didSet { if isIncomplete != oldValue { refreshEmpty() } } }

    enum Failure { case connection, open, list }
    var failureShown: Failure? {
        showsFailure ? (failureIsList ? .list : failureIsConnection ? .connection : .open) : nil
    }

    /// Something said over the counts at once, not at the next refresh of
    /// the list, which can be a long time coming.
    func tell(_ text: String) {
        told = text
        MainActor.assumeIsolated { _ = statusVoice.say(text) }
        sayCountsIfFree()
    }

    /// Not over a failure, or what is being waited for: the counts that follow
    /// it say the rest.
    private func sayCountsIfFree() {
        guard hasPresented, !showsFailure, !isBusy, !isWaiting else { return }
        sayCounts()
    }

    func showFailure(_ message: String, isConnection: Bool = false) {
        showsFailure = true
        isAsking = false
        failureIsConnection = isConnection
        failureIsList = false
        setSpinning(false)
        statusLabel.stringValue = message
        statusLabel.textColor = DS.danger
        failureInCard = nil
        refreshEmpty()
        // Focus stays in the search field, so a failure was a red line only
        // the sighted saw: Open simply "did nothing".
        MainActor.assumeIsolated { _ = statusVoice.say(message, priority: .high) }
    }

    /// The PC answered without a list, or without all of it: an empty one read
    /// as a PC with nothing on it. Not over an open's progress or failure. The
    /// connection's news takes its place.
    /// - Parameters:
    ///   - wayOut: what to do about it where Try Again is not on show.
    ///   - toOpen: a launcher was clicked since, and waits on the list:
    ///     what became of that is newer than any failure on show.
    /// - Returns: whether it was said.
    @discardableResult
    func listFailed(_ message: String, wayOut: String, toOpen: Bool = false) -> Bool {
        isIncomplete = true
        guard !isBusy, !showsFailure || toOpen else { return false }
        showFailure(message + " " + wayOut, isConnection: true)
        failureIsList = true
        failureInCard = message
        refreshEmpty()
        return true
    }

    /// What the empty card says of `listFailed`, over its Try Again.
    private var failureInCard: String?

    @objc private func askAgainTapped() {
        guard failureIsList, let onAskAgain else { return }
        showsFailure = false
        failureIsConnection = false
        failureIsList = false
        statusLabel.stringValue = ""
        isAsking = true
        window.makeFirstResponder(searchField)
        MainActor.assumeIsolated {
            // The same failure again is news: it answers this press.
            statusVoice.reset()
            _ = statusVoice.say(Self.askingText)
        }
        onAskAgain()
    }

    /// Has VoiceOver say something; stood in for by the tests.
    var speak: @MainActor (String, NSAccessibilityPriorityLevel) -> Void = {
        DS.announce($0, priority: $1)
    }
    private lazy var statusVoice = MainActor.assumeIsolated {
        DS.Announcer { [weak self] in self?.speak($0, $1) }
    }
    /// Whether this window has the keyboard; stood in for by the tests, whose
    /// windows never do.
    lazy var isInFront: () -> Bool = { [weak window] in window?.isKeyWindow == true }
    /// The row Return opens, while the keyboard is in the search field: ↑, ↓
    /// and typing change it in a list VoiceOver is not on.
    private lazy var rowVoice = MainActor.assumeIsolated {
        DS.Announcer { [weak self] in self?.speak($0, $1) }
    }

    private func saySearchResult() {
        let typed = !searchField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        MainActor.assumeIsolated {
            guard typed else { return rowVoice.reset() }
            // The list itself is still to come, and says so when it has.
            guard !isAsking, hasPresented else { return rowVoice.hush() }
            let row = tableView.selectedRow
            if rows.indices.contains(row) {
                rowVoice.sayWhenSettled(Self.spoken(rows[row]), key: rows[row].key)
            } else if rows.isEmpty {
                rowVoice.sayWhenSettled(emptyLabel.stringValue)
            } else {
                rowVoice.reset()  // rows, and none of them for Return to open
            }
        }
    }

    /// With what it is: an app and its open window may share a title.
    private static func spoken(_ row: Row) -> String { "\(row.title), \(row.subtitle)" }

    /// The connection is back. Its failure no longer stands, nor does a wait
    /// for it: the list's own wait takes their place, or its counts. Red over
    /// a connection that works said the PC could not be reached when it
    /// could, for as long as a token was being typed.
    /// - Parameter toOpen: an app is waiting to be opened, and the wait being
    ///   shown is for that too.
    func connectionIsBack(toOpen: Bool = false) {
        guard !isBusy, showsFailure ? failureIsConnection : isWaiting && !toOpen else { return }
        showsFailure = false
        failureIsConnection = false
        failureIsList = false
        setSpinning(false)
        // A list that came without all of it, and empty, is no list.
        if hasPresented, !(allRows.isEmpty && isIncomplete) {
            sayCounts()
        } else {
            statusLabel.stringValue = ""
            isAsking = true
        }
        // A drop after this is news again, in the same words or not.
        MainActor.assumeIsolated { statusVoice.reset() }
    }

    /// Something is being waited for and will resolve by itself -- the PC
    /// letting go of this Mac's last connection -- so a spinner, not red.
    func showWaiting(_ message: String) {
        showsFailure = false
        failureIsList = false
        isAsking = false
        setSpinning(true)
        statusLabel.stringValue = message
        statusLabel.textColor = DS.textMuted
        refreshEmpty()
        // Progress only from the window in front; a failure always, since it
        // answers what the person just did.
        if window.isKeyWindow { MainActor.assumeIsolated { _ = statusVoice.say(message) } }
    }

    /// What the row being opened says under its title. A window that is
    /// already open on the PC is not being started, and its stream is up in
    /// about a second: the cold-start line there promised a ten second wait
    /// for nothing, beside a status line that said "Opening…".
    static func busySubtitle(isRunning: Bool) -> String {
        isRunning ? "Opening its window\u{2026}" : "Starting on the PC. This can take 10 seconds."
    }

    /// A launch is slow — a cold start is many seconds — so the row grows a
    /// progress line in place rather than a modal taking the window over. The
    /// list stays interactive; nothing about it moves.
    /// - Parameter key: the row, for a list that takes the open over from the
    ///   one before it and has no rows yet; the selected one otherwise.
    func showBusy(_ message: String, key: String? = nil) {
        showsFailure = false
        isAsking = false
        note = nil
        told = nil
        openingText = message
        statusLabel.textColor = DS.textMuted
        statusLabel.stringValue = message
        MainActor.assumeIsolated {
            rowVoice.hush()
            if window.isKeyWindow { _ = statusVoice.say(message) }
        }
        openButton.isEnabled = false
        // One open says it twice, "Opening…" and then "Starting…", and the
        // selection may have moved in between: the row is the first one's.
        if !isBusy {
            let selected = tableView.selectedRow
            busyKey = key ?? (selected >= 0 && selected < rows.count ? rows[selected].key : nil)
        }
        isBusy = true
        setSpinning(true)
        reloadRows(withKey: busyKey)
    }

    func clearBusy() {
        setSpinning(false)
        let previous = busyKey
        isBusy = false
        openingText = nil
        busyKey = nil
        reloadRows(withKey: previous)
        refreshOpenButton()
        fetchIconsSoon()
    }

    /// Whether choosing `row` opens it now.
    private func offersOpen(_ row: Row) -> Bool { !isBusy && !quittingKeys.contains(row.key) }

    /// Blue only when it would open something.
    private func refreshOpenButton() {
        let row = tableView.selectedRow
        openButton.isEnabled = rows.indices.contains(row) && offersOpen(rows[row])
    }

    /// Mark `window`'s row as being quit, or not any more. The row itself
    /// stays until the PC says the window has gone: an app that asks to save
    /// first is still open.
    func setQuitting(_ window: RemoteWindow, _ quitting: Bool) {
        let key = Self.key(of: .running(window))
        if quitting { quittingKeys.insert(key) } else { quittingKeys.remove(key) }
        reloadRows(withKey: key)
        refreshOpenButton()
        if quitting {
            MainActor.assumeIsolated { _ = statusVoice.say("Quitting \(window.title) on the PC") }
        }
    }

    /// Whether `window`'s row is marked as being quit.
    func isQuitting(_ window: RemoteWindow) -> Bool {
        quittingKeys.contains(Self.key(of: .running(window)))
    }

    private func reloadRows(withKey key: String?) {
        guard let key else { return }
        let indexes = IndexSet(rows.indices.filter { rows[$0].key == key })
        if !indexes.isEmpty { tableView.reloadData(forRowIndexes: indexes, columnIndexes: [0]) }
    }

    /// Hidden as well as stopped: a stopped spinner that is merely not drawn
    /// still holds its slot in the footer, and the status text sat indented by
    /// a spinner's width for no visible reason.
    ///
    /// With no list yet, a wait is said where the list would be, and the
    /// footer keeps out of it.
    private func setSpinning(_ spinning: Bool) {
        isWaiting = spinning
        let footer = spinning && !waitsInCard
        spinner.isHidden = !footer
        if footer { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        fitStatus()
        refreshEmpty()
    }

    /// Something is being waited for: a connection, or an app opening.
    private var isWaiting = false
    private var waitsInCard: Bool { isWaiting && !isBusy && allRows.isEmpty }

    // MARK: - Ranking

    @objc private func searchChanged() {
        // The connection's failure is not over for being typed under:
        // `connectionIsBack` takes it away.
        if !failureIsConnection { showsFailure = false }
        applyFilter()
        saySearchResult()
    }

    private func applyFilter() {
        let needle = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        var scored: [Row] = []
        for var row in allRows {
            guard !needle.isEmpty else {
                // No query: open windows first, each group alphabetical.
                row.score = row.isRunning ? 1_000 : 0
                scored.append(row)
                continue
            }
            guard let score = Self.score(title: row.title, query: needle) else { continue }
            // An open window keeps a bonus: what you can see is usually what you
            // meant, and attaching is instant where launching is not.
            row.score = score + (row.isRunning ? 40 : 0)
            scored.append(row)
        }
        rows = scored.sorted {
            $0.score != $1.score ? $0.score > $1.score
                : $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
        tableView.reloadData()
        if !rows.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        refreshOpenButton()
        refreshEmpty()
        refreshHover()
    }

    /// An empty card says why it is empty: one with the footer still counting
    /// the PC's apps read as broken.
    private func refreshEmpty() {
        let typed = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        // A failure with no list to say it under is said where the list would
        // be: small and red in the corner, under a large blank card, it was
        // the last place looked at.
        let failed = showsFailure && !isAsking && allRows.isEmpty
        let canAskAgain = failed && failureIsList && onAskAgain != nil
        let waits = waitsInCard && !isAsking
        statusLabel.isHidden = failed || waits
        failureDot.isHidden = !failed
        askAgainButton.isHidden = !canAskAgain
        let empty = isAsking ? Self.askingText
            : waits ? statusLabel.stringValue
            : failed ? (canAskAgain ? failureInCard : nil) ?? statusLabel.stringValue
            : Self.emptyText(query: typed, hasPresented: hasPresented, isIncomplete: isIncomplete)
        emptyLabel.stringValue = empty ?? ""
        emptyLabel.textColor = failed ? DS.text : DS.textMuted
        emptyLabel.isHidden = !rows.isEmpty || empty == nil
        // Read out by VoiceOver on reaching the list, which is otherwise
        // simply empty.
        tableView.setAccessibilityHelp(rows.isEmpty ? empty : nil)
        listSpinner.isHidden = !isAsking && !waits
        if isAsking || waits { listSpinner.startAnimation(nil) } else { listSpinner.stopAnimation(nil) }
    }

    private static let askingText = "Asking the PC what it can run…"

    /// What the list says when it shows nothing: why, and the way out.
    static func emptyText(query: String, hasPresented: Bool, isIncomplete: Bool = false) -> String? {
        guard hasPresented else { return nil }
        if isIncomplete {
            return query.isEmpty ? nil : "Nothing listed matches \u{201C}\(query)\u{201D}."
        }
        if !query.isEmpty {
            return "Nothing on the PC matches \u{201C}\(query)\u{201D}."
        }
        return "The PC has no open windows or apps to show."
    }

    /// Put the hover on whichever row is under the pointer now, and on no
    /// other. Tracking areas only report the pointer crossing a row's edge,
    /// and a list scrolled by the wheel or trackpad moves the rows instead:
    /// the row that slid out from under the pointer never heard it leave, and
    /// a reused row view brought its highlight to a new title.
    @objc private func refreshHover() {
        let pointer = tableView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let visible = tableView.visibleRect
        let under = visible.contains(pointer) ? tableView.row(at: pointer) : -1
        tableView.enumerateAvailableRowViews { view, row in
            (view as? PickerRowView)?.hovering = row == under
        }
    }

    /// A title's score for what was typed, or nil when it does not match.
    /// Each word typed has to be in the title, in any order -- "code visual"
    /// finds Visual Studio Code -- and case, accents and width are let go, so
    /// "cafe" finds Café. The words as typed, together, rank above the same
    /// words apart; one word scores as `match` does.
    static func score(title: String, query: String) -> Int? {
        let haystack = fold(title)
        let needle = fold(query)
        let words = needle.split(separator: " ").map(String.init)
        guard words.count > 1 else { return match(haystack, needle) }
        var total = 0
        for word in words {
            guard let score = match(haystack, word) else { return nil }
            total += score
        }
        return total + (haystack.contains(needle) ? 50 : 0)
    }

    /// Lower case, without accents, and narrow, as a search should compare;
    /// every run of white space -- two spaces typed, a tab, a title's
    /// no-break space -- one space, and none at the ends, so the words typed
    /// together are found together in the title.
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: nil)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Prefix beats word-start beats substring; nil means no match at all.
    static func match(_ haystack: String, _ needle: String) -> Int? {
        guard !needle.isEmpty else { return 0 }
        guard let range = haystack.range(of: needle) else { return nil }
        if range.lowerBound == haystack.startIndex { return 100 }
        let before = haystack[haystack.index(before: range.lowerBound)]
        if before == " " || before == "-" || before == "_" { return 60 }
        return 20
    }

    // MARK: - Actions

    @objc private func openTapped() {
        // One open at a time, and the check has to be here rather than on the
        // button. `showBusy` disables the Open button, which is exactly right
        // for the button — but this method is also what a click on a row and
        // Return in the field or the list call, and none of those asks the
        // button whether it is enabled. Clicking a row that was
        // already starting therefore ran the whole flow a second time: a second
        // media session negotiated over the top of the first, and a second
        // window for the same application. `isBusy` is what `showBusy` sets and
        // what the selection handler already derives enablement from, so gating
        // on it here covers all three routes with the state that already exists.
        guard !isBusy else { return }
        let index = tableView.selectedRow
        guard index >= 0, index < rows.count else { return }
        // An app on its way out is not one to stream.
        guard !quittingKeys.contains(rows[index].key) else { return }
        onChoose(rows[index].choice)
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow
        guard row >= 0, row < rows.count else { return }
        // A click on the row's × is the button's, not an open as well.
        if let event = NSApp.currentEvent, let superview = tableView.superview,
           tableView.hitTest(superview.convert(event.locationInWindow, from: nil)) is QuitButton {
            return
        }
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        openTapped()
    }

    /// Typing that reached the list, back into the search field.
    ///
    /// The key itself, not the characters it made. The list has no input
    /// method, so what it was handed had been through none: with Japanese
    /// input on, "ka" came out as a raw "k" followed by "あ" rather than
    /// "か", and the accent of a dead key was simply lost. Handed to the
    /// field's editor, the key goes through the input method as if it had
    /// been typed there.
    private func continueSearch(with event: NSEvent) {
        window.makeFirstResponder(searchField)
        guard let editor = searchField.currentEditor() else { return }
        // Taking the focus selects the whole query; typing would replace it.
        editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
        editor.keyDown(with: event)
    }

    /// Whether a key is typing, for the search field to take, rather than one
    /// the list moves by.
    ///
    /// Command and Control make shortcuts; Option makes letters -- "å", or
    /// the accent of a dead key. A dead key makes no characters of its own,
    /// since its accent waits for the next letter, so it is known by the key
    /// it is on. Delete takes back the last letter typed, as it would in the
    /// field.
    static func isTyping(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control]).isEmpty else { return false }
        if event.keyCode == 51 { return true }  // Delete
        guard let text = event.characters else { return false }
        guard let scalar = text.unicodeScalars.first else {
            return !(event.charactersIgnoringModifiers ?? "").isEmpty
        }
        // Not a control character -- Tab, Escape -- and not an arrow or a
        // function key, which AppKit reports in the private-use range.
        return !CharacterSet.controlCharacters.contains(scalar)
            && !(0xF700...0xF8FF).contains(scalar.value)
    }

    /// Quit the selected row's app, for ⌘⌫, or Force Quit it, for ⌥⌘⌫.
    private func quitSelected(force: Bool) {
        let index = tableView.selectedRow
        guard index >= 0, index < rows.count else { return }
        quit(rows[index], force: force)
    }

    /// Only an open window has an app to quit, and a quit already under way
    /// is not asked for again. Force Quit may still follow one: it is what an
    /// app that never closed needs. Not the row being opened, whose window
    /// the open is about to stream.
    private func quit(_ row: Row, force: Bool = false) {
        guard let onQuit, case .running(let window) = row.choice,
              force || !quittingKeys.contains(row.key),
              !(isBusy && row.key == busyKey) else { return }
        onQuit(window, force)
    }

    /// Move the highlighted row, keeping it on screen. Clamped rather than
    /// wrapped: holding ↓ should come to rest at the last row, not cycle.
    private func moveSelection(by delta: Int) {
        guard !rows.isEmpty else { return }
        let current = tableView.selectedRow
        // With nothing selected, the first: ↓ went past it to the second.
        let next = current < 0 ? 0 : min(max(current + delta, 0), rows.count - 1)
        tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        tableView.scrollRowToVisible(next)
        MainActor.assumeIsolated { _ = rowVoice.say(Self.spoken(rows[next]), key: rows[next].key) }
    }

    /// Back to choosing a PC. Escape does this too -- from the list, and from
    /// the search field once it is empty; with something typed, Escape clears
    /// that first, as it does in every Mac search field.
    @objc private func backTapped() {
        close()
        onCancel()
    }

    /// Escape clears a non-empty search first (returning focus to the search
    /// field) regardless of whether focus is in the search field, the list, or
    /// a button; a fresh Escape on an empty search goes back.
    private func handleEscape(isRepeat: Bool) {
        if searchField.stringValue.isEmpty {
            backOnEscape(isRepeat: isRepeat)
        } else {
            searchField.stringValue = ""
            applyFilter()
            saySearchResult()
            if window.firstResponder !== searchField.currentEditor() {
                window.makeFirstResponder(searchField)
            }
        }
    }

    /// Escape that would go back: a fresh press does, the key repeating does
    /// not.
    ///
    /// Going back disconnects from the PC, and Escape held down to close
    /// Settings or the token sheet over this window repeats into it the
    /// moment it is in front again. A repeat may still clear what was typed
    /// in the search field, which costs nothing to type again.
    private func backOnEscape(isRepeat: Bool) {
        guard !isRepeat else { return }
        backTapped()
    }

    /// Whether the key being handled is the keyboard repeating a held key.
    /// Asked of a key event only: anything else raises.
    fileprivate static var keyIsRepeating: Bool {
        guard let event = NSApp.currentEvent, event.type == .keyDown else { return false }
        return event.isARepeat
    }

    /// The red button (or Close in the Window menu, ⌘W). Back and Escape go back to
    /// the PC list; closing the window is leaving, so the owner may quit.
    /// `close()` only orders the window out, so it never lands here.
    func windowWillClose(_ notification: Notification) {
        isAway = true
        MainActor.assumeIsolated { _ = TokenPrompt.withdraw(over: window) }
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        if let onCloseButton {
            onCloseButton()
        } else {
            onCancel()
        }
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = PickerRowView()
        // On the row as well as its cell: VoiceOver's cursor usually rests on
        // the row, and its Actions rotor lists what the focused element offers.
        if rows.indices.contains(row) {
            view.setAccessibilityCustomActions(customActions(for: rows[row]))
        }
        return view
    }

    /// VoiceOver's Actions rotor: the context menu's items, by name.
    func customActions(for choice: Choice) -> [NSAccessibilityCustomAction]? {
        allRows.first { $0.key == Self.key(of: choice) }.flatMap(customActions(for:))
    }

    private func customActions(for entry: Row) -> [NSAccessibilityCustomAction]? {
        var actions: [NSAccessibilityCustomAction] = []
        if onAddToDock != nil {
            let choice = entry.choice
            actions.append(NSAccessibilityCustomAction(name: "Add to Dock") { [weak self] in
                self?.onAddToDock?(choice)
                return true
            })
        }
        if onQuit != nil, entry.isRunning {
            let key = entry.key
            for force in [false, true] {
                actions.append(NSAccessibilityCustomAction(name: Self.quitTitle(entry.title, force: force)) {
                    [weak self] in
                    guard let self, let row = self.allRows.first(where: { $0.key == key }) else {
                        return false
                    }
                    self.quit(row, force: force)
                    return true
                })
            }
        }
        return actions.isEmpty ? nil : actions
    }

    /// The words the stream's own Quit and Force Quit use.
    static func quitTitle(_ name: String, force: Bool) -> String {
        force ? "Force Quit \u{201C}\(name)\u{201D} on PC\u{2026}"
            : "Quit \u{201C}\(name)\u{201D} on PC"
    }

    /// Once the rows now being drawn are in the list.
    func fetchIconsSoon() {
        guard !fetchesIcons else { return }
        fetchesIcons = true
        DispatchQueue.main.async { [weak self] in
            self?.fetchesIcons = false
            self?.fetchIcons()
        }
    }

    /// Ask for the icons of the rows in the list, those in view first, a few
    /// at a time. The PC answers one request after another: all asked for as
    /// they were drawn, a scroll through a few hundred apps put that many
    /// ahead of the app then chosen, which opened only after the last. None is
    /// asked for while one opens, or once the list is put away.
    private func fetchIcons() {
        guard !isAway, !isBusy, let agent, agent.isSessionUp,
              iconsOut.count < Self.iconsAtOnce else { return }
        var drawn: [Int] = []
        tableView.enumerateAvailableRowViews { _, row in drawn.append(row) }
        let inView = tableView.rows(in: tableView.visibleRect)
        drawn = drawn.filter { $0 >= 0 && $0 < rows.count }.sorted {
            (inView.contains($0) ? 0 : 1, $0) < (inView.contains($1) ? 0 : 1, $1)
        }
        for row in drawn where iconsOut.count < Self.iconsAtOnce {
            let key = rows[row].key
            guard iconCache[key] == nil, requestedIcons.insert(key).inserted else { continue }
            iconsOut.insert(key)
            let answered: (CGImage?) -> Void = { [weak self, weak agent] image in
                DispatchQueue.main.async { self?.iconCame(image, for: key, from: agent) }
            }
            switch rows[row].choice {
            case .running(let window): agent.icon(windowID: window.id, completion: answered)
            case .launch(let app): agent.icon(path: app.path, completion: answered)
            }
        }
    }

    /// The PC has greeted. What it was asked as the connection went it has not
    /// answered, and back quickly enough that looked like "no icon": whatever
    /// has none is asked for once more, after the lists: as they redraw the
    /// rows, or by `fetchIconsSoon` when the PC does not send them.
    func forgetMissingIcons() {
        requestedIcons.formIntersection(iconsOut.union(iconCache.keys))
    }

    private func iconCame(_ image: CGImage?, for key: String, from agent: AgentConnection?) {
        iconsOut.remove(key)
        if let image {
            iconCache[key] = image
            // Only the rows currently showing this key need redrawing.
            for (index, row) in rows.enumerated() where row.key == key {
                tableView.reloadData(forRowIndexes: [index], columnIndexes: [0])
            }
        } else if agent?.isSessionUp != true {
            // No icon is an answer; a connection that went is not, and the row
            // asks again the next time it is drawn.
            requestedIcons.remove(key)
        }
        fetchIcons()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?,
                   row: Int) -> NSView? {
        let entry = rows[row]

        let cell = tableView.makeView(withIdentifier: PickerCell.reuseIdentifier, owner: self)
            as? PickerCell ?? PickerCell()
        let monogram = cell.tile
        monogram.configure(name: entry.title)
        cell.setAccessibilityCustomActions(customActions(for: entry))
        // Cached across reloads: the list redraws on every keystroke, and asking
        // the host again each time would make typing hit the network.
        if let cached = iconCache[entry.key] {
            monogram.setIcon(cached)
        } else if !requestedIcons.contains(entry.key) {
            fetchIconsSoon()
        }

        let quitting = quittingKeys.contains(entry.key)
        let busy = isBusy && entry.key == busyKey || quitting
        cell.configure(title: entry.title,
                       subtitle: quitting ? "Quitting on the PC\u{2026}"
                           : busy ? Self.busySubtitle(isRunning: entry.isRunning) : entry.subtitle,
                       // Installed applications get no dot at all rather than a
                       // grey one: the dot means "this is live". A launch under
                       // way is the blue working dot.
                       dot: busy ? .working : (entry.isRunning ? .live : nil))
        // An open under way has the button and Return off: no row offers it.
        cell.offersOpen = offersOpen(entry)
        // The ×: open windows only, and not one being opened or quit.
        if onQuit != nil, entry.isRunning, !busy {
            let key = entry.key
            cell.quitButton.toolTip = Self.quitTitle(entry.title, force: false)
            cell.quitButton.setAccessibilityLabel(Self.quitTitle(entry.title, force: false))
            cell.onQuit = { [weak self] in
                guard let self, let row = self.allRows.first(where: { $0.key == key }) else { return }
                self.quit(row)
            }
        } else {
            cell.onQuit = nil
        }
        // For anybody who wonders: these keep their own minimise and close
        // inside the picture.
        cell.toolTip = entry.drawsOwnControls
            ? "This app draws its own window buttons, so they appear inside the streamed window."
            : nil
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        refreshOpenButton()
    }
}

/// Solar's row: transparent at rest, `raised` under the pointer, and selected as
/// `accentTint` with a 3px accent bar on the leading edge — not the system blue,
/// and not Nocturne's purple outline, which was the heaviest thing in the window.
private final class PickerRowView: NSTableRowView {
    /// Set by the picker from where the pointer is; see `refreshHover`.
    var hovering = false {
        didSet {
            guard hovering != oldValue else { return }
            needsDisplay = true
            syncCell()
        }
    }

    override var isSelected: Bool {
        didSet { syncCell() }
    }

    // The cell paints its own text colours from the selection, so the system's
    // "emphasized" inversion has nothing to do and must not try.
    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        syncCell()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeInKeyWindow,
                                                 .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    private func syncCell() {
        for case let cell as PickerCell in subviews {
            cell.setState(selected: isSelected, hovered: hovering)
        }
    }

    private var shape: NSBezierPath {
        NSBezierPath(roundedRect: bounds, xRadius: DS.Metric.rowRadius, yRadius: DS.Metric.rowRadius)
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard hovering, !isSelected else { return }
        DS.raised.setFill()
        shape.fill()
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        DS.accentTint.setFill()
        shape.fill()
        let barHeight = bounds.height - DS.Space.x6
        let bar = NSRect(x: 0, y: (bounds.height - barHeight) / 2,
                         width: DS.Metric.selectionBar, height: barHeight)
        DS.accent.setFill()
        NSBezierPath(roundedRect: bar, xRadius: DS.Metric.selectionBar / 2,
                     yRadius: DS.Metric.selectionBar / 2).fill()
        // A tint alone is a low-contrast signal; Increase Contrast adds an edge.
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            DS.accent.setStroke()
            let edge = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
                                    xRadius: DS.Metric.rowRadius, yRadius: DS.Metric.rowRadius)
            edge.lineWidth = 1
            edge.stroke()
        }
    }
}

/// A row's title, which VoiceOver may be told more of than is drawn.
///
/// In place of the text rather than as a label: a text with a label is read
/// as both, and the app's name came twice.
private final class PickerTitle: NSTextField {
    private final class Cell: NSTextFieldCell {
        var spoken: String?
        override func accessibilityValue() -> Any? { spoken ?? super.accessibilityValue() }
    }

    override class var cellClass: AnyClass? {
        get { Cell.self }
        set {}
    }

    /// What is read in place of the text; nil for the text itself.
    var spoken: String? {
        get { (cell as? Cell)?.spoken }
        set { (cell as? Cell)?.spoken = newValue }
    }
}

/// One row's contents: the tile, the title, a second line with the live dot,
/// and — on the selected or hovered row only — the verb.
///
/// The verb is the Open button's own, and only where Return or a click would
/// act on it. The second line is for open windows and work under way: under
/// every installed app it was the same two words thirty times over.
private final class PickerCell: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("PickerCell")

    let tile = DS.Monogram(name: "")
    private let titleLabel = PickerTitle(labelWithString: "")
    private let subtitleLabel = DS.label("", font: DS.caption, colour: DS.textMuted)
    private let actionLabel = DS.label("", font: DS.caption, colour: DS.textMuted)
    private let dotView = DS.Dot()
    /// Shown on an open window's row under the pointer or selected; see
    /// `onQuit`.
    let quitButton = QuitButton()
    /// Set for a row whose app can be quit; nil hides the ×.
    var onQuit: (() -> Void)? {
        didSet { quitButton.isHidden = onQuit == nil || !(selected || hovered) }
    }
    /// Whether choosing the row opens it now.
    var offersOpen = true {
        didSet { if offersOpen != oldValue { setState(selected: selected, hovered: hovered) } }
    }
    private var selected = false
    private var hovered = false
    private let secondLine: NSStackView

    /// Built once and reused by the table: the list reloads on every keystroke
    /// and every window opened on the PC.
    init() {
        // A hidden dot is detached by the stack view, so a row without one
        // does not keep its slot.
        secondLine = NSStackView(views: [dotView, subtitleLabel])
        super.init(frame: .zero)
        identifier = Self.reuseIdentifier
        titleLabel.font = DS.body
        titleLabel.textColor = DS.text
        // Windows titles end with the app's name: the middle goes first.
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        secondLine.orientation = .horizontal
        secondLine.alignment = .centerY
        secondLine.spacing = 6

        let labels = NSStackView(views: [titleLabel, secondLine])
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2

        actionLabel.alignment = .right
        // Read aloud, the sign for Return says nothing; the Open button does.
        actionLabel.setAccessibilityElement(false)
        actionLabel.cell?.setAccessibilityElement(false)
        actionLabel.setContentHuggingPriority(.required, for: .horizontal)
        actionLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        // The verb, then the ×; a hidden × gives up its slot.
        quitButton.target = self
        quitButton.action = #selector(quitTapped)
        quitButton.isHidden = true
        let trailing = NSStackView(views: [actionLabel, quitButton])
        trailing.orientation = .horizontal
        trailing.alignment = .centerY
        trailing.spacing = DS.Space.x2

        for child in [tile, labels, trailing] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            tile.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Space.x3),
            tile.centerYAnchor.constraint(equalTo: centerYAnchor),
            labels.leadingAnchor.constraint(equalTo: tile.trailingAnchor, constant: DS.Space.x3),
            labels.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Space.x3),
            trailing.centerYAnchor.constraint(equalTo: centerYAnchor),
            labels.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor,
                                             constant: -DS.Space.x3),
        ])
    }

    @objc private func quitTapped() { onQuit?() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// - Parameter subtitle: drawn only beside a dot. VoiceOver, which has no
    ///   other row to compare with, is told it always.
    func configure(title: String, subtitle: String, dot: DS.Dot.State?) {
        titleLabel.stringValue = title
        subtitleLabel.stringValue = subtitle
        secondLine.isHidden = dot == nil
        dotView.isHidden = dot == nil
        if let dot { dotView.state = dot }
        setAccessibilityLabel("\(title), \(subtitle)")
        // VoiceOver reads the texts in the row, not the row: with the second
        // line hidden, the first says it as well.
        titleLabel.spoken = dot == nil ? "\(title), \(subtitle)" : nil
        // The row view sets the real state when the cell lands in it, which one
        // reloaded in place -- its icon came -- never leaves.
        setState(selected: selected, hovered: hovered)
    }

    func setState(selected: Bool, hovered: Bool) {
        self.selected = selected
        self.hovered = hovered
        quitButton.isHidden = onQuit == nil || !(selected || hovered)
        quitButton.onSelectedRow = selected
        // `textMuted` is too faint on the hovered row's ground.
        let ink = selected ? DS.accentTintInk : (hovered ? DS.textSecondary : DS.textMuted)
        subtitleLabel.textColor = ink
        actionLabel.textColor = ink
        actionLabel.stringValue = !offersOpen ? "" : selected ? "↩" : hovered ? "Open" : ""
    }
}

extension AppPicker: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // The row right-clicked, or -- opened without the mouse, from
        // VoiceOver's menu command -- the one selected: right-click alone left
        // it out of reach. Not the selected row for a click on empty space
        // below the list, which would offer an app nobody pointed at.
        let byMouse = [.rightMouseDown, .leftMouseDown, .otherMouseDown]
            .contains(NSApp.currentEvent?.type)
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow
            : byMouse ? -1 : tableView.selectedRow
        guard row >= 0, row < rows.count else { return }
        let entry = rows[row]
        if onAddToDock != nil {
            let item = NSMenuItem(title: "Add to Dock", action: #selector(addToDockChosen(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = entry.key
            menu.addItem(item)
        }
        // Quit, and Force Quit under ⌥, as the stream's own menus have them.
        // ⌘⌫ is shown, not handled here: the list takes it. The search field
        // keeps it for its text, so a second press never quits an app.
        if onQuit != nil, entry.isRunning {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let quit = NSMenuItem(title: Self.quitTitle(entry.title, force: false),
                                  action: #selector(quitChosen(_:)), keyEquivalent: "\u{8}")
            quit.keyEquivalentModifierMask = .command
            let force = NSMenuItem(title: Self.quitTitle(entry.title, force: true),
                                   action: #selector(forceQuitChosen(_:)), keyEquivalent: "\u{8}")
            force.keyEquivalentModifierMask = [.command, .option]
            force.isAlternate = true
            for item in [quit, force] {
                item.target = self
                item.representedObject = entry.key
                menu.addItem(item)
            }
        }
    }

    @objc private func quitChosen(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let row = allRows.first(where: { $0.key == key }) else { return }
        quit(row)
    }

    @objc private func forceQuitChosen(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let row = allRows.first(where: { $0.key == key }) else { return }
        quit(row, force: true)
    }

    @objc private func addToDockChosen(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String,
              let row = allRows.first(where: { $0.key == key }) else { return }
        onAddToDock?(row.choice)
    }
}

extension AppPicker: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        searchChanged()
    }

    /// Make the search field drive the list, which is what the Open button and
    /// the selected row's "↩" promise.
    ///
    /// The Open button already carries "\r" as its key equivalent, but a focused
    /// NSTextField swallows Return to fire its own action first, so the default
    /// button never saw it: the footer said "↩ to open" and Return merely re-ran
    /// the filter. Typing a few letters and pressing Return is the whole point of
    /// a search field, and it did nothing at all.
    ///
    /// The arrows are here for the same reason — moving the selection should not
    /// require leaving the field and reaching for the mouse.
    func control(_ control: NSControl,
                 textView: NSTextView,
                 doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            openTapped()
            return true
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: 1)
            return true
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            handleEscape(isRepeat: Self.keyIsRepeating)
            return true
        default:
            return false
        }
    }
}

/// The × on an open window's row: a muted glyph on nothing at rest, a disc
/// behind it and full-strength ink under the pointer, so it reads as a
/// button only when it is about to be one. On the selected row the glyph is
/// `accentTintInk`, as the verb beside it is.
final class QuitButton: NSButton {
    private var hovering = false { didSet { restyle() } }
    /// Held down. Kept here: NSButton's own `isHighlighted` is not set while
    /// a borderless button tracks the mouse, so the press never showed.
    private var pressed = false { didSet { restyle() } }
    var onSelectedRow = false { didSet { restyle() } }

    private func restyle() {
        let lit = hovering || pressed
        contentTintColor = onSelectedRow ? DS.accentTintInk : (lit ? DS.text : DS.textMuted)
        needsDisplay = true
    }

    /// Under the pointer: `disc`, which still shows on a `raised` row in the
    /// dark. On the selected row `surface`, a lighter chip on the tint rather
    /// than a grey blob on blue. Pressed goes one step stronger.
    private var disc: NSColor? {
        switch (onSelectedRow, pressed, hovering) {
        case (_, false, false): return nil
        case (false, false, true): return DS.disc
        case (false, true, _): return DS.discPressed
        case (true, false, true): return DS.surface
        case (true, true, _): return DS.accentTintInk.withAlphaComponent(0.25)
        }
    }

    /// The tracking loop runs inside `super`, so the press is drawn before
    /// it starts and taken off when it returns, on the mouse going up.
    override func mouseDown(with event: NSEvent) {
        pressed = true
        display()
        super.mouseDown(with: event)
        pressed = false
    }

    init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        setButtonType(.momentaryPushIn)
        image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Quit")
        symbolConfiguration = .init(pointSize: 10, weight: .semibold)
        imagePosition = .imageOnly
        contentTintColor = DS.textMuted
        translatesAutoresizingMaskIntoConstraints = false
        let side: CGFloat = 20
        widthAnchor.constraint(equalToConstant: side).isActive = true
        heightAnchor.constraint(equalToConstant: side).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .activeInKeyWindow,
                                                 .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override var isHidden: Bool {
        didSet { if isHidden { hovering = false } }
    }

    override func draw(_ dirtyRect: NSRect) {
        if let disc {
            disc.setFill()
            NSBezierPath(ovalIn: bounds).fill()
        }
        super.draw(dirtyRect)
    }
}

/// Escape from focused buttons clears an active search or goes back, and bare
/// ⌘W closes the picker (since Window › Close is bound to ⌃⌘W for streams).
private final class PickerWindow: NSWindow {
    var onEscape: ((_ isRepeat: Bool) -> Void)?

    override func cancelOperation(_ sender: Any?) {
        guard attachedSheet == nil else { return }
        onEscape?(AppPicker.keyIsRepeating)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard attachedSheet == nil else { return super.performKeyEquivalent(with: event) }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == .command, Self.isW(event) {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// W on any layout: the letter where the layout types Latin ones, and
    /// otherwise the key W sits on in a US layout (kVK_ANSI_W), as menu
    /// shortcuts are matched on a Cyrillic or Greek layout.
    private static func isW(_ event: NSEvent) -> Bool {
        guard let key = event.charactersIgnoringModifiers?.lowercased(), !key.isEmpty else {
            return false
        }
        if key.unicodeScalars.allSatisfy(\.isASCII) { return key == "w" }
        return event.keyCode == 13
    }
}

/// The list's own keys: Return opens the highlighted row and Escape goes back,
/// whichever of the list and the search field has the focus -- NSTableView
/// does neither by itself, so once a row had been clicked Return did nothing.
/// Anything typed goes back to the search.
private final class PickerTableView: NSTableView {
    var onReturn: (() -> Void)?
    /// Told whether the press is the key repeating.
    var onEscape: ((_ isRepeat: Bool) -> Void)?
    var onTyping: ((NSEvent) -> Void)?
    /// ⌘⌫, the Mac's "remove" in a list: quit the selected row's app; with
    /// ⌥, Force Quit it, as the row's menu shows. Not ⌘Q, which quits
    /// SolStream.
    var onQuit: ((_ force: Bool) -> Void)?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.keyCode == 51, modifiers == .command || modifiers == [.command, .option] {
            if !event.isARepeat { onQuit?(modifiers.contains(.option)) }
            return
        }
        switch event.keyCode {
        case 36, 76:  // Return, keypad Enter
            onReturn?()
        case 53:      // Escape
            onEscape?(event.isARepeat)
        default:
            if AppPicker.isTyping(event) {
                onTyping?(event)
            } else {
                super.keyDown(with: event)
            }
        }
    }
}
