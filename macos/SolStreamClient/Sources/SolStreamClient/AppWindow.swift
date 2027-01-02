import AppKit
import DesignSystem
import SolStreamLogging
import VideoDecoder
import InputCapture
import MediaSession
import AgentChannel

/// A native macOS window showing one Windows application.
///
/// It owns no stream of its own: it attaches to a shared `StreamSession` and
/// presents the sub-rectangle of the canvas where the agent has placed its
/// window. Several of these can exist over a single stream.
final class AppWindow: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?
    private(set) var metalView: MetalView?
    private(set) var inputCapture: InputCapture?

    /// Not `let`: when the stream is lost and restarted, the window stays and
    /// moves to the new session — see `rebind(to:)`.
    private var session: StreamSession
    private let agent: AgentConnection
    /// The host window this one is showing. Not private: the agent pushes
    /// closures by id, and the owner has to know which window it means.
    let remoteWindowID: UInt64
    /// What kind of window it was when it was opened; see `isAnotherWindow`.
    let windowClass: String
    /// The process on the PC the host window belongs to: a window the app
    /// opens by itself is told by it as the same app's (see `link`).
    let pid: Int
    private var display: RemoteDisplay
    /// The capture display as the popover names it: "DISPLAY2 · 2560×1600".
    private var hostDisplay: String { Self.name(of: display) }

    private static func name(of display: RemoteDisplay) -> String {
        "\(display.name.replacingOccurrences(of: "\\\\.\\", with: "")) "
            + "· \(display.width)×\(display.height)"
    }

    /// Where this window's client area sits on the capture display.
    private(set) var tile: CGRect

    /// The host's own title bar above the client area, in host pixels on the
    /// capture display: part of the host window, and so of what it covers,
    /// though never in the picture. Scaled from where the window was until the
    /// poll measures it there; see `adoptCaption`.
    private(set) var captionInset: CGFloat

    /// What every other streamed window covers, frame and all. Empty for a
    /// window on its own, which has the whole display.
    private let neighbours: () -> [CGRect]

    /// A `place` was answered, so this window may cover something else now and
    /// the others' room has changed.
    var onPlaced: (() -> Void)?

    /// A `place` on its way, so a neighbour working out its room in the
    /// meantime keeps clear of where this one is going as well as where it is.
    private var requestedInFlight: CGRect?

    /// What the host window covers on the capture display, frame and all: as
    /// last placed, or the tile before then, and wherever a `place` on its way
    /// is taking it. What the neighbours keep clear of.
    var occupied: CGRect {
        withCaption((lastPlacement?.frame ?? tile).union(requestedInFlight ?? .null))
    }

    /// What this window's own room is worked out around: its picture and
    /// where a `place` on its way is taking it -- not the host window, which
    /// for an application that will not be made small enough hangs past the
    /// room, and would make the room grow over a neighbour to hold it.
    private var footprint: CGRect {
        withCaption(tile.union(requestedInFlight ?? .null))
    }

    private func withCaption(_ client: CGRect) -> CGRect {
        CGRect(x: client.minX, y: client.minY - captionInset,
               width: client.width, height: client.height + captionInset)
    }

    /// The part of the capture display this window may grow into, as a client
    /// area: everything free around it, up to its neighbours' edges and a gap,
    /// and the display's own. For a window on its own, the whole display --
    /// the title bar may sit above it, as it always could. The host window is
    /// only ever asked to fit inside this, and the picture never shows past
    /// it, because what lies past it is another window's. See `TileAllocator`.
    var room: CGRect {
        let canvas = CGRect(x: CGFloat(display.x), y: CGFloat(display.y) - captionInset,
                            width: CGFloat(display.width), height: CGFloat(display.height) + captionInset)
        let frame = TileAllocator.room(around: footprint, others: neighbours(), canvas: canvas)
        return CGRect(x: frame.minX, y: frame.minY + captionInset,
                      width: frame.width, height: frame.height - captionInset)
    }

    /// The title bar the application draws inside its own window, in host
    /// pixels at the top of `tile`, as the host last measured it; zero when it
    /// draws none there.
    private var hostTitleBar: CGFloat = 0
    /// Whether that strip is left out of the picture. Off until chosen in the
    /// pill's popover, then kept per program -- see `adoptTitleBar`.
    private var hidesTitleBar = false
    /// The program that owns the host window, "Discord.exe", once the host
    /// has named it.
    private var program = ""
    /// The last placement, so a change to the crop can apply its limits again.
    /// Not private: the tests say what the host answered.
    var lastPlacement: AgentConnection.Placement?

    /// One `place` in flight at a time — see `requestResize`.
    private var resizeInFlight = false
    /// The one automatic fit after opening has been scheduled; see `settleOnce`.
    private var didSettle = false
    private var resizeAgain = false
    private var wantsSettle = false

    /// Watches for the application being closed on the host.
    private var lifeTimer: Timer?
    private var statusInFlight = false
    private var isClosing = false
    /// This window went full screen because the app did on the PC, so it comes
    /// out when the app does. Not when the user put it there themselves.
    private var fullScreenForHost = false
    /// The app is full screen on the PC, whoever put this window there.
    private var appIsFullScreen = false
    /// Between AppKit's will- and did-enter or exit full screen.
    private var fullScreenTransition = false
    /// What the PC last said while that animation ran.
    private var hostFullScreenWish: Bool?
    /// Set while this window is being resized to match the host, so the resize
    /// handler does not bounce the request straight back at it.
    private var isMatchingHostSize = false

    private let pill = QualityPill()
    /// Says how to get the mouse back, the first time this window takes it.
    private let captureHint = CaptureHint()
    /// What the Mac's input method is composing, before it goes to the PC.
    private let compositionNote = CaptureHint(text: "")
    /// What is happening to files dropped on the window; see `filesDropped`.
    private let transferNote = CaptureHint(text: "")
    /// One sending at a time across every window: they share one connection,
    /// and the host keeps one upload at a time.
    private(set) static var isSendingFiles = false {
        // Held from when the files are read, not while an app is still to
        // write the ones it promised: one that hangs never answers.
        didSet { if !isSendingFiles { TransferHold.shared.set(false, for: "sending") } }
    }
    /// Stops this window's files on their way to the PC when it closes.
    private var sendingFiles: AgentConnection.UploadCancellation? {
        didSet { onSendingChange?() }
    }
    /// `isSendingHere` may have changed.
    var onSendingChange: (() -> Void)?
    /// Told the host clipboard's new sequence once dropped files are on it,
    /// so the clipboard sync does not put an older Mac copy over them.
    var onHostClipboardSet: ((Int) -> Void)?
    private var hasExplainedCapture = false
    private var qualityTimer: Timer?
    private var lastFrameCount: UInt64 = 0
    private var lastByteCount: UInt64 = 0
    private var lastSample = Date()

    var onClose: (() -> Void)?
    /// This window has taken the keyboard or given it up. A paste is likely to
    /// follow on whichever machine now has it, which is the moment the
    /// clipboard has to be in step.
    var onKeyboardChange: (() -> Void)?
    /// It is on another screen, or its screen is another size, or it has come
    /// out of a full screen the app went into: see `AppDelegate.growCanvas`.
    var onScreenChange: (() -> Void)?

    /// The screen it can be seen on.
    var shownOnScreen: NSScreen? {
        window.flatMap { $0.isVisible && !$0.isMiniaturized ? $0.screen : nil }
    }
    /// A hand is on its edge, or it is on its way in or out of full screen.
    var isChanging: Bool { fullScreenTransition || window?.inLiveResize == true }
    /// The app itself is full screen on the PC: a film, a game.
    var followsFullScreenApp: Bool { fullScreenForHost }

    /// Backstop for any path that deallocates the window without a close
    /// notification — a run-loop timer outlives its target quite happily.
    deinit {
        lifeTimer?.invalidate()
        qualityTimer?.invalidate()
        displayWatch.map(NotificationCenter.default.removeObserver)
    }

    init(session: StreamSession, agent: AgentConnection,
         remote: RemoteWindow, display: RemoteDisplay, tile: CGRect,
         neighbours: @escaping () -> [CGRect] = { [] }) {
        self.session = session
        self.agent = agent
        self.remoteWindowID = remote.id
        self.pid = remote.pid
        self.windowClass = remote.className
        self.display = display
        self.tile = tile
        self.neighbours = neighbours
        captionInset = CGFloat(remote.naturalCaptionInset)
        super.init()
        build(title: remote.title,
              naturalSize: remote.naturalSize)
        pill.onTitleBarChosen = { [weak self] hides in self?.setHidesTitleBar(hides) }

        if remote.hidesCaptionWhenCropped {
            Log.info("[window] \"\(remote.title)\" has a standard title bar "
                     + "(\(remote.captionInset)px), which the crop already excludes")
        } else {
            // Not a failure: Explorer, Chrome, Discord and friends draw their
            // caption inside the client area, sharing that strip with tabs and
            // the address bar. Cropping the buttons away would take those too, so
            // the buttons stay unless the person hides the strip from the pill --
            // and closing from inside the stream has to work.
            Log.info("[window] \"\(remote.title)\" draws its own title bar, so its "
                     + "window buttons stay visible; watching for it to be closed")
        }
        startWatchingForExit()
    }

    /// Sample the stream once a second for the pill.
    ///
    /// Rates are differenced from cumulative counters rather than read from a
    /// running average, so a stall shows up as the number falling to zero instead
    /// of decaying slowly towards it.
    private func startPollingQuality() {
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, !self.isClosing else { return }
            let now = Date()
            let elapsed = now.timeIntervalSince(self.lastSample)
            guard elapsed > 0.2 else { return }

            let snapshot = self.session.mediaCounters
            // Decoded, not arrived: frames held for a keyframe, or that the
            // decoder failed on, arrive at full rate while the picture is
            // frozen, and the pill said "60" beside a stall card.
            let decoded = self.session.framesDecoded
            let frames = decoded &- self.lastFrameCount
            let bytes = snapshot.bytes &- self.lastByteCount
            self.lastFrameCount = decoded
            self.lastByteCount = snapshot.bytes
            self.lastSample = now

            var stats = QualityPill.Stats()
            stats.fps = Int((Double(frames) / elapsed).rounded())
            stats.bitrateMbps = Double(bytes) * 8 / elapsed / 1_000_000
            stats.latencyMs = snapshot.latencyMs
            stats.droppedFrames = snapshot.dropped
            stats.totalFrames = snapshot.frames
            // What can be heard, not what has arrived: per-app sound arrives
            // as silence whenever the app makes none.
            stats.audioActive = self.session.soundIsAudible
            stats.soundUnavailable = self.session.soundUnavailable
            stats.hostIgnoresSoundQuality = self.session.hostIgnoresSoundQuality
            stats.hostSendsWholePC = self.session.hostSendsWholePC
            stats.hostDisplay = self.hostDisplay
            stats.hostReportsCursor = self.inputCapture?.hostReportsCursorVisibility ?? false
            self.pill.stats = stats
        }
        RunLoop.main.add(timer, forMode: .common)
        qualityTimer = timer
    }

    /// Quit was asked of this app on the PC. Until then a hidden window is
    /// just hidden; after it, one that hid instead of closing is done with.
    var quitRequested = false

    /// The application went on the PC without being quit from here: it crashed,
    /// closed or started itself again, or the PC restarted.
    private(set) var closedOnPC = false
    /// What closed on the PC and takes this window, a dialog of its, along.
    var goneWith: String?

    /// Whether `now`, which the PC lists under a window's number, is another
    /// window than the one streamed under it. Windows gives a window's number
    /// out again once it is gone, and after a restart to anything: the PC knows
    /// better only for a window it has been holding all along, and it holds
    /// none for a Mac that has just come back. Placed all the same, a stranger
    /// was moved to the capture display and shown under the old name.
    ///
    /// A window never changes class. The process tells two windows of one class
    /// apart, but not a Store app's, which Windows lists under the app or under
    /// the frame it runs in, from one moment to the next; nor a console's,
    /// which it lists under one of the programs running in it, and under
    /// another once that one has ended.
    static func isAnotherWindow(windowClass: String, pid: Int, now: RemoteWindow) -> Bool {
        if !windowClass.isEmpty, !now.className.isEmpty, now.className != windowClass { return true }
        return !["ApplicationFrameWindow", "ConsoleWindowClass"].contains(windowClass) && pid != 0 && now.pid != 0 && now.pid != pid
    }

    /// End the session because the application has gone on the host.
    ///
    /// Called from the host's push and from the poll below, whichever notices
    /// first; `isClosing` makes the second one a no-op. `noticedBy` says which
    /// did, because "the push never arrived and the backstop caught it a second
    /// later" and "the push worked" look identical from the outside.
    func hostWindowClosed(noticedBy route: String) {
        guard !isClosing else { return }
        Log.info("[window] the host application closed (\(route)); ending the stream")
        closedOnPC = !quitRequested
        close()
    }

    /// The same, and its number is another window's now: that one is owed
    /// nothing, and is not to be told to let go of what it was never asked.
    func hostWindowReplaced() {
        numberIsAnothers = true
        hostWindowClosed(noticedBy: "another window has its number now")
    }

    private var numberIsAnothers = false

    /// Poll the host for this window still existing.
    ///
    /// A backstop behind the host's own push, not the primary route: the agent
    /// reports a closure the moment its watcher sees it, and this catches the
    /// case where that notice never arrives — a push sent while the socket was
    /// being replaced, or an agent old enough not to send one at all.
    ///
    /// Every five seconds, and never more than one in flight: the push covers
    /// the common case, and a host stuck on a slow request must not have a
    /// queue of these building up behind it. Nor asked while a launch is out:
    /// it would only be answered once the launch is, and the push still comes.
    ///
    /// The same answer says whether the window is on the PC's screen at all,
    /// and while it is not the next is a second away; see `OffScreenWatch`.
    private func startWatchingForExit() {
        let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self, !self.isClosing, !self.statusInFlight,
                  !self.agent.isLaunching else { return }
            self.statusInFlight = true
            self.agent.windowStatus(id: self.remoteWindowID) { [weak self] status in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.statusInFlight = false
                    // A dropped agent connection reports nil, not death. Closing
                    // the window on a transient failure would be worse than
                    // doing nothing.
                    guard let status else { return }
                    if status.isAlive, self.quitRequested, !status.isVisible {
                        // Asked to quit, it went to the notification area
                        // instead -- Steam, Discord -- and nothing is left to show.
                        self.hostWindowClosed(noticedBy: "quit to the notification area")
                    } else if status.isAlive {
                        self.reportOffScreen(status)
                        self.reportOcclusion(status)
                        self.adoptCaption(status.captionInset)
                    } else {
                        self.hostWindowClosed(noticedBy: "poll")
                    }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        lifeTimer = timer
    }

    /// How many of the PC's pixels one point here shows.
    ///
    /// On the virtual display two, on any screen: SolStream keeps Windows at
    /// 200% there, so what is a hundred wide to a PC application is two hundred
    /// of its pixels. One each on a screen that is not Retina drew every
    /// application twice as large as on a MacBook, in a quarter of the room;
    /// its picture is drawn at half size there instead. Both screens the same,
    /// so a window keeps its size and the application's as it is moved between
    /// them. On a real monitor, whose scaling is whatever its owner likes, the
    /// screen's own.
    static func pixelsPerPoint(backing: CGFloat, isVirtual: Bool) -> CGFloat {
        isVirtual ? max(backing, 2) : backing
    }

    private func pixelsPerPoint(on screen: NSScreen) -> CGFloat {
        Self.pixelsPerPoint(backing: screen.backingScaleFactor, isVirtual: display.isVirtual)
    }

    /// `pixelsPerPoint`, or what of it `room` has for a picture of `size`
    /// points: a window zoomed or in full screen on a screen larger than the
    /// PC's display is filled with the picture enlarged, both sides alike,
    /// instead of being snapped back to the display's size or given bars.
    ///
    /// - Parameter fills: whether the window may be larger than its room. Not
    ///   beside other windows, where the room is what they leave: the
    ///   application would grow and shrink with its neighbours.
    static func fittedScale(_ scale: CGFloat, size: CGSize, room: CGSize, fills: Bool) -> CGFloat {
        guard fills, size.width >= 1, size.height >= 1, room.width >= 1, room.height >= 1 else {
            return scale
        }
        return min(scale, room.width / size.width, room.height / size.height)
    }

    /// An enlarged picture's scale, kept from when this window was matched to
    /// the size the application took, for as long as the window stays at it.
    /// Worked out again from the smaller window, the picture would be enlarged
    /// less and the window shrink again, a little more at every answer.
    struct KeptScale: Equatable {
        let scale: CGFloat
        /// What it was enlarged from, the window, and its room on the display.
        let full: CGFloat, size: CGSize, room: CGSize

        /// The scale still, or nil once the window was resized or moved to
        /// another screen, or its room is another.
        func held(full: CGFloat, size: CGSize, room: CGSize) -> CGFloat? {
            full == self.full && room == self.room && abs(size.width - self.size.width) <= 1
                && abs(size.height - self.size.height) <= 1 ? scale : nil
        }
    }

    private var keptScale: KeptScale?

    /// The scale this window, as it is now, shows the PC's picture at.
    private func pictureScale(in window: NSWindow, on screen: NSScreen, room: CGRect) -> CGFloat {
        let full = pixelsPerPoint(on: screen)
        let size = window.contentView?.bounds.size ?? .zero
        let fills = neighbours().isEmpty || window.styleMask.contains(.fullScreen)
        let room = pictureRoom(in: room)
        if fills, let kept = keptScale?.held(full: full, size: size, room: room) { return kept }
        return leastScale(Self.fittedScale(full, size: size, room: room, fills: fills), in: window, room: room)
    }

    /// `scale`, or more pixels to a point where the application's smallest
    /// size is more than the Mac's screen has room for: all of it is shown,
    /// as of a window that can't be resized. By the size the PC reports, so
    /// what is asked of it next is what it is shown at -- going by the answer
    /// instead, each request was for a narrower window than the last. A window
    /// the user made taller than the screen's room, behind the Dock, keeps its
    /// size. `room` is the picture's on the PC.
    private func leastScale(_ scale: CGFloat, in window: NSWindow, room: CGSize) -> CGFloat {
        guard let placement = lastPlacement, placement.isResizable,
              let most = contentRoom(of: window) else { return scale }
        let size = window.contentView?.bounds.size ?? .zero
        let least = CGSize(width: min(placement.minimumSize.width, room.width),
                           height: min(placement.minimumSize.height - hiddenStrip, room.height))
        return Self.wholeScale(scale, pixels: least, room: CGSize(width: max(most.width, size.width),
                                                                  height: max(most.height, size.height)))
    }

    /// What of `room` is the picture's: with the application's title bar left
    /// out, less. Shown again, the picture has more, and the scale is another.
    private func pictureRoom(in room: CGRect) -> CGSize {
        CGSize(width: room.width, height: room.height - hiddenStrip)
    }

    /// How much of the screen a window may take when it opens. Not a limit on
    /// the window — it resizes to anything afterwards — just a starting size that
    /// leaves the desktop visible around it.
    static let openingScreenFraction: CGFloat = 0.72

    /// The size, in points, that a window showing a host window this big should
    /// open at. Pure, so the rule can be tested without a screen.
    static func openingSize(hostPixels: CGSize, scale: CGFloat, visible: CGSize) -> CGSize {
        let room = CGSize(width: visible.width * openingScreenFraction,
                          height: visible.height * openingScreenFraction)
        guard hostPixels.width > 0, hostPixels.height > 0, scale > 0 else {
            return room
        }
        let points = CGSize(width: hostPixels.width / scale, height: hostPixels.height / scale)
        // One factor for both axes: a window that has to come down keeps the
        // application's proportions instead of being squashed on whichever axis
        // was the tighter fit. Never above 1 — this only ever shrinks, because
        // stretching a small application to a "nicer" size would be worse than
        // any size it chose for itself.
        let shrink = min(1, min(room.width / points.width, room.height / points.height))
        return CGSize(width: (points.width * shrink).rounded(),
                      height: (points.height * shrink).rounded())
    }

    /// Put the window on screen, stepped down and right from `previous` --
    /// the stream window in front -- or centred when there is none.
    ///
    /// Every window is built at the same default rectangle, so streaming two
    /// applications opened one exactly behind the other: the log said two
    /// windows were attached, the screen showed one, and the second was only
    /// reachable through the Window menu. AppKit's own cascade is the answer it
    /// uses for document windows, which is the same problem.
    ///
    /// From where that window is now, not from where the last one was opened:
    /// a point kept between opens went on stepping down-right for as long as
    /// any window was left, and knew nothing of a window since moved.
    /// - Parameter whenPlaced: kept invisible until the PC's window is where
    ///   this one shows it -- for a window opening beside a picture already
    ///   live, which then has no card to put up, and whose first frames show
    ///   whatever was on that part of the display before.
    /// - Parameter quietly: a window the PC opened by itself. With another
    ///   Mac app in front it is only put in front of SolStream's own windows:
    ///   not made key, and SolStream is not brought forward.
    /// - Parameter beside: it comes back by itself, while the person may be
    ///   at work in another window or another app: just behind `previous`, and
    ///   neither it nor SolStream is brought forward.
    /// - Parameter others: the stream windows already open, for a window
    ///   going back to its own place to keep off.
    func show(after previous: NSWindow? = nil, whenPlaced: Bool = false, quietly: Bool = false,
              beside: Bool = false, others: [NSWindow] = []) {
        if whenPlaced, !firstPlacementDone {
            revealWhenPlaced = true
            window?.alphaValue = 0
        }
        arrange(after: previous, others: others)
        if beside, let previous, previous.isVisible {
            window?.order(.below, relativeTo: previous.windowNumber)
            return
        }
        guard !beside, Follow.showActivates(quietly: quietly, appActive: NSApp.isActive) else {
            window?.orderFront(nil)
            return
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Put the window where `show` shows it.
    func arrange(after previous: NSWindow? = nil, others: [NSWindow] = []) {
        guard let window else { return }
        if restorePlace(others: others) {
            // Where it was last put.
        } else if let previous, previous.isVisible, !previous.isMiniaturized,
           !previous.styleMask.contains(.fullScreen) {
            window.setFrameTopLeftPoint(NSPoint(x: previous.frame.minX, y: previous.frame.maxY))
            // From zero the window stays put and the step is returned.
            window.cascadeTopLeft(from: window.cascadeTopLeft(from: .zero))
        } else {
            // The window is built at origin (0,0), which in macOS is the
            // BOTTOM-left of the screen. That went unnoticed while every
            // streamed window was very nearly screen-sized — it had nowhere
            // to sit but roughly where it belonged. Opening applications at
            // their own size made it plain: Character Map appeared in the
            // bottom-left corner, half of it below the edge of the display.
            window.center()
        }
        noteOwnFrame()
        watchDisplays()
    }

    // MARK: - Its place on the Mac

    /// What this window's place is kept under between runs; nil for one whose
    /// place is nobody's choice. See `StreamPlaces`.
    var placeKey: String?
    /// Where to look while nothing is kept under it: the app at its PC's
    /// other addresses.
    var otherPlaceKeys: [String] = []
    /// Where they are kept; the tests keep their own.
    var placeDefaults = UserDefaults.solStream
    /// Its frame as this app last set it, or as somebody left it since, and
    /// the displays there were then: whatever differs from it on the same
    /// displays was done by hand.
    private var ownFrame: NSRect?
    private var ownScreens: [NSRect] = []
    /// Where somebody put the window. Not where it is: the PC's app may have
    /// made it smaller since, or macOS moved it off a display unplugged.
    private var chosenPlace: StreamPlaces.Place?

    private func noteOwnFrame() {
        ownFrame = window?.frame
        ownScreens = NSScreen.screens.map(\.frame)
    }

    /// Go back to where the app's window was last put; false when that is
    /// nowhere, or nowhere that can be reached. Not private, for the tests.
    func restorePlace(others: [NSWindow]) -> Bool {
        guard let window, let placeKey,
              let kept = StreamPlaces.place(for: placeKey, or: otherPlaceKeys,
                                            in: placeDefaults) else { return false }
        let content = window.contentView?.bounds.size ?? .zero
        guard let place = StreamPlaces.opening(
            kept, chrome: CGSize(width: window.frame.width - content.width,
                                 height: window.frame.height - content.height),
            others: others.map { CGPoint(x: $0.frame.minX, y: $0.frame.maxY) }) else { return false }
        // Not a resize to tell the PC of: its window is placed to fit this
        // one right after. Beside other windows it opens at the size there is
        // room for on the capture display, as it was built.
        if neighbours().isEmpty {
            isMatchingHostSize = true
            window.setContentSize(place.size)
            DispatchQueue.main.async { [weak self] in self?.isMatchingHostSize = false }
        }
        window.setFrameTopLeftPoint(place.corner)
        noteOwnFrame()
        return true
    }

    /// Take in what somebody has done to the window since it was last looked
    /// at: called for every move and resize, and before it is fitted to the
    /// PC's window, which is this app's doing.
    private func noteArranged() {
        guard let window, let ownFrame, let content = window.contentView?.bounds.size,
              !isMatchingHostSize, !fullScreenTransition,
              !window.styleMask.contains(.fullScreen) else { return }
        guard ownScreens == NSScreen.screens.map(\.frame) else {
            // macOS has moved it, for a display that came or went.
            return noteOwnFrame()
        }
        let frame = window.frame
        let moved = abs(frame.minX - ownFrame.minX) > 2 || abs(frame.maxY - ownFrame.maxY) > 2
        let resized = abs(frame.width - ownFrame.width) > 2 || abs(frame.height - ownFrame.height) > 2
        guard moved || resized else { return }
        // The half nobody touched stays as it was kept: moved while the app
        // showed its small sign-in window, it keeps the size it had.
        let before = chosenPlace ?? placeKey.flatMap {
            StreamPlaces.place(for: $0, or: otherPlaceKeys, in: placeDefaults)
        }
        // But not a corner on a display that has gone, with which the size
        // would not be taken either.
        let corner = CGPoint(x: frame.minX, y: frame.maxY)
        let kept = before.map(\.corner).flatMap {
            WindowPlace.reachable($0, width: content.width, on: NSScreen.screens.map(\.visibleFrame))
                ? $0 : nil
        }
        chosenPlace = .init(corner: moved ? corner : kept ?? corner,
                            size: resized ? content : before?.size ?? content)
        noteOwnFrame()
    }

    /// A display came or went. macOS moves the windows for it about now, and
    /// where they are once it has is where the next move by hand starts from.
    private func watchDisplays() {
        displayWatch = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil,
            queue: .main) { [weak self] _ in
            self?.onScreenChange?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                // Not the frame of a full screen: out of it again, the window
                // would look moved by hand. `noteArranged` sees to it then.
                guard let self, !self.isClosing, self.ownFrame != nil, !self.fullScreenTransition,
                      self.window?.styleMask.contains(.fullScreen) == false,
                      self.ownScreens != NSScreen.screens.map(\.frame) else { return }
                self.noteOwnFrame()
            }
        }
    }
    private var displayWatch: NSObjectProtocol?

    /// Keep where somebody put the window for the next time its app is opened.
    func rememberPlace() {
        noteArranged()
        guard let placeKey, let chosenPlace else { return }
        StreamPlaces.keep(chosenPlace, for: placeKey, in: placeDefaults)
    }

    func windowDidMove(_ notification: Notification) {
        noteArranged()
    }

    /// Take the title bar's height as the host measures it now. Only once the
    /// window has been placed, so it is measured on the capture display and
    /// not on the monitor it came from; and the neighbours are told, since
    /// what this window covers has changed with it.
    private func adoptCaption(_ measured: Int?) {
        guard let measured, measured >= 0, lastPlacement != nil, !isClosing,
              CGFloat(measured) != captionInset else { return }
        Log.info("[window] the host's title bar is \(measured) px on the capture display "
                 + "(was taken as \(Int(captionInset)))")
        captionInset = CGFloat(measured)
        onPlaced?()
    }

    /// Another window was added, closed or resized, so this one's `room` may
    /// have changed: hold the window to it again, so a drag stops at the
    /// neighbour's edge instead of being snapped back after it.
    func neighboursChanged() {
        guard !isClosing, let lastPlacement, let window,
              let screen = window.screen ?? NSScreen.main else { return }
        applySizeLimits(lastPlacement, achieved: picture(of: tile), scale: pixelsPerPoint(on: screen))
    }

    func close() {
        if let window {
            MainActor.assumeIsolated { _ = TokenPrompt.withdraw(over: window) }
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
        }
        window?.close()
    }

    // MARK: - Dialogs the application opens

    /// The dialogs its application has open over it on the PC, shown over
    /// this window; see `OwnedWindow`.
    private(set) var ownedWindows: [OwnedWindow] = []

    /// The streamed window that owns this one on the PC, for a dialog that
    /// had to be given a tile of its own; it closes with that window.
    var ownerID: UInt64?

    /// The app this window was opened for, from the picker, a launcher or
    /// Add App: what its Try Again opens again and what Add to Dock adds
    /// while it is in front. A window the app opened by itself takes the link
    /// of a streamed window of the same process, if one has one (see
    /// `AppDelegate.inheritedLink`); nil for one from another program, and
    /// for a whole display.
    var link: AppLink?

    /// This window, or a dialog over it, has the keyboard: what the clipboard
    /// and the notes mean by the stream having it.
    var hasKeyboard: Bool {
        windowWithKeyboard != nil
    }

    /// Not private, for the tests: no window is key there.
    lazy var isKey: () -> Bool = { [weak self] in self?.window?.isKeyWindow == true }

    /// The PC's window that is typed into: this one's, or a dialog's over it.
    var windowWithKeyboard: UInt64? {
        isKey() ? remoteWindowID
            : ownedWindows.first { $0.isKey }?.remoteWindowID
    }

    /// On its way out: a dialog closing with it gives nothing back to it.
    var isGoing: Bool { isClosing || closingOwned }

    /// Its dialogs are being closed together -- with it, or under an error
    /// card -- so one that had the keyboard gives it back to nobody: that
    /// would send `focus` and start the capture for a stream that has ended.
    private var closingOwned = false

    /// Close the dialogs shown over it: they are a picture of something
    /// that has stopped, and would sit over the card's Try Again.
    private func closeOwned() {
        deferredOwned.removeAll()
        let owned = ownedWindows
        ownedWindows.removeAll()
        closingOwned = true
        owned.forEach { $0.close() }
        closingOwned = false
        applySubtitle()
    }

    /// Dialogs that opened while this window was in the Dock, to be shown
    /// when it comes back; see `mirror`.
    private(set) var deferredOwned: [OpenedWindow] = []

    /// The PC said `id` has gone: true if it was a dialog still waiting for
    /// this window to come out of the Dock.
    func forgetDeferred(id: UInt64) -> Bool {
        let before = deferredOwned.count
        deferredOwned.removeAll { $0.id == id }
        return deferredOwned.count != before
    }

    // MARK: - Seen or not

    /// Whether a window macOS reports as `occlusion`, and minimised or not,
    /// can be seen at all. Covered, minimised and on another Space all leave
    /// `.visible` out; minimised is asked as well, for the moment between
    /// the Dock taking it and the occlusion change. Pure, for the tests.
    static func isShown(occlusion: NSWindow.OcclusionState, miniaturized: Bool) -> Bool {
        occlusion.contains(.visible) && !miniaturized
    }

    /// This window, or a dialog shown over it, can be seen now. Until the
    /// window exists, it counts as seen: it is about to be.
    var isShown: Bool {
        guard let window else { return true }
        return Self.isShown(occlusion: window.occlusionState, miniaturized: window.isMiniaturized)
            || ownedWindows.contains { $0.isShown }
    }

    /// Whether this window can be seen changed; the owner works out the
    /// stream's rate from all of them. See `HiddenRate`.
    var onShownChange: (() -> Void)?

    /// Out of sight, but there: not in the Dock, nor hidden with the app.
    static func isCovered(_ window: NSWindow) -> Bool {
        !window.occlusionState.contains(.visible) && window.isVisible && !window.isMiniaturized
    }

    /// Drawing stops while the window cannot be seen, and starts again with
    /// the newest picture at once when it can. See `MetalView.setDrawingPaused`.
    private func shownChanged() {
        guard let window else { return }
        let shown = Self.isShown(occlusion: window.occlusionState,
                                 miniaturized: window.isMiniaturized)
        if metalView?.isDrawingPaused == shown {
            Log.info("[window] \"\(appTitle)\" is \(shown ? "seen again" : "out of sight"); "
                     + "\(shown ? "drawing" : "not drawing")")
        }
        metalView?.setDrawingPaused(!shown, covered: Self.isCovered(window))
        onShownChange?()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        shownChanged()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        shownChanged()
    }

    /// Called when this window returns from the Dock with dialogs that opened
    /// while it was minimized, so the delegate can route them through
    /// `missedOpens` and `followMissed()`.
    var onDeferredOwnedReady: (([OpenedWindow]) -> Void)?

    /// Enqueue a deferred dialog without miniaturizing the window; for tests.
    func deferOwnedForTesting(_ opened: OpenedWindow) {
        if !deferredOwned.contains(where: { $0.id == opened.id }) {
            deferredOwned.append(opened)
        }
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        shownChanged()
        let waiting = deferredOwned
        deferredOwned.removeAll()
        guard !waiting.isEmpty else { return }
        if let onDeferredOwnedReady {
            onDeferredOwnedReady(waiting)
            return
        }
        // Standalone fallback when no AppDelegate owns this window.
        for opened in waiting {
            // Where it is now, and whether it still is: it may have moved or
            // gone while this window was away.
            agent.windowStatus(id: opened.id) { [weak self] status in
                DispatchQueue.main.async {
                    guard let self, !self.isClosing, self.metalView?.isShowingError != true else { return }
                    guard let status else {
                        if !self.deferredOwned.contains(where: { $0.id == opened.id }) {
                            self.deferredOwned.append(opened)
                        }
                        return
                    }
                    guard status.isAlive, status.isVisible, !status.isMinimized else {
                        Log.info("[follow] not showing \(Follow.describe(opened)): it went "
                                 + "while its window was in the Dock")
                        return
                    }
                    guard self.ownedWindow(id: opened.id) == nil else { return }
                    let frame = status.frame ?? Follow.frame(of: opened)
                    guard Follow.onCaptureDisplay(frame,
                                                  display: AppDelegate.displayRect(self.display)) else {
                        Log.info("[follow] not showing \(Follow.describe(opened)): it left the "
                                 + "capture display while its window was in the Dock")
                        return
                    }
                    Log.info("[follow] showing \(Follow.describe(opened)) now its window is "
                             + "back from the Dock")
                    self.mirror(opened.moved(to: frame))
                }
            }
        }
    }

    func ownedWindow(id: UInt64) -> OwnedWindow? {
        ownedWindows.first { $0.remoteWindowID == id }
    }

    /// What the picture shows of the PC, in its virtual-desktop pixels.
    var shownPicture: CGRect { picture(of: tile) }

    /// The picture's view on the Mac's screen, in points.
    var contentOnScreen: CGRect? {
        guard let window, let view = window.contentView else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    /// Show `opened`, a dialog the application opened over this window, as a
    /// child of it. Nil when this window is on its way out or showing an error.
    @discardableResult
    func mirror(_ opened: OpenedWindow) -> OwnedWindow? {
        guard !isClosing, let window, metalView?.isShowingError != true else { return nil }
        // Not over a window in the Dock: a child window there would sit on
        // the desktop with nothing under it. Shown when it comes back.
        if window.isMiniaturized {
            if !deferredOwned.contains(where: { $0.id == opened.id }) {
                deferredOwned.append(opened)
            }
            return nil
        }
        let owned = OwnedWindow(session: session, agent: agent, opened: opened,
                                display: display, parent: self)
        owned.onClose = { [weak self, weak owned] in
            guard let self else { return }
            self.ownedWindows.removeAll { $0 === owned }
            self.applySubtitle()
            // One window fewer that may be seen: the frame rate is asked again.
            self.onShownChange?()
        }
        owned.onKeyboardChange = { [weak self] in self?.keyboardChanged() }
        owned.onShownChange = { [weak self] in self?.onShownChange?() }
        ownedWindows.append(owned)
        if let shape = lastCursor {
            owned.hostCursorChanged(shape)
        }
        owned.show()
        // The dialog is what was named as in front; it is in front here too.
        applySubtitle()
        return owned
    }

    /// The Mac cursor last shown for the PC's, for a dialog opened after it.
    private var lastCursor: NSCursor?

    private func repositionOwned() {
        ownedWindows.forEach { $0.reposition() }
    }

    private var offScreen = OffScreenWatch()

    /// Say when the streamed window is minimised or hidden on the PC, and stop
    /// once it is back.
    private func reportOffScreen(_ status: RemoteWindowStatus) {
        guard !isClosing else { return }
        let before = offScreen.said
        if offScreen.take(status, placed: lastPlacement != nil) {
            // The timer goes on at its own pace from there.
            lifeTimer?.fireDate = Date(timeIntervalSinceNow: 1)
        }
        guard offScreen.said != before else { return }
        Log.info("[window] \"\(appTitle)\" is "
                 + (offScreen.said.map { "\($0) on the PC" } ?? "back on the PC's screen"))
        applySubtitle()
    }

    /// Whether the last poll said something was covering the host window, so
    /// the overlay is only touched when the answer changes.
    private var wasOccluded = false

    /// Say when something on the PC is covering the streamed window.
    ///
    /// The crop is a rectangle on a shared display, so anything drawn over the
    /// tile — a firewall prompt, say — arrives looking exactly like part of the
    /// application.
    ///
    /// Said in the title bar, not on the status overlay: `MetalView.present()`
    /// hides the overlay on every frame, and a covered window goes on
    /// delivering frames. The subtitle is also where the host's own `occluded`
    /// push says it, so the two routes agree.
    private func reportOcclusion(_ status: RemoteWindowStatus) {
        guard !isClosing, status.isOccluded != wasOccluded else { return }
        wasOccluded = status.isOccluded
        if status.isOccluded {
            let culprit = status.occludedBy.flatMap { $0.isEmpty ? nil : $0 }
            Log.info("[window] something on the host is covering this window"
                     + (culprit.map { ": \($0)" } ?? ""))
            // The host does not always know what is on top — an unnamed window,
            // or one belonging to a process it cannot open — and "covered by
            // something" is still worth saying when the name is missing.
            // Unless the PC's own push has said it better already.
            setOccludedBy(culprit ?? occludedBy ?? "Something")
        } else {
            Log.info("[window] the host window is clear again")
            setOccludedBy(nil)
        }
    }

    /// Show the cursor the host is showing, so hovering a text field over the
    /// stream gives an I-beam here too.
    func setRemoteCursor(_ cursor: NSCursor) {
        metalView?.remoteCursor = cursor
        lastCursor = cursor
        ownedWindows.forEach { $0.hostCursorChanged(cursor) }
    }

    /// The host's cursor changed: its shape, by name, as the agent pushes it,
    /// or "hidden" when it has none on screen.
    ///
    /// Hidden still draws an arrow over the picture -- see
    /// `HostCursor.macCursor` -- and goes to the input capture, which in
    /// gaming mode takes the mouse for the game and gives it back when a shape
    /// returns.
    ///
    /// The host speaks only on a change, so this wants calling once as the
    /// window opens as well, with the last push the connection heard: a game
    /// already in play has nothing new to say, and a window that never hears
    /// "hidden" takes the mouse on a click and keeps it through the first
    /// pause menu. Nothing is kept from one window for the next instead: no
    /// window hears the pushes sent while the picker has the connection, so
    /// whatever was kept would be stale.
    /// - Parameter reportsHidden: the push said the host reports a hidden
    ///   cursor at all, so gaming mode follows it from here rather than after
    ///   seeing a whole hide and show.
    func hostCursorChanged(_ shape: String, reportsHidden: Bool = false) {
        setRemoteCursor(HostCursor.macCursor(for: shape))
        guard let capture = inputCapture else { return }
        if reportsHidden { capture.hostReportsCursorVisibility = true }
        capture.hostCursorVisibilityChanged(hidden: HostCursor.isHidden(shape))
    }

    /// Show the note on the first capture, and take it away when the mouse is
    /// given back: by then it is out of date.
    private func pointerCaptureChanged(_ captured: Bool) {
        guard captured else {
            captureHint.dismiss()
            return
        }
        guard !hasExplainedCapture else { return }
        hasExplainedCapture = true
        captureHint.flash()
    }

    /// The capture display's size, in its own pixels.
    private var displaySize: CGSize { CGSize(width: display.width, height: display.height) }

    /// `rect`, in the capture display's pixels, in the encoded picture's.
    ///
    /// The same almost always: the canvas is asked for at the display's size.
    /// But a canvas is held to what the encoder takes -- 4096 a side -- and a
    /// display past that, an ultrawide at 5120 or a virtual display set
    /// larger, is scaled into it. The crop was taken in display pixels from
    /// a picture in canvas pixels, and the pointer divided by the canvas: the
    /// picture showed the wrong part, squeezed, and a click on the right of
    /// the window landed on the display's last column.
    static func canvasRect(_ rect: CGRect, display: CGSize, canvas: CGSize) -> CGRect {
        guard display.width > 0, display.height > 0, canvas.width > 0, canvas.height > 0,
              display != canvas else { return rect }
        let sx = canvas.width / display.width
        let sy = canvas.height / display.height
        return CGRect(x: rect.minX * sx, y: rect.minY * sy,
                      width: rect.width * sx, height: rect.height * sy)
    }

    /// A length in display pixels, in the canvas's; see `canvasRect`. The
    /// larger of the two axes' scales, as a guard must be: it is one figure
    /// for both, and too small on either lets the pointer into the band.
    private func canvasPixels(_ length: CGFloat) -> CGFloat {
        let scaled = Self.canvasRect(CGRect(x: 0, y: 0, width: length, height: length),
                                     display: displaySize, canvas: session.canvasSize)
        return max(scaled.width, scaled.height)
    }

    /// Point this window at a different region of the canvas: the host
    /// window's client area, of which the picture shows `picture(of:)`.
    func setTile(_ rect: CGRect) {
        tile = rect
        let shown = picture(of: rect)
        let crop = Self.canvasRect(CGRect(x: shown.minX - CGFloat(display.x),
                                          y: shown.minY - CGFloat(display.y),
                                          width: shown.width, height: shown.height),
                                   display: displaySize, canvas: session.canvasSize)
        metalView?.sourceRect = crop
        inputCapture?.displayPixelsPerCanvasPixel = displaySize.width > 0 && session.canvasSize.width > 0
            ? displaySize.width / session.canvasSize.width : 1
        inputCapture?.sourceRect = crop
        inputCapture?.guardsTopEdge = picture(of: rect).minY == rect.minY
        inputCapture?.canvasSize = session.canvasSize
        repositionOwned()
        // Deliberately NO contentAspectRatio. The remote window resizes to match
        // whatever shape we are dragged into, so locking the aspect would stop
        // the very thing that makes this feel native — stretch either axis and
        // the Windows app reflows, exactly as a local window would.
    }

    // MARK: - The application's own title bar

    /// Host pixels left off the top of the host window's client area.
    private var hiddenStrip: CGFloat { hidesTitleBar ? hostTitleBar : 0 }

    /// The part of the host window's client area `rect` that the picture shows:
    /// all of it, or all but the application's own title bar. The crop and the
    /// pointer both follow this, so a click lands where it was aimed either way.
    private func picture(of rect: CGRect) -> CGRect {
        let strip = min(hiddenStrip, max(rect.height - 1, 0))
        return CGRect(x: rect.minX, y: rect.minY + strip,
                      width: rect.width, height: rect.height - strip)
    }

    /// Take the host's measurement of the application's own title bar, and the
    /// choice kept for this program the first time the host names it.
    private func adoptTitleBar(_ placement: AgentConnection.Placement) {
        if program.isEmpty, !placement.program.isEmpty {
            program = placement.program
            hidesTitleBar = StreamSettings.shared.hidesTitleBar(of: program)
            if hidesTitleBar {
                Log.info("[window] leaving \(program)'s own title bar out of the picture, as chosen before")
            }
        }
        hostTitleBar = placement.titleBarHeight
        pill.hidesTitleBar = hostTitleBar > 0 ? hidesTitleBar : nil
    }

    /// Leave the application's own title bar out of the picture, or put it back.
    ///
    /// This window loses or gains the strip and the host window keeps its size,
    /// so the application does not lay itself out again, and nothing goes to
    /// the host but the pointer's new mapping.
    private func setHidesTitleBar(_ hides: Bool) {
        guard hides != hidesTitleBar, !isClosing else { return }
        hidesTitleBar = hides
        if !program.isEmpty {
            StreamSettings.shared.setHidesTitleBar(hides, of: program)
        }
        Log.info("[window] \(hides ? "hiding" : "showing") the application's own title bar "
                 + "(\(Int(hostTitleBar)) px)")
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        let scale = pixelsPerPoint(on: screen)
        let shown = picture(of: tile)
        if let lastPlacement {
            applySizeLimits(lastPlacement, achieved: shown, scale: scale)
        }
        setTile(tile)
        matchWindow(to: shown, scale: pictureScale(in: window, on: screen, room: room), room: room)
    }

    // MARK: - Window

    private func build(title: String, naturalSize: CGSize) {
        // Open at the size the application already is, not at the size of the
        // tile it may grow into (for one application that is the whole capture
        // display), converted by the backing scale and capped well short of
        // the screen — see `openingSize`.
        let screen = NSScreen.main
        let scale = screen.map(pixelsPerPoint(on:)) ?? 2
        let visible = screen?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        var wanted = naturalSize.width > 0 && naturalSize.height > 0 ? naturalSize : tile.size
        // Beside other windows, no bigger than its room: the host window
        // cannot be, and opening bigger only to be snapped back is a jump on
        // screen. A window on its own opens as it always did.
        if !neighbours().isEmpty {
            let room = self.room
            wanted = CGSize(width: min(wanted.width, room.width),
                            height: min(wanted.height, room.height))
        }
        let content = NSRect(origin: .zero,
                             size: Self.openingSize(hostPixels: wanted, scale: scale,
                                                    visible: visible))
        let window = NSWindow(contentRect: content,
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = title
        appTitle = title
        window.titlebarAppearsTransparent = true
        // An NSWindow created directly releases itself on close, which ARC then
        // releases again from the property below: a crash at the next drain.
        window.isReleasedWhenClosed = false
        // Solar's `ground` behind a transparent title bar, held in the dark
        // appearance whatever the Mac's: a video frame belongs in a dark frame,
        // and in the light appearance AppKit would draw the title black on
        // near-black and the pill grey on grey.
        window.backgroundColor = DS.ground
        window.appearance = NSAppearance(named: .darkAqua)
        window.collectionBehavior = [.fullScreenPrimary]
        window.minSize = NSSize(width: 320, height: 200)
        // Without this the window server never delivers mouse-moved events, so
        // hovering would move nothing on the host.
        window.acceptsMouseMovedEvents = true
        window.delegate = self

        let view = MetalView(frame: content)
        window.contentView = view
        view.describe(title)
        metalView = view
        // Until its place on the PC is settled; see `hideStatus`.
        view.holdsStatus = true

        // Over the picture rather than in the title bar: it is about the
        // pointer, which has just vanished from exactly there.
        view.addOverlayNote(captureHint)
        NSLayoutConstraint.activate([
            captureHint.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            captureHint.topAnchor.constraint(equalTo: view.topAnchor, constant: DS.Space.x4),
            captureHint.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor,
                                               constant: -2 * DS.Space.x4),
        ])
        view.onDropFiles = { [weak self] urls in self?.filesDropped(urls) ?? false }
        view.onDropPromises = { [weak self] promises in self?.filesPromised(promises) ?? false }
        compositionClearsNote = Self.layOutNotes(foot: transferNote, above: compositionNote, in: view)

        let capture = InputCapture()
        capture.attach(to: view)
        capture.sendsScanCodes = session.hostTakesScanCodes
        capture.sendsKeyCharacters = session.hostTakesKeyCharacters
        capture.sendsShortcutLetters = session.hostTakesShortcutLetters
        capture.hostName = session.host
        capture.onInput = { [weak self] packet in
            self?.session.sendInput(packet)
        }
        capture.acceptsInput = { [weak self] in
            self?.session.acceptsInput ?? false
        }
        capture.onPointerCaptureChanged = { [weak self] captured in
            self?.pointerCaptureChanged(captured)
        }
        capture.isOverOwnUI = { [weak view] point in view?.isOverStatusCard(point) ?? false }
        capture.pressesOwnButton = { [weak view] in view?.pressErrorButton() ?? false }
        inputCapture = capture
        // Left clicks in the picture, which AppKit hands the view only when
        // they do not start a resize or a move of the window, and the click
        // that makes this window key, which the capture's monitor runs too
        // early to see.
        view.onMouseDown = { [weak capture] event in capture?.handleViewPress(event) }
        view.onScroll = { [weak capture] event in capture?.handleViewScroll(event) }
        // An emoji from the Character Viewer, or dictation, goes to the PC
        // as the text it is. The view must have the keyboard focus for the
        // system to offer either.
        view.onInsertText = { [weak capture] text in capture?.sendText(text) }
        view.onEditCommand = { [weak capture] command in capture?.send(command) }
        view.takesEditCommands = { [weak capture] in capture?.takesEditCommands ?? false }
        // A Japanese, Chinese or Korean input method selected on the Mac
        // composes here, and only what it settles on goes to the PC.
        capture.inputMethodHandles = { [weak view] event in view?.handToInputMethod(event) ?? false }
        capture.inputMethodConverts = { [weak view] event in view?.handConversion(event) ?? false }
        capture.inputMethodComposing = { [weak view] in view?.hasMarkedText() ?? false }
        capture.sizeDrawingUnscaled = { [weak view] in view?.sizeDrawingUnscaled($0) }
        capture.settlesComposition = { [weak view] in view?.settleComposition() }
        view.onMarkedText = { [weak self] text in self?.showComposition(text) }
        window.initialFirstResponder = view
        window.makeFirstResponder(view)

        // The quality pill lives in the title bar accessory so it sits in the
        // chrome rather than over the application, and never moves as the window
        // resizes.
        let accessory = NSTitlebarAccessoryViewController()
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: Self.pillRoom, height: 22))
        pill.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(pill)
        NSLayoutConstraint.activate([
            pill.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -10),
            pill.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
        ])
        accessory.view = holder
        accessory.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(accessory)

        self.window = window
        session.attach(view)
        // The picture starts on the rectangle the first `place` is about to
        // ask for, not the whole tile: frames arrive before the host has
        // answered, and the tile is the whole capture display, which showed
        // the PC's entire desktop boxed into this window until the reply.
        setTile(openingRequest() ?? tile)
        startPollingQuality()

        // Nothing may cover the tile: the crop would stream it as though it
        // were part of the app.
        agent.setTopmost(windowID: remoteWindowID, true)
        // The resize lock is taken AFTER the first placement, not here: locking
        // records the window's current geometry as the one to enforce, and until
        // it has been placed on its tile that is the wrong rectangle.
    }

    // MARK: - NSWindowDelegate

    /// Onto a screen of another scale, or another screen: the host window's
    /// pixel size, and the window's size limits, were worked out for the
    /// last one, and the picture stayed soft until an edge was nudged.
    /// Settled, so the window takes what the host managed: twice the pixels
    /// can be more than the capture display holds, or less than an app will
    /// go to, and the picture would not be the window's shape until an edge
    /// was nudged after all.
    func windowDidChangeBackingProperties(_ notification: Notification) {
        onScreenChange?()
        requestResize(settle: !(window?.inLiveResize ?? false))
    }

    func windowDidChangeScreen(_ notification: Notification) {
        onScreenChange?()
        requestResize(settle: !(window?.inLiveResize ?? false))
    }

    func windowDidResize(_ notification: Notification) {
        // The dialogs over it keep their place on the picture as it scales.
        repositionOwned()
        applyTitleBar()
        // Resizing the macOS window resizes the real Windows window while the
        // drag is happening, not after it, at whatever rate the host keeps up
        // with — see `requestResize`.
        guard !isMatchingHostSize else { return }
        noteArranged()
        requestResize()
        // A resize that was not a drag -- tiling, Zoom, Window › Fill -- has no
        // end of a live resize to settle on, so an app that refused the size
        // kept its bars until an edge was nudged. Settled a moment after the
        // last such resize instead.
        if window?.inLiveResize == false {
            settleAfterResize?.cancel()
            let settle = DispatchWorkItem { [weak self] in
                guard let self, !self.isClosing else { return }
                self.requestResize(settle: true)
            }
            settleAfterResize = settle
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: settle)
        }
    }

    /// See `windowDidResize`.
    private var settleAfterResize: DispatchWorkItem?

    func windowDidEndLiveResize(_ notification: Notification) {
        // The resize took the release of any button the PC was holding.
        inputCapture?.releaseStrandedButtons("the window was resized")
        guard !isMatchingHostSize else { return }
        // The final size matters more than any intermediate one, and the last
        // live update may have been coalesced away — so always send one more,
        // and this time let the window settle onto whatever the host managed.
        requestResize(settle: true)
    }

    /// Push this window's size to the host, at whatever rate the host keeps up
    /// with.
    ///
    /// Sends immediately when nothing is outstanding; if the user keeps dragging
    /// while a `place` is in flight, that is remembered and one more goes out
    /// when the reply lands. The rate then self-adapts to the round trip instead
    /// of guessing an interval, and no more than one request is ever queued
    /// behind the user's hand — a queue is what would make the window lag rather
    /// than track.
    private func requestResize(settle: Bool = false) {
        if settle { wantsSettle = true }
        guard !resizeInFlight else {
            resizeAgain = true
            return
        }
        resizeInFlight = true
        resizeAgain = false
        let settling = wantsSettle
        wantsSettle = false
        syncGeometry(matchBack: settling) { [weak self] in
            guard let self else { return }
            self.resizeInFlight = false
            if self.requestAgainForStrip {
                self.requestAgainForStrip = false
                self.requestResize(settle: true)
            } else if self.resizeAgain || self.wantsSettle {
                self.requestResize()
            }
        }
    }

    /// Say everything the host has forgotten.
    ///
    /// A dropped agent connection runs `UnlockAll` on the host, which hands
    /// every managed window its resize border back, drops it out of the topmost
    /// band and puts it back where it was before the session — on the real
    /// desktop, not the virtual display this crop is taken from. So a reconnect
    /// is not just a socket coming back: without this the picture stays live
    /// while showing whatever now occupies those pixels.
    func reassertOnHost() {
        guard !isClosing else { return }
        Log.info("[window] agent reconnected; re-applying this window's placement")
        // The host has forgotten whether the app was full screen, and will not
        // say when it comes out: a full screen entered for it is the user's now.
        fullScreenForHost = false
        appIsFullScreen = false
        agent.setTopmost(windowID: remoteWindowID, true)
        placeAndLock()
    }

    /// The capture display is in another place on the PC's desktop: a monitor
    /// beside it was turned off, or came back. What this window knows of the
    /// PC's desktop goes with it. The PC still holds the application's window
    /// where it was, which is off the display now: `placeAgain` puts it back,
    /// once every window streamed knows, since each keeps clear of the others.
    ///
    /// Or it is another size, and this window's part of it, where that is
    /// smaller, what is left of it.
    func displayMoved(to moved: RemoteDisplay) {
        let dx = CGFloat(moved.x - display.x), dy = CGFloat(moved.y - display.y)
        display = moved
        tile = tile.offsetBy(dx: dx, dy: dy)
        let left = tile.intersection(AppDelegate.displayRect(moved))
        if !left.isEmpty { tile = left }
        lastPlacement = lastPlacement?.offsetBy(dx: dx, dy: dy)
        // Where it was going is not on the display any more, and its answer
        // is not listened to.
        requestedInFlight = nil
        ownedWindows.forEach { $0.displayMoved(to: moved) }
    }

    /// Put the application's window where this one has it now. Not
    /// `reassertOnHost`: the PC has forgotten nothing.
    func placeAgain() {
        guard !isClosing else { return }
        requestResize(settle: true)
    }

    /// Place the host window to match this one, then stop it being resized there.
    ///
    /// The initial placement goes through exactly the same path as a drag, so
    /// there is one rule for how big the host window is: whatever this window is.
    /// Placing the raw tile instead would size the host window to the entire
    /// display while this one is smaller, and the mismatch is drawn as bars.
    func placeAndLock() {
        lockIsDue = false
        placed()
        syncGeometry { [weak self] in
            // `isClosing`, or a `place` still in flight when the user closes the
            // window comes back afterwards and locks a window that has already
            // been released. The host claims a fresh slot, records a restore
            // obligation against the already-restored state, and strips the
            // resize border again — and nothing will ever send `lock off` for
            // that id, because this object is gone. The application is left
            // running with no resize border and no maximise box, snapped back by
            // the watcher every time it is dragged. `place` is a cross-process
            // SetWindowPos that blocks on the target's message pump, so on an
            // application still starting up the window is easy to close first.
            guard let self, !self.isClosing else { return }
            self.lockOnHost()
            if self.requestAgainForStrip {
                // The card stays one round trip more: until the host window
                // has grown by the strip, the picture is short of this window.
                self.requestAgainForStrip = false
                self.syncGeometry { [weak self] in self?.firstPlacementLanded() }
            } else {
                self.firstPlacementLanded()
            }
            self.settleOnce()
        }
        // However long the host takes: the picture is not held back forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.firstPlacementLanded()
        }
    }

    /// The PC did not take hold of its window when asked: asked again once it
    /// has placed it.
    private var lockIsDue = false

    private func lockOnHost() {
        lockIsDue = false
        agent.setResizeLock(windowID: remoteWindowID, true) { [weak self] locked in
            DispatchQueue.main.async {
                guard let self, !self.isClosing else { return }
                guard !locked else {
                    // What went before is over, unless a place is still owed.
                    if self.placementRetry == nil { self.failedPlacements = 0 }
                    return
                }
                self.lockIsDue = true
                self.placeLater()
            }
        }
    }

    /// Placements in a row the PC did not carry out, and the one to come.
    private var failedPlacements = 0
    private var placementRetry: DispatchWorkItem?
    /// Nothing is owed: the next one that fails is asked for again at once.
    private func placed() {
        failedPlacements = 0
        placementRetry?.cancel()
        placementRetry = nil
    }

    /// How long after each of them the next is asked for, and so how many
    /// there are. An app that shows its window and then loads for a while
    /// answers nothing meanwhile, and Windows takes five seconds to call it
    /// hung: until then each try holds up the PC's other answers for two.
    static var placementRetryDelays: [TimeInterval] = [1, 2, 4, 8, 15, 30]

    /// The PC did not move or hold its window, most often because the app was
    /// not answering just then: a game loading, a heavy app starting. Asked
    /// once, it stayed on the PC's own monitor, or loose on the virtual one,
    /// and what was streamed was bare desktop until somebody resized the
    /// window here. Not when the connection is what failed: coming back, it
    /// has everything placed again.
    private func placeLater() {
        guard !isClosing, agent.isConnected, placementRetry == nil,
              failedPlacements < Self.placementRetryDelays.count else { return }
        let retry = DispatchWorkItem { [weak self] in
            guard let self, !self.isClosing else { return }
            self.placementRetry = nil
            self.requestResize(settle: !(self.window?.inLiveResize ?? false))
        }
        placementRetry = retry
        Log.info("[window] the PC did not place its window; asking again")
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.placementRetryDelays[failedPlacements],
                                      execute: retry)
        failedPlacements += 1
    }

    /// Set once the first `place` has an answer, or has taken too long; see
    /// `hideStatus`.
    private var firstPlacementDone = false
    /// Whether the PC has said where its window is, or has taken too long to.
    var isPlaced: Bool { firstPlacementDone }
    /// `isPlaced` has just become true.
    var onFirstPlaced: (() -> Void)?
    /// The stream went live before that, and the card is to go when it does.
    private var hideStatusWhenPlaced = false
    /// The first reply learnt that the picture leaves the program's title bar
    /// out, too late for its request; see `syncGeometry`.
    private var requestAgainForStrip = false

    private func firstPlacementLanded() {
        guard !firstPlacementDone else { return }
        firstPlacementDone = true
        metalView?.holdsStatus = false
        if hideStatusWhenPlaced {
            hideStatusWhenPlaced = false
            metalView?.hideStatus()
        }
        if revealWhenPlaced {
            revealWhenPlaced = false
            window?.alphaValue = 1
        }
        onFirstPlaced?()
    }

    /// Shown, but not to be seen until the first placement; see `show`.
    private var revealWhenPlaced = false

    /// See `settleOnce`. Replaceable for the tests.
    static var settleDelay: TimeInterval = 1.2

    /// One more fit, a moment after the window first opens.
    ///
    /// The first placement lands while the application is still reacting to
    /// the move: carried onto the 200% capture display it gets WM_DPICHANGED,
    /// and many applications -- Electron and Chromium ones especially -- lay
    /// themselves out again a beat later, at a size or position the first
    /// reply never saw. The picture and this window then disagreed until the
    /// user nudged the window edge, which is exactly the "resize it once and it
    /// updates" chore this does for them. Same path as that nudge, and a no-op
    /// when nothing moved.
    private func settleOnce() {
        guard !didSettle else { return }
        didSettle = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay) { [weak self] in
            guard let self, !self.isClosing,
                  !(self.window?.inLiveResize ?? false) else { return }
            self.requestResize(settle: true)
        }
    }

    /// The rectangle, in capture-display pixels, the host window is asked to
    /// take for this window as it is now: its size at `pictureScale`, plus
    /// the application's own title bar when the picture leaves it out, kept
    /// inside `room` -- for one window, the display. Nil before there is a
    /// window or a size.
    private func openingRequest(within room: CGRect? = nil) -> CGRect? {
        guard let window, let screen = window.screen ?? NSScreen.main else { return nil }
        let room = room ?? self.room
        let scale = pictureScale(in: window, on: screen, room: room)
        let size = window.contentView?.bounds.size ?? .zero
        return Self.request(size: CGSize(width: (size.width * scale).rounded(),
                                         height: (size.height * scale).rounded() + hiddenStrip),
                            at: tile.origin, within: room)
    }

    /// What is still on its way once the `place` for `answered` has its reply:
    /// nothing, unless a later one went out meanwhile, which is still in
    /// flight and still to be kept clear of. Pure, for the tests.
    static func inFlight(_ current: CGRect?, answered: CGRect) -> CGRect? {
        current == answered ? nil : current
    }

    /// `size` at `origin`, moved up and left and then cut down as far as it
    /// takes to stay inside `room`. Nil if nothing is left. Pure, for the tests.
    static func request(size: CGSize, at origin: CGPoint, within room: CGRect) -> CGRect? {
        let wanted = CGSize(width: min(size.width, room.width),
                            height: min(size.height, room.height))
        let corner = CGPoint(x: max(room.minX, min(origin.x, room.maxX - wanted.width)),
                             y: max(room.minY, min(origin.y, room.maxY - wanted.height)))
        let requested = CGRect(origin: corner, size: wanted)
        return requested.width >= 1 && requested.height >= 1 ? requested : nil
    }

    /// - Parameter matchBack: whether to snap this window onto the size the host
    ///   actually achieved. Never mid-drag: the user's hand owns the window
    ///   then, and resizing it under them fights the drag.
    private func syncGeometry(matchBack: Bool = true, _ completion: (() -> Void)? = nil) {
        guard let window, let screen = window.screen ?? NSScreen.main else {
            completion?()
            return
        }
        // Ask for the size in host pixels -- see `pixelsPerPoint` -- and
        // with the application's own title bar on top when the picture leaves
        // it out, so what shows is as big as this window.
        //
        // Never more than the capture display holds. The host will happily
        // size a window past the edge of its display, and the part that hangs
        // off is simply not in the captured frame — so the crop ends up partly
        // outside the canvas and the window fills with desktop.
        //
        // Nor more than this window's room: whatever size it is asked for,
        // by a drag, by full screen or by the code, so no path takes it over
        // a neighbour. The room it was asked inside is the one its answer is
        // clipped to.
        let scale = pixelsPerPoint(on: screen)
        let room = self.room
        let asked = pictureScale(in: window, on: screen, room: room)
        guard let requested = openingRequest(within: room) else {
            completion?()
            return
        }

        requestedInFlight = requested
        let askedOn = display
        agent.place(windowID: remoteWindowID, at: requested) { [weak self] placement in
            DispatchQueue.main.async {
                guard let self else { return }
                defer { completion?() }
                self.requestedInFlight = Self.inFlight(self.requestedInFlight, answered: requested)
                // An answer about where the display was before it moved is
                // about nothing now; `displayMoved` has asked again.
                guard let placement else { return self.placeLater() }
                guard self.display == askedOn else { return }
                if self.lockIsDue, !self.isClosing {
                    self.lockOnHost()
                } else {
                    self.placed()
                }
                // After the rest, so the others work their room out from
                // where this one ended up.
                defer { self.onPlaced?() }
                let achieved = placement.frame
                // Follow what the host actually did, then clip to the canvas.
                //
                // An application can refuse to be as small as we asked — and it
                // can refuse to be small enough to FIT. A DPI-unaware application
                // on a 200% display is scaled by Windows, so LibreOffice's
                // ~1417px minimum height becomes 2834 real pixels, taller than
                // this whole display. Only the part on the display is captured,
                // so the visible rectangle is what the crop and this window must
                // both follow. Matching the unclipped size instead is what draws
                // bars: the window ends up a different shape from the picture.
                // And to this window's room on it: past that is a neighbour's,
                // and the crop would show it. For one window the two are the same.
                let visible = achieved.intersection(room)
                let hidingBefore = self.hiddenStrip
                self.adoptTitleBar(placement)
                // The program's title bar is left out by a choice kept from
                // before, learnt only now that the host has named the program:
                // this request had no room for the strip, so the picture would
                // come up short and this window would shrink to it. Ask again
                // with the strip on top instead -- the host window grows, and
                // this one keeps the size it opened at.
                let stripLearnt = self.hiddenStrip > 0 && hidingBefore == 0
                if stripLearnt, !(self.window?.inLiveResize ?? false) {
                    self.requestAgainForStrip = true
                }
                self.lastPlacement = placement
                let shown = self.picture(of: visible)
                self.applySizeLimits(placement, achieved: shown, scale: scale)
                // Zero too: a window with no sizing border has nothing at its
                // edges to keep the pointer from, and nor has one in full
                // screen, which the app reaches edge to edge.
                self.inputCapture?.edgeGuard = self.fullScreenForHost || self.appIsFullScreen ? 0
                    : self.canvasPixels(placement.resizeBorder)
                guard visible.width >= 1, visible.height >= 1 else { return }
                self.setTile(visible)
                // Never under a hand that took an edge again while the answer
                // was on its way.
                if matchBack, !stripLearnt, !(self.window?.inLiveResize ?? false) {
                    self.matchWindow(to: shown, scale: asked, room: room)
                }
                if visible != achieved {
                    Log.info("[window] host window \(Int(achieved.width))x\(Int(achieved.height))"
                             + " does not fit its room on the display; showing "
                             + "\(Int(visible.width))x\(Int(visible.height))")
                } else {
                    // Both numbers, always. This logged only what the host
                    // achieved, so a placement that missed by fifty pixels and one
                    // that landed exactly wrote indistinguishable lines — and since
                    // this window then resizes itself to match whatever came back,
                    // there was nothing anywhere to say the two ends had agreed on
                    // the wrong rectangle. `missed` is the host's own residual
                    // after it has corrected itself as far as it can, so anything
                    // above zero is the application refusing the size rather than
                    // SolStream getting it wrong.
                    let wanted = "\(Int(requested.width))x\(Int(requested.height))"
                    let got = "\(Int(achieved.width))x\(Int(achieved.height))"
                    if placement.missed > 2 {
                        Log.info("[window] asked the host for \(wanted), settled at \(got)"
                                 + " at \(Int(achieved.minX)),\(Int(achieved.minY))"
                                 + " — \(placement.missed) px out, so the application"
                                 + " is refusing that size")
                    } else {
                        Log.info("[window] host window \(got)"
                                 + " at \(Int(achieved.minX)),\(Int(achieved.minY))")
                    }
                }
            }
        }
    }

    /// Hold this window to the sizes the host application accepts.
    ///
    /// A window the application cannot resize -- no sizing border, a dialog
    /// laid out once -- is held at exactly the size it is: dragging it smaller
    /// here would only crop its controls off on the PC, which is what letting
    /// any size through used to do. A resizable one gets the application's own
    /// minimum and, when it declares one, its maximum -- less the
    /// application's own title bar when the picture leaves it out.
    ///
    /// - Parameters:
    ///   - achieved: what the picture shows of the host window.
    ///   - besideOthers: false on the way into full screen, where a window is
    ///     over the others and not beside them.
    func applySizeLimits(_ placement: AgentConnection.Placement,
                         achieved: CGRect, scale: CGFloat, besideOthers: Bool = true) {
        // The window's style and limits are left alone in full screen, as its
        // size is (see matchWindow); they are set on the way back out.
        guard let window, scale > 0, !window.styleMask.contains(.fullScreen),
              !fullScreenTransition else { return }
        let strip = hiddenStrip
        func points(_ pixels: CGSize, at scale: CGFloat) -> NSSize {
            NSSize(width: (pixels.width / scale).rounded(), height: (pixels.height / scale).rounded())
        }

        if !placement.isResizable {
            guard achieved.width >= 1, achieved.height >= 1 else { return }
            heldToRoom = false
            // As `matchWindow` sizes it, or the window is held at another size
            // than the one it is given.
            let fixed = Self.points(for: achieved.size,
                                    scale: Self.wholeScale(scale, pixels: achieved.size,
                                                           room: contentRoom(of: window)))
            guard window.contentMinSize != fixed || window.contentMaxSize != fixed
                  || window.styleMask.contains(.resizable) else { return }
            window.contentMinSize = fixed
            window.contentMaxSize = fixed
            window.styleMask.remove(.resizable)
            Log.info("[window] the host application cannot be resized; holding this window at "
                     + "\(Int(fixed.width))x\(Int(fixed.height)) points")
            return
        }

        if !window.styleMask.contains(.resizable) {
            window.styleMask.insert(.resizable)
        }
        // The host window reports its minimum itself (WM_GETMINMAXINFO). It
        // used to be inferred from "asked for less, got more", which a failed
        // placement looks like too, and latched a floor the size of the whole
        // display. At the scale `matchWindow` shows all of that on the screen
        // at: larger is the one mistake dragging cannot undo.
        let minimum = CGSize(width: placement.minimumSize.width,
                             height: max(placement.minimumSize.height - strip, 1))
        if minimum.width > 0, minimum.height > 0 {
            let lowest = points(minimum, at: Self.wholeScale(scale, pixels: minimum,
                                                             room: contentRoom(of: window)))
            if lowest != window.contentMinSize {
                window.contentMinSize = lowest
                Log.info("[window] host minimum is \(Int(minimum.width))x\(Int(minimum.height)); "
                         + "this window stops at \(Int(lowest.width))x\(Int(lowest.height)) points")
            }
        }
        var maximum = placement.maximumSize
        if maximum.height > 0 { maximum.height = max(maximum.height - strip, 1) }
        // With other windows streamed, no bigger than the room beside them,
        // so a drag stops at a neighbour's edge rather than being snapped back
        // after it. Whichever of that and the application's own maximum is
        // smaller wins. A window on its own is left as it always was.
        let free = Self.roomLimit(room: room, strip: strip,
                                  hasNeighbours: besideOthers && !neighbours().isEmpty)
        if let free {
            maximum.width = maximum.width > 0 ? min(maximum.width, free.width) : free.width
            maximum.height = maximum.height > 0 ? min(maximum.height, free.height) : free.height
        }
        if maximum.width > 0 || maximum.height > 0 {
            // Not this screen's size: an app that limits its width alone had
            // its height stopped at the screen it was on, and kept that on a
            // taller one.
            let limit = points(maximum, at: scale)
            let ceiling = NSSize(
                width: maximum.width > 0 ? max(limit.width, window.contentMinSize.width)
                    : Self.unlimited.width,
                height: maximum.height > 0 ? max(limit.height, window.contentMinSize.height)
                    : Self.unlimited.height)
            if window.contentMaxSize != ceiling {
                window.contentMaxSize = ceiling
                // Debug for the room: it moves with every neighbour's drag.
                func said(_ size: CGSize) -> String {
                    [size.width, size.height].map {
                        $0 > 0 && $0 < Self.unlimited.width ? "\(Int($0))" : "any"
                    }.joined(separator: "x")
                }
                let line = "[window] \(free == nil ? "host" : "room and host") maximum is "
                    + "\(said(maximum)); this window stops at \(said(ceiling)) points"
                if free == nil { Log.info(line) } else { Log.debug(line) }
            }
            heldToRoom = free != nil
        } else if window.contentMaxSize.width < Self.unlimited.width
                    || window.contentMaxSize.height < Self.unlimited.height {
            // The last neighbour has gone, or the application has dropped a
            // limit it had -- a sign-in window of one size that became the
            // main one: as large as AppKit allows again.
            window.contentMaxSize = Self.unlimited
            Log.info("[window] " + (heldToRoom ? "nothing beside this window"
                                    : "the host application limits its size no more")
                     + "; this one may grow to the whole display")
            heldToRoom = false
        }
    }

    /// AppKit's own "no maximum".
    private static let unlimited = NSSize(width: CGFloat(Float.greatestFiniteMagnitude),
                                          height: CGFloat(Float.greatestFiniteMagnitude))

    /// `contentMaxSize` was last set for the room beside other windows.
    private var heldToRoom = false

    /// The most picture, in host pixels, a window may show in `room`: all of
    /// it, less the application's own title bar when that is left out. Nil
    /// for a window with no neighbours, which is held to nothing but the
    /// application's own limits, as it always was. Pure, for the tests.
    static func roomLimit(room: CGRect, strip: CGFloat, hasNeighbours: Bool) -> CGSize? {
        guard hasNeighbours else { return nil }
        return CGSize(width: max(room.width, 1), height: max(room.height - strip, 1))
    }

    /// The window size for a picture of `pixels`, up to a whole point: one
    /// down, an enlarged window asked for a pixel less than the application
    /// had, and one that sizes in steps went down a whole step for it.
    static func points(for pixels: CGSize, scale: CGFloat) -> CGSize {
        CGSize(width: (pixels.width / scale - 0.01).rounded(.up),
               height: (pixels.height / scale - 0.01).rounded(.up))
    }

    /// The scale that shows all of a window which can't be made smaller in
    /// `room` points: `scale`, or the picture made smaller, both sides alike.
    /// Such a window can't be made to fit by hand, and one taller than the
    /// Mac's screen had its buttons below the edge of it. Pure, for the tests.
    static func wholeScale(_ scale: CGFloat, pixels: CGSize, room: CGSize?) -> CGFloat {
        guard let room, room.width >= 1, room.height >= 1 else { return scale }
        return max(scale, pixels.width / room.width, pixels.height / room.height)
    }

    /// The most picture, in points, the screen has room for in this window.
    private func contentRoom(of window: NSWindow) -> CGSize? {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return nil }
        return window.contentRect(forFrameRect: visible).size
    }

    /// Move this window onto its screen if it has grown past `before`: one the
    /// user hung over the edge stays there.
    private func bringOnScreen(ifGrownFrom before: CGSize) {
        guard let window, let visible = window.screen?.visibleFrame,
              window.frame.width > before.width || window.frame.height > before.height else { return }
        let origin = Self.onScreen(window.frame, visible: visible)
        guard origin != window.frame.origin else { return }
        window.setFrameOrigin(origin)
        noteOwnFrame()
    }

    /// Make this window exactly as tall and wide as the crop it is showing.
    ///
    /// The video layer scales with .resizeAspect, so any difference in shape
    /// between the crop and this window is drawn as bars down the sides or along
    /// the top. It also throws the pointer off, because the video no longer fills
    /// the view it is being measured against. Snapping to what the host achieved
    /// keeps the two in step — including when the host refuses a size, which is
    /// common: applications have minimum sizes and some resize in whole rows.
    func matchWindow(to achieved: CGRect, scale: CGFloat, room: CGRect) {
        // Not in full screen, nor on the way in or out of it: the window is the
        // display's there, and a size the host could reach -- smaller than the
        // Mac's screen -- left a small window inside a black Space.
        guard let window, scale > 0, !window.styleMask.contains(.fullScreen),
              !fullScreenTransition else { return }
        let fixed = lastPlacement?.isResizable == false
        let current = window.contentView?.bounds.size ?? .zero
        let scale = fixed ? Self.wholeScale(scale, pixels: achieved.size, room: contentRoom(of: window))
            : leastScale(scale, in: window, room: pictureRoom(in: room))
        let target = Self.points(for: achieved.size, scale: scale)
        // A point of slack: rounding between points and pixels must not start a
        // resize war between this window and the host. Not for a window that is
        // too small, in which the whole picture is scaled down by that point and
        // its text blurred: the size it gets here is not sent to the host. An
        // enlarged picture is scaled in any case, and its size in points came
        // of rounding: that point made a window filling the screen grow past
        // its edge.
        let full = (window.screen ?? NSScreen.main).map(pixelsPerPoint(on:)) ?? scale
        func fits(_ target: CGFloat, _ current: CGFloat) -> Bool {
            ((scale != full ? -1 : -0.5)...1).contains(current - target)
        }
        guard !fits(target.width, current.width) || !fits(target.height, current.height) else {
            return
        }
        noteArranged()
        isMatchingHostSize = true
        let before = window.frame.size
        let wasWhole = window.screen?.visibleFrame.insetBy(dx: -1, dy: -1).contains(window.frame) == true
        window.setContentSize(target)
        noteOwnFrame()
        // One the user hung over the edge is left there, a line taller or not.
        if fixed || wasWhole { bringOnScreen(ifGrownFrom: before) }
        keptScale = scale < full
            ? KeptScale(scale: scale, full: full, size: window.contentView?.bounds.size ?? target,
                        room: pictureRoom(in: room))
            : nil
        // Cleared on the next turn, not here: AppKit does not promise to deliver
        // windowDidResize synchronously, and a late one would be read as the user
        // dragging — which sends the size straight back to the host and can leave
        // the two of them handing it to each other.
        DispatchQueue.main.async { [weak self] in self?.isMatchingHostSize = false }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        inputCapture?.enableCapture()
        installPointerStats()
        // Give the host window focus too, so keystrokes land in the right app.
        // The click that made this window key waits for the answer: it goes
        // by another channel, and could otherwise land in the app before.
        let request = inputCapture?.focusRequested()
        agent.focus(windowID: remoteWindowID) { [weak self] in
            guard let request else { return }
            self?.inputCapture?.focusSettled(request)
        }
        keyboardChanged()
    }

    /// The stats line reports whichever window is actually taking input.
    ///
    /// The capture is held strongly, not reached through `self`: the session
    /// is stopped after the last window has been released, and through a weak
    /// `self` every normal close logged "pointer 0 sent of 0 moves" whatever
    /// the hand had done. No cycle — the capture holds this window weakly.
    private func installPointerStats() {
        guard let capture = inputCapture else { return }
        session.setPointerStats {
            (capture.mouseMovedSeen, capture.positionsSent, capture.droppedWhileResizing)
        }
    }

    /// Move to a new stream after the old one was lost, keeping the window and
    /// its place on the host as they are.
    ///
    /// Input is not carried over here. The new host session holds nothing --
    /// the old one let go of every key and button as it ended -- so
    /// `inputBecameLive`, once the new session has started, presses on it
    /// again whatever the hand is still holding.
    ///
    /// The counters restart with the session, and they are differenced with
    /// `&-` for the pill: left at the old session's totals, the first sample
    /// wraps to nearly 2^64 frames and the Int conversion traps.
    func rebind(to fresh: StreamSession) {
        guard !isClosing, let metalView else { return }
        session.detach(metalView)
        session = fresh
        fresh.attach(metalView)
        // The host may have been updated in between, and the new session's
        // answer is the one that holds.
        inputCapture?.sendsScanCodes = fresh.hostTakesScanCodes
        inputCapture?.sendsKeyCharacters = fresh.hostTakesKeyCharacters
        inputCapture?.sendsShortcutLetters = fresh.hostTakesShortcutLetters
        setTile(tile)
        lastFrameCount = 0
        lastByteCount = 0
        lastSample = Date()
        if window?.isKeyWindow == true {
            installPointerStats()
        }
        ownedWindows.forEach { $0.rebind(to: fresh) }
    }

    /// Another app is coming forward; before this window gives up the keyboard.
    func appIsLeaving() {
        inputCapture?.appIsLeaving()
        ownedWindows.forEach { $0.appIsLeaving() }
    }

    func windowDidResignKey(_ notification: Notification) {
        metalView?.dropComposition()
        inputCapture?.disableCapture()
        keyboardChanged()
    }

    /// The session under this window has started: anything the keyboard sent
    /// before it -- the window takes the keyboard as it is shown, ahead of the
    /// session -- went nowhere, so what must be in step is put in step now.
    func inputBecameLive() {
        inputCapture?.inputBecameLive()
        ownedWindows.forEach { $0.inputBecameLive() }
    }

    /// The PC let go of every key this side held, within the same session.
    func hostLetGo() {
        inputCapture?.hostLetGo()
        ownedWindows.forEach { $0.hostLetGo() }
    }

    /// Drive the host pointer to a known point in the picture, for `--test-input`.
    func sendTestPointer(normalizedX: Double, normalizedY: Double) {
        let sent = inputCapture?.sendUnitPosition(x: normalizedX, y: normalizedY) ?? false
        Log.info("[input] test pointer -> \(normalizedX), \(normalizedY)"
                 + (sent ? "" : " — REFUSED: no crop or canvas set"))
    }

    /// See `InputCapture.gameReadsMotion`.
    var gameReadsMotion: Bool { inputCapture?.gameReadsMotion ?? false }

    /// What to ask before closing the window files are being sent from.
    static func sendingAlert(verb: String, pc: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Files are still being sent to \(pc.isEmpty ? "the PC" : pc)"
        alert.informativeText = "\(verb) now and the rest won't be sent. "
            + "Files already there stay on the PC."
        alert.addButton(withTitle: "Keep Sending")
        alert.addButton(withTitle: verb)
        alert.buttons.first?.keyEquivalent = "\r"
        // Or AppKit turns away a shutdown or a logout, without asking the
        // app, for as long as this waits for an answer.
        alert.window.preventsApplicationTerminationWhenModal = false
        return alert
    }

    /// What to ask before a quit: nil with no files on their way. One coming
    /// from the PC is only kept whole, so a quit throws away what has come.
    static func quitAlert(sending: Bool, receiving: Bool, pc: String) -> NSAlert? {
        guard receiving else { return sending ? sendingAlert(verb: "Quit", pc: pc) : nil }
        let name = pc.isEmpty ? "the PC" : pc
        let alert = sendingAlert(verb: "Quit", pc: pc)
        if sending {
            alert.messageText = "Files are still on their way to and from \(name)"
            alert.informativeText = "Quit now and the rest won't arrive. "
                + "Files already sent or saved stay where they are."
            alert.buttons.first?.title = "Keep Going"
        } else {
            alert.messageText = "Files are still arriving from \(name)"
            alert.informativeText = "Quit now and the rest won't be saved. "
                + "To get them later, send them again from the PC."
            alert.buttons.first?.title = "Keep Receiving"
        }
        return alert
    }

    /// The red button and ⌃⌘W; closing from the app itself does not ask.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard isSendingHere else { return true }
        // Asked already, and waiting for the answer.
        guard sender.attachedSheet == nil else { return false }
        Self.sendingAlert(verb: "Close", pc: "").beginSheetModal(for: sender) { [weak self] answer in
            if answer == .alertSecondButtonReturn { self?.close() }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if let window {
            MainActor.assumeIsolated { _ = TokenPrompt.withdraw(over: window) }
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
        }
        rememberPlace()
        isClosing = true
        // Its dialogs go with it, before it lets go of the PC's window: they
        // are a picture of what lies over it there.
        closeOwned()
        endWayOut()
        stopSendingFiles()
        lifeTimer?.invalidate()
        lifeTimer = nil
        // RunLoop.main keeps a repeating timer until it is invalidated.
        qualityTimer?.invalidate()
        qualityTimer = nil
        // Nothing to cancel: a resize in flight completes into a closing window
        // and `isClosing` stops it doing anything.
        resizeAgain = false
        wantsSettle = false
        // ORDER MATTERS, AND THIS IS THE WHOLE RESTORE. `lock off` reaches
        // UnlockWindow on the host, which puts back the window style, the
        // topmost bit, and the placement that carries the window off the virtual
        // capture display and on to the monitor it came from -- then frees the
        // slot, which is why closing a window does not need to drop the socket.
        //
        // `topmost off` goes FIRST because the host's topmost handler claims a
        // slot before it looks at what it was asked for: sent afterwards it
        // re-claims the slot `lock off` has just freed, records a restore
        // obligation against the already-restored window, and leaks one of the
        // eight slots for the life of the connection.
        if !numberIsAnothers {
            agent.setTopmost(windowID: remoteWindowID, false)
            agent.setResizeLock(windowID: remoteWindowID, false)
        }
        if let metalView {
            session.detach(metalView)
        }
        inputCapture?.disableCapture()
        if let capture = inputCapture {
            Log.info("[input] \"\(appTitle)\": \(capture.mouseMovedSeen) moves, "
                     + "\(capture.positionsSent) positions sent, "
                     + "\(capture.positionsOutside) outside the picture, "
                     + "\(capture.withheldFromGame) withheld from a game, "
                     + "\(capture.droppedWhileResizing) dropped mid-resize")
        }

        // Deferred, and capturing the closure rather than self: onClose drops
        // this object's last strong reference, because the owner removes it from
        // its array. Calling it inline would deallocate self part-way through its
        // own delegate method, and NSWindow.delegate is a weak reference so
        // AppKit is not keeping us alive either.
        window?.delegate = nil
        let notify = onClose
        onClose = nil
        DispatchQueue.main.async { notify?() }
    }

    // MARK: - Status

    // MARK: - Files dropped on the window

    /// Send files dropped on the picture to the PC, and put them on its
    /// clipboard to paste.
    ///
    /// Pasted by the user rather than dropped on their behalf: Windows has no
    /// way to drop files on a window from outside short of simulating a drag,
    /// which most applications ignore, while nearly everything that takes a
    /// file takes a pasted one. So the note says ⌘V, which arrives as Ctrl+V.
    /// They are kept in Downloads\SolStream on the PC either way.
    func filesDropped(_ urls: [URL]) -> Bool {
        guard !Self.isSendingFiles else {
            say(Self.busySendingText, for: 4)
            return false
        }
        sendFiles(urls, cancellation: AgentConnection.UploadCancellation())
        return true
    }

    /// Files an app makes only as they are dropped: an attachment from Mail, a
    /// picture from Photos. Written to a folder of their own first, then sent
    /// as any other, and the folder deleted.
    func filesPromised(_ promises: [NSFilePromiseReceiver]) -> Bool {
        guard !Self.isSendingFiles else {
            say(Self.busySendingText, for: 4)
            return false
        }
        let cancellation = AgentConnection.UploadCancellation()
        guard let coming = PromisedFiles(promises, isStopped: { cancellation.isCancelled }) else {
            say("This Mac has no room for a copy of what was dropped.", for: 6)
            return false
        }
        Self.isSendingFiles = true
        sendingFiles = cancellation
        say(Self.fetchingText(coming.count))
        coming.receive { [weak self] files, missing in
            Self.isSendingFiles = false
            guard let self, !self.isClosing else { return coming.remove() }
            self.sendingFiles = nil
            Log.info("[transfer] \(files.count) dropped files written here, \(missing) not")
            if cancellation.isCancelled {
                coming.remove()
                self.holdNote(nil, as: .sending)
                return self.say(Self.stoppedText(received: 0), for: 6)
            }
            guard !files.isEmpty else {
                coming.remove()
                self.holdNote(nil, as: .sending)
                return self.say("The app they came from didn't hand over the "
                                + "\(missing == 1 ? "file" : "files"). Save "
                                + "\(missing == 1 ? "it" : "them") to a folder first, then drop "
                                + "\(missing == 1 ? "it" : "them") from there.", for: 8)
            }
            self.sendFiles(files, cancellation: cancellation, missing: missing,
                           whenDone: coming.remove)
        }
        return true
    }

    /// - Parameters:
    ///   - missing: how many more were dropped that never came to be files.
    ///   - whenDone: called once none of them is read any more.
    private func sendFiles(_ urls: [URL], cancellation: AgentConnection.UploadCancellation,
                           missing: Int = 0, whenDone: @escaping () -> Void = {}) {
        Self.isSendingFiles = true
        TransferHold.shared.set(true, for: "sending")
        sendingFiles = cancellation
        Self.look(at: urls, isStopped: { cancellation.isCancelled }, slow: { [weak self] in
            self?.say(Self.fetchingText(urls.count))
        }) { [weak self] files in
            guard let self, !self.isClosing else {
                AppWindow.isSendingFiles = false
                return whenDone()
            }
            if let files, !files.isEmpty {
                return self.send(files, of: urls.count, cancellation: cancellation,
                                 missing: missing, whenDone: whenDone)
            }
            Self.isSendingFiles = false
            self.sendingFiles = nil
            whenDone()
            self.say(files == nil ? Self.stoppedText(received: 0) : Self.onlyFilesText, for: 6)
            // Said why; "Getting the file…" must not come back after it.
            self.holdNote(nil, as: .sending)
        }
    }

    /// A file dropped, as it was when it was looked at.
    struct DroppedFile {
        /// The name that was dropped, whatever it stands for.
        let name: String
        let url: URL
        let size: Int64
        var isElsewhere: Bool

        /// Nil for anything but a file. Through aliases and links, to what
        /// they point at, but under the name that was dropped: an alias of a
        /// file is that file, not the little bookmark that stands for it.
        init?(_ dropped: URL) {
            guard let resolved = AppWindow.resolvingAlias(dropped),
                  let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey,
                                                                      .isAliasFileKey,
                                                                      .fileSizeKey]),
                  values.isRegularFile == true, values.isAliasFile != true else { return nil }
            url = resolved
            name = dropped.lastPathComponent
            size = Int64(values.fileSize ?? 0)
            isElsewhere = AppWindow.isElsewhere(resolved)
        }
    }

    /// Looks at one that was dropped. Replaced in the tests.
    static var lookAtFile: (URL) -> DroppedFile? = { DroppedFile($0) }

    /// The files among `urls`, told on the main queue and once; nil when it was
    /// stopped. Not looked at on the main queue: a disk that was asleep takes
    /// seconds to say what is on it, and a server that has gone a minute for
    /// each, with the streams standing still. `slow` is called when it takes
    /// long enough to say so.
    static func look(at urls: [URL], isStopped: @escaping () -> Bool, slow: @escaping () -> Void,
                     done: @escaping ([DroppedFile]?) -> Void) {
        var told = false
        func tell(_ files: [DroppedFile]?) {
            guard !told else { return }
            told = true
            done(isStopped() ? nil : files)
        }
        let look = lookAtFile
        // Not one queue for every drop: the next would wait behind one stopped
        // because its server had gone.
        DispatchQueue.global(qos: .userInitiated).async {
            var files: [DroppedFile] = []
            for url in urls {
                guard !isStopped() else { break }
                if let file = look(url) { files.append(file) }
            }
            DispatchQueue.main.async { tell(files) }
        }
        func watch(first: Bool) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                guard !told else { return }
                guard !isStopped() else { return tell(nil) }
                if first { slow() }
                watch(first: false)
            }
        }
        watch(first: true)
    }

    /// - Parameter dropped: how many were, files or not.
    private func send(_ found: [DroppedFile], of dropped: Int,
                      cancellation: AgentConnection.UploadCancellation,
                      missing: Int, whenDone: @escaping () -> Void) {
        let files = found.map(\.url)
        let names = found.map(\.name)
        let sizes = found.map(\.size)
        /// Those still to come from iCloud or the like.
        var elsewhere = Set(found.indices.filter { found[$0].isElsewhere })
        // Said when the rest have gone, not swallowed: a folder dropped with
        // files -- or a link to nothing -- is left out, and the note says so.
        let leftOut = dropped - files.count
        let total = max(sizes.reduce(0, +), 1)
        var done: Int64 = 0
        var losses = Losses()
        Log.info("[transfer] sending \(files.count) file\(files.count == 1 ? "" : "s"), "
                 + "\(total) bytes, to the host")

        func send(_ index: Int, then: @escaping (Sent) -> Void) {
            let file = files[index]
            let name = names[index]
            say(elsewhere.contains(index) ? Self.downloadingText(name)
                : Self.sendingText(files.count, name: name, percent: Int(done * 100 / total)))
            // What the PC said when it turned the file down for a reason of
            // its own -- too big, no room -- said instead of a guess.
            var reason: String?
            var crossed: Int64 = 0
            agent.upload(file, as: name, cancellation: cancellation,
                         progress: { [weak self] sent in
                DispatchQueue.main.async {
                    crossed = sent
                    elsewhere.remove(index)
                    let percent = Int((done + sent) * 100 / total)
                    self?.say(Self.sendingText(files.count, name: name,
                                               percent: percent))
                }
            }, refused: { reason = $0 }) { [weak self] path in
                DispatchQueue.main.async {
                    // Whether or not the window is still there: a window closed
                    // mid-upload must not leave every later drop refused.
                    // And not one closed meanwhile: the files still to go stay
                    // on the Mac, and nothing is put on the PC's clipboard
                    // after the stream it was for has ended.
                    guard let self, !self.isClosing else {
                        AppWindow.isSendingFiles = false
                        return whenDone()
                    }
                    func end(_ sent: Sent) {
                        losses = Losses()
                        done += sizes[index]
                        then(sent)
                    }
                    if let path { return end(.across(path)) }
                    if cancellation.isCancelled { return end(.stopped) }
                    guard Self.isLoss(reason), losses.mayGoAgain(after: crossed) else {
                        return end(.failed(reason))
                    }
                    // From the start again once the connection is back: the PC
                    // let go of the part it had when it went.
                    // What was lost had been read: it is on this Mac now.
                    elsewhere.remove(index)
                    self.say(Self.waitingToSendText(name))
                    TransferHold.shared.set(false, for: "sending")
                    self.waitForConnection(cancellation) { [weak self] back in
                        guard let self, !self.isClosing else {
                            AppWindow.isSendingFiles = false
                            return whenDone()
                        }
                        if cancellation.isCancelled { return end(.stopped) }
                        guard back else { return end(.failed(reason)) }
                        Log.info("[transfer] the connection is back; sending the file again")
                        TransferHold.shared.set(true, for: "sending")
                        send(index, then: then)
                    }
                }
            }
        }
        func ended(_ outcome: SendOutcome, onClipboard: Bool) {
            Self.isSendingFiles = false
            sendingFiles = nil
            whenDone()
            Log.info("[transfer] \(outcome.received.count) of \(files.count) files sent, on the "
                     + "host's clipboard: \(onClipboard)\(outcome.stopped ? "; stopped by the person" : "")")
            holdNote(nil, as: .sending)
            if outcome.stopped {
                return say(Self.stoppedText(received: outcome.received.count, leftOut: leftOut), for: 6)
            }
            say(Self.sentText(received: outcome.received.count, onClipboard: onClipboard,
                              failed: outcome.failed.map { (names[$0.index], $0.reason) },
                              unsent: outcome.unsent, leftOut: leftOut, missing: missing),
                for: outcome.failed.isEmpty ? 6 : 10)
        }
        Self.sendEach(files.count, isStopped: { cancellation.isCancelled }, send: send) { outcome in
            // Nothing left to stop: the files are across, and this only puts
            // them on the PC's clipboard.
            self.sendingFiles = nil
            guard outcome.canBePasted else { return ended(outcome, onClipboard: false) }
            self.agent.setClipboardFiles(outcome.received) { [weak self] sequence in
                DispatchQueue.main.async {
                    if let sequence { self?.onHostClipboardSet?(sequence) }
                    ended(outcome, onClipboard: sequence != nil)
                }
            }
        }
    }

    /// How often one file is sent again over a connection that keeps going:
    /// as long as each try gets further, and a few times where none does.
    struct Losses {
        private var furthest: Int64 = 0
        private var inVain = 0

        mutating func mayGoAgain(after crossed: Int64) -> Bool {
            inVain = crossed > furthest ? 0 : inVain + 1
            furthest = max(furthest, crossed)
            return inVain < 5
        }
    }

    /// Whether the connection was what failed, and not the file.
    private static func isLoss(_ reason: String?) -> Bool {
        reason == AgentConnection.connectionLostMidUpload
            || reason == AgentConnection.pcStoppedAnswering
    }

    /// How long files wait for a lost connection. Not for as long as it takes:
    /// they end on the PC's clipboard, over what somebody has copied there
    /// since.
    static let sendPatience: TimeInterval = 5 * 60

    /// Calls `then` once the connection is back, with true; or with false when
    /// it is not coming back, the wait has been long enough, the person
    /// stopped it, or this window has closed.
    private func waitForConnection(_ cancellation: AgentConnection.UploadCancellation,
                                   since: Date = Date(), then: @escaping (Bool) -> Void) {
        if agent.isSessionUp, !isClosing, !cancellation.isCancelled { return then(true) }
        guard agent.willReconnect, !isClosing, !cancellation.isCancelled,
              abs(Date().timeIntervalSince(since)) < Self.sendPatience else { return then(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return then(false) }
            self.waitForConnection(cancellation, since: since, then: then)
        }
    }

    /// Nothing dropped was a file.
    static let onlyFilesText = "Only files can be sent, and apps and some documents are really "
        + "folders. Control-click the folder, choose Compress, then drop the .zip."

    static func waitingToSendText(_ name: String) -> String {
        "The connection to the PC dropped. \(shortName(name)) is sent again once it's back "
            + "· ⌃⌘. stops"
    }

    /// How one file of a drop ended: its path on the PC, or why it is not there.
    enum Sent { case across(String), failed(String?), stopped }

    /// How a drop ended. `unsent` were never tried, the connection having gone.
    struct SendOutcome {
        var received: [String] = []
        var failed: [(index: Int, reason: String?)] = []
        var unsent = 0
        var stopped = false
        var lost = false
        /// Stopped, the PC's clipboard is left as it was; with the connection
        /// gone there is no reaching it.
        var canBePasted: Bool { !received.isEmpty && !stopped && !lost }
    }

    /// Send `count` files one after another. One the PC turned down, or this
    /// Mac can't read, says nothing about the next, which goes all the same;
    /// with the connection gone none would. Pure but for `send`, for the tests.
    static func sendEach(_ count: Int, isStopped: @escaping () -> Bool,
                         send: @escaping (Int, @escaping (Sent) -> Void) -> Void,
                         done: @escaping (SendOutcome) -> Void) {
        var outcome = SendOutcome()
        func next(_ index: Int) {
            guard index < count, !isStopped() else {
                outcome.stopped = isStopped()
                return done(outcome)
            }
            send(index) { sent in
                switch sent {
                case .across(let path):
                    outcome.received.append(path)
                case .stopped:
                    outcome.stopped = true
                    return done(outcome)
                case .failed(let reason):
                    outcome.failed.append((index, reason))
                    if isLoss(reason) {
                        outcome.lost = true
                        outcome.unsent = count - index - 1
                        return done(outcome)
                    }
                }
                next(index + 1)
            }
        }
        next(0)
    }

    /// What a dropped alias or link points at; the item itself for an ordinary
    /// file, or nil when a Finder Alias cannot be resolved (broken symlinks
    /// fail the regular-file check in `DroppedFile.init?`).
    static func resolvingAlias(_ url: URL) -> URL? {
        let flags = try? url.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey])
        if flags?.isAliasFile == true || flags?.isSymbolicLink == true {
            return try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting])
        }
        return url.resolvingSymlinksInPath()
    }

    /// Whether what is in the file has still to come from iCloud or the like:
    /// macOS keeps such a file as its name and size, and fetches it when read.
    static func isElsewhere(_ file: URL) -> Bool {
        var info = stat()
        return stat(file.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
    }

    static func downloadingText(_ name: String) -> String {
        "Downloading \(shortName(name)) to this Mac first… · ⌃⌘. stops"
    }

    static func fetchingText(_ count: Int) -> String {
        "Getting \(count == 1 ? "the file" : "\(count) files") to send… · ⌃⌘. stops"
    }

    /// How a drop ended: what is on the PC and where, what is not and why.
    /// - Parameters:
    ///   - unsent: how many were not tried, the connection having gone.
    ///   - leftOut: folders and links to nothing among what was dropped.
    ///   - missing: files the app they were dragged from never handed over.
    static func sentText(received: Int, onClipboard: Bool,
                         failed: [(name: String, reason: String?)] = [], unsent: Int = 0,
                         leftOut: Int = 0, missing: Int = 0) -> String {
        var said: [String] = []
        if received > 0 {
            let what = received == 1 ? "1 file" : "\(received) files"
            said.append(onClipboard ? "\(what) copied to the PC. Press ⌘V to paste."
                        : "\(what) saved in Downloads\\SolStream on the PC.")
        }
        if let first = failed.first {
            // Not only an old host: a full disk ends here too.
            let why = first.reason ?? "Check that the PC has room and SolStream there is up to date."
            said.append((failed.count == 1 ? "Couldn't send \(shortName(first.name)) to the PC. "
                         : "Couldn't send \(failed.count) files, the first \(shortName(first.name)). ")
                        + why)
        }
        if unsent > 0 {
            said.append(unsent == 1 ? "The file after it wasn't sent either."
                        : "The \(unsent) files after it weren't sent either.")
        }
        if missing > 0 {
            said.append("\(missing == 1 ? "One file" : "\(missing) files") never came from the app "
                        + "\(missing == 1 ? "it was" : "they were") dragged from.")
        }
        if leftOut > 0 {
            said.append("\(leftOut == 1 ? "One item was" : "\(leftOut) items were") left out"
                        + "\(failed.isEmpty ? "" : " too"): only files can be sent, not folders.")
        }
        return said.joined(separator: " ")
    }

    static func sendingText(_ count: Int, name: String, percent: Int) -> String {
        let what = count == 1 ? shortName(name) : "\(count) files"
        return "Sending \(what) to the PC… \(min(max(percent, 0), 100))% · ⌃⌘. stops"
    }

    /// A second drop while files are on their way: what to do about it.
    static let busySendingText =
        "Wait for the files already on their way to the PC, or press ⌃⌘. to stop them."

    /// A file's name short enough that the percent and the way to stop
    /// after it are not the part cut off: its middle goes, its start and its
    /// extension stay.
    static func shortName(_ name: String, limit: Int = 28) -> String {
        guard name.count > limit else { return name }
        return String(name.prefix(limit - 10)) + "…" + String(name.suffix(9))
    }

    /// A send stopped from the menu, where what had crossed is, and what was
    /// left out of the drop, as the other endings say.
    static func stoppedText(received: Int, leftOut: Int = 0) -> String {
        let kept = received == 0 ? " Nothing was left on the PC."
            : " \(received == 1 ? "The file" : "The \(received) files") already across "
              + "\(received == 1 ? "is" : "are") in Downloads\\SolStream on the PC."
        let skipped = leftOut == 0 ? ""
            : " \(leftOut == 1 ? "One item was" : "\(leftOut) items were") left out too: "
              + "only files can be sent, not folders."
        return "Stopped sending." + kept + skipped
    }

    var isFullScreen: Bool { window?.styleMask.contains(.fullScreen) == true }

    /// Whether this window's files are on their way, and can be stopped.
    var isSendingHere: Bool { sendingFiles.map { !$0.isCancelled } ?? false }

    /// Stop this window's files on their way to the PC: the one crossing is
    /// taken off the PC, those across stay, the rest stay on the Mac.
    func stopSendingFiles() {
        guard isSendingHere else { return }
        sendingFiles?.cancel()
        onSendingChange?()
    }

    private func showComposition(_ text: String?) {
        guard let text else {
            compositionNote.dismiss()
            return
        }
        compositionNote.text = text
        compositionNote.hold()
    }

    /// The note at the foot of the window: held while `seconds` is nil.
    /// Something for the person, shown where transfers are, for a few seconds,
    /// or held until replaced when `seconds` is nil.
    ///
    /// A note held this way stands for the caller's own news -- the input
    /// blocked -- until the next one held, or `withdrawHeld`. One told for a
    /// while shows over it, as over a transfer's progress (`holdNote`), and it
    /// comes back after: a file saved does not unblock the input.
    ///
    /// - Parameter spoken: false when the caller has VoiceOver say it itself.
    func tell(_ text: String, for seconds: TimeInterval? = 8, spoken: Bool = true) {
        if let seconds {
            flashNote(text, for: seconds, spoken: spoken)
        } else {
            noteState.hold(text, as: .told)
            showNote()
        }
    }

    /// Take back what `tell` holds: no longer true.
    func withdrawHeld() { holdNote(nil, as: .told) }

    /// Take back a note told for a while, if it is the one up: no longer true.
    func takeBack(_ text: String) {
        if noteState.withdraw(text) { showNote() }
    }

    /// Something that can wait, shown for `seconds` once no other note is up,
    /// and out of the way of any that comes: the input blocked or a PC left
    /// behind matters more, now. Its time starts again after one.
    /// - Parameter onShown: called when it is first on screen, and not before.
    func tellQuietly(_ text: String, for seconds: TimeInterval = 12,
                     onShown: @escaping () -> Void) {
        noteState.quiet = text
        quietTime = seconds
        onQuietShown = onShown
        showNote()
    }

    /// Take back a quiet note that is no longer true, shown or not.
    func withdrawQuietly(_ text: String) {
        guard noteState.quiet == text else { return }
        noteState.quiet = nil
        onQuietShown = nil
        showNote()
    }

    /// Take back a quiet note still waiting to be shown: the person went to
    /// another window, and it would show here, and count as told, to nobody.
    func withdrawWaiting() {
        guard onQuietShown != nil else { return }
        noteState.quiet = nil
        onQuietShown = nil
        showNote()
    }

    /// A quiet note has had its time, so another may be told.
    var onQuietNoteOver: (() -> Void)?

    /// One is on screen or waiting to be.
    var hasQuietNote: Bool { noteState.quiet != nil }

    private var quietTime: TimeInterval = 0
    private var onQuietShown: (() -> Void)?
    private var quietExpiry: DispatchWorkItem?

    /// Count the quiet note's time only while it is the one shown.
    private func timeQuietNote() {
        guard noteState.showsQuiet, let text = noteState.quiet else {
            quietExpiry?.cancel()
            quietExpiry = nil
            return
        }
        // Its turn came with the person gone to another window: not shown to
        // nobody and counted as told. It is offered again where they are.
        guard onQuietShown == nil || hasKeyboard else {
            noteState.quiet = nil
            onQuietShown = nil
            return
        }
        guard quietExpiry == nil else { return }
        let expiry = DispatchWorkItem { [weak self] in
            self?.noteState.quiet = nil
            self?.showNote()
            self?.onQuietNoteOver?()
        }
        quietExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + quietTime, execute: expiry)
        if let shown = onQuietShown {
            onQuietShown = nil
            if hasKeyboard { Self.speak(text, priority: .medium) }
            shown()
        }
    }

    /// A transfer's progress line, held under any note flashed over it; nil
    /// takes it away.
    func holdNote(_ text: String?, as source: TransferNoteState.Source) {
        noteState.hold(text, as: source)
        showNote()
    }

    /// A note shown for `seconds` (flashed), or held for this window's sending
    /// when `seconds` is nil -- its progress.
    private func say(_ text: String, for seconds: TimeInterval? = nil) {
        if let seconds {
            flashNote(text, for: seconds)
        } else {
            holdNote(text, as: .sending)
        }
    }

    private var noteState = TransferNoteState()
    /// The note over the picture now, for the tests.
    var shownNote: String? { noteState.shown }
    private var noteExpiry: DispatchWorkItem?

    /// A flashed note is news -- a copy ready to paste, a file refused, a
    /// send that ended -- and VoiceOver, whose focus is on a picture that
    /// says nothing, is told it too: from the window with the keyboard,
    /// its dialog's included, as the app list does, so a note in a window behind is not said over what the
    /// person is doing. A transfer's percent, held and rewritten, is not said.
    private func flashNote(_ text: String, for seconds: TimeInterval, spoken: Bool = true) {
        if spoken, hasKeyboard { Self.speak(text, priority: .medium) }
        noteState.flash(text)
        noteExpiry?.cancel()
        let expiry = DispatchWorkItem { [weak self] in
            self?.noteState.expireFlash()
            self?.showNote()
        }
        noteExpiry = expiry
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: expiry)
        showNote()
    }

    private func showNote() {
        timeQuietNote()
        // Only while the note is up: put away, it keeps the height of the
        // last words it had.
        compositionClearsNote?.isActive = noteState.shown != nil
        guard let text = noteState.shown else { return transferNote.dismiss() }
        transferNote.text = text
        transferNote.hold()
    }

    /// Keeps the input method's note above a transfer note of several lines.
    private var compositionClearsNote: NSLayoutConstraint?

    /// Lay the two notes at the foot of the picture out: `foot` low down, out
    /// of the way of the mouse note and of what the application draws along
    /// its top, and `above` over it, where the input method's candidates open
    /// (`MetalView.firstRect`).
    ///
    /// - Returns: what keeps `above` clear of a `foot` that runs to several
    ///   lines, to be active only while `foot` is up.
    static func layOutNotes(foot: NSView, above: NSView, in view: NSView) -> NSLayoutConstraint {
        if let metal = view as? MetalView {
            metal.addOverlayNote(foot)
            metal.addOverlayNote(above)
        } else {
            view.addSubview(foot)
            view.addSubview(above)
        }
        // A line above the foot, unless `foot` needs more: weaker than a
        // label's hold on its own height. As strong, it won, and squeezed
        // every note at the foot of a narrow window to the one line, with what
        // to do about it cut off.
        let lineUp = above.bottomAnchor.constraint(equalTo: view.bottomAnchor,
                                                   constant: -DS.Space.x4 - 40)
        lineUp.priority = .init(NSLayoutConstraint.Priority.defaultHigh.rawValue - 250)
        NSLayoutConstraint.activate([
            foot.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            foot.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -DS.Space.x4),
            foot.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor,
                                        constant: -2 * DS.Space.x4),
            above.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            above.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor,
                                         constant: -2 * DS.Space.x4),
            lineUp,
        ])
        return above.bottomAnchor.constraint(lessThanOrEqualTo: foot.topAnchor,
                                             constant: CaptureHint.lineHeight - 40)
    }

    /// The app was renamed on the PC: the document it has open, an unread
    /// count. The window, the Window menu and ⌘Tab's names follow it.
    func hostTitleChanged(_ title: String) {
        guard !isClosing, appTitle != title else { return }
        appTitle = title
        applyTitleBar()
    }

    /// The app's taskbar button flashed on the PC. The Dock bounces once, as
    /// a Mac app asking for attention does -- only while SolStream is in the
    /// background, which is the only time AppKit bounces anything.
    func hostAskedForAttention() {
        guard !isClosing, !NSApp.isActive else { return }
        NSApp.requestUserAttention(.informationalRequest)
    }

    /// The app gave its window, which can't be resized, another size: "Show
    /// details", the next page of a wizard, a sign-in window that became the
    /// main one. This window takes it, and the placement asked for then says
    /// what it may be from here on. Full screen, the picture alone is cut anew.
    func hostResizedItself(to size: CGSize) {
        guard !isClosing, let window, let screen = window.screen ?? NSScreen.main else { return }
        Log.info("[window] the app made its window \(Int(size.width))x\(Int(size.height)); following it")
        if !window.styleMask.contains(.fullScreen), !fullScreenTransition, !window.inLiveResize {
            // Held at the old size; see `applySizeLimits`.
            Self.liftPin(on: window)
            window.contentMinSize = NSSize(width: 1, height: 1)
            let before = window.frame.size
            let room = self.room
            let whole = CGRect(origin: tile.origin, size: size)
            matchWindow(to: picture(of: whole.intersection(room)), scale: pixelsPerPoint(on: screen),
                        room: room)
            bringOnScreen(ifGrownFrom: before)
        }
        requestResize(settle: true)
    }

    /// Where a window that grew goes to be seen whole: up and left as far as
    /// it takes, its title bar on the screen whatever its size.
    static func onScreen(_ frame: CGRect, visible: CGRect) -> CGPoint {
        CGPoint(x: max(visible.minX, min(frame.minX, visible.maxX - frame.width)),
                y: min(max(frame.minY, visible.minY), visible.maxY - frame.height))
    }

    /// What a window does when its app goes into or out of full screen on
    /// the PC: follow it in, and back out only from a full screen it went
    /// into for the app -- one the user chose stays. Mid-animation, AppKit
    /// ignores a toggle, so the wish waits for the animation to end.
    enum FullScreenFollow: Equatable { case enter, leave, stay, wait }

    static func followFullScreen(hostOn: Bool, isFullScreen: Bool, enteredForHost: Bool,
                                 transitioning: Bool = false) -> FullScreenFollow {
        if transitioning { return .wait }
        if hostOn { return isFullScreen ? .stay : .enter }
        return isFullScreen && enteredForHost ? .leave : .stay
    }

    /// The app went full screen on the PC, or came out of it: a video, a
    /// game, a presentation. This window follows, and the PC window is then
    /// sized to it as after any other resize.
    func hostFullScreenChanged(_ on: Bool) {
        guard !isClosing, let window else { return }
        let step = Self.followFullScreen(hostOn: on,
                                         isFullScreen: window.styleMask.contains(.fullScreen),
                                         enteredForHost: fullScreenForHost,
                                         transitioning: fullScreenTransition)
        let changed = appIsFullScreen != on
        if step != .wait { appIsFullScreen = on }
        switch step {
        case .enter:
            Log.info("[window] the app went full screen on the PC; following it")
            fullScreenForHost = true
            liftPinForHostFullScreen()
            liftRoomForFullScreen()
            window.toggleFullScreen(nil)
        case .leave:
            Log.info("[window] the app came out of full screen on the PC; following it")
            window.toggleFullScreen(nil)
        case .wait:
            hostFullScreenWish = on
        case .stay:
            // Full screen here already, by the person's choice: nothing moves,
            // but the app now reaches the edges, or no longer does, and its
            // window on the PC has another size.
            guard changed, window.styleMask.contains(.fullScreen) else { return }
            if on { inputCapture?.edgeGuard = 0 }
            requestResize(settle: true)
        }
    }

    /// The animation is over: act on what the PC said during it, if anything.
    private func fullScreenTransitionEnded() {
        fullScreenTransition = false
        guard let wish = hostFullScreenWish else { return }
        hostFullScreenWish = nil
        hostFullScreenChanged(wish)
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        rememberPlace()
        liftRoomForFullScreen()
        fullScreenTransition = true
        // Again here: a placement answered since the toggle pinned it again.
        liftPinForHostFullScreen()
    }

    /// A window held at one size (see `applySizeLimits`) is let grow when the
    /// app itself goes full screen on the PC. AppKit takes a window that may
    /// not grow into a Space at the size it is: a game whose windowed mode is
    /// a fixed size went full screen on the PC and was a small picture in the
    /// middle of black here, and with nothing asked of the PC its window was
    /// put back on its tile. Only for the app's own full screen: one the
    /// person chose for such a window is left as it was. The limits are set
    /// again from the placement asked for on the way out.
    private func liftPinForHostFullScreen() {
        guard fullScreenForHost, let window, Self.liftPin(on: window) else { return }
        Log.info("[window] letting a window held at one size grow to follow the app's full screen")
    }

    /// A window held to the room beside its neighbours (see `applySizeLimits`)
    /// is let past it into full screen, where it is over them: AppKit took it
    /// in no bigger than that room, a picture with black around it. Held to
    /// it again from the placement asked for on the way out.
    private func liftRoomForFullScreen() {
        guard heldToRoom, let lastPlacement, let window,
              let screen = window.screen ?? NSScreen.main else { return }
        applySizeLimits(lastPlacement, achieved: picture(of: tile),
                        scale: pixelsPerPoint(on: screen), besideOthers: false)
    }

    /// - Returns: whether the window was pinned, and is not any more.
    @discardableResult
    static func liftPin(on window: NSWindow) -> Bool {
        guard !window.styleMask.contains(.resizable), !window.styleMask.contains(.fullScreen)
        else { return false }
        window.styleMask.insert(.resizable)
        window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                       height: CGFloat.greatestFiniteMagnitude)
        return true
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        fullScreenTransition = true
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        fullScreenTransitionEnded()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        fullScreenForHost = false
        appIsFullScreen = false
        // A placement answered during the animation left no guard.
        inputCapture?.edgeGuard = canvasPixels(lastPlacement?.resizeBorder ?? 0)
        fullScreenTransitionEnded()
        // Limits and size were left alone in full screen (see matchWindow):
        // asked for afresh now the window is its own size again, so what
        // changed meanwhile -- the title bar hidden, the app's own limits --
        // is applied and the window snapped to what the host reached.
        requestResize(settle: true)
        onScreenChange?()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        fullScreenForHost = false
        appIsFullScreen = false
        // Held at its size again, if it was let grow for this.
        fullScreenTransition = false
        neighboursChanged()
        fullScreenTransitionEnded()
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        fullScreenTransitionEnded()
    }

    func setStatus(_ title: String, detail: String? = nil) {
        // A newer card is not the one a held hide was meant for.
        hideStatusWhenPlaced = false
        // No busy card up: this one starts afresh, and is said even if its
        // words are the last one's. A frame takes a card down without a word
        // to anyone (see `wayOut`), so "it was hidden" cannot be waited for.
        if metalView?.isShowingBusyStatus != true { Self.cardVoice.cleared() }
        metalView?.setStatus(title, detail: detail, busy: true)
        speakWhenSettled(title)
        // A card that stays -- "Reconnecting…, waiting for the PC to answer"
        // can last as long as the PC is gone -- offers a way back to the apps
        // after a while, and lets go of a game's mouse so it can be clicked:
        // it had no button, and the pointer could be held hidden over it. A
        // short stall never gets that far. Counted from the first busy card,
        // not the latest: a card whose words move on while it waits would
        // otherwise put the offer off for ever.
        // Not on the way to the first picture: a cold start takes longer than
        // the wait, and is not stuck.
        if wayOutOffered {
            metalView?.offerWayOut()
        } else if wayOut == nil, pictureWasLive {
            let offer = DispatchWorkItem { [weak self] in
                guard let self, !self.isClosing else { return }
                // A frame can take the card down without going through
                // `hideStatus`: then there is nothing to offer, and letting go
                // of the mouse would be in the middle of a game.
                guard self.metalView?.isShowingBusyStatus == true else {
                    self.endWayOut()
                    return
                }
                self.wayOutOffered = true
                self.metalView?.offerWayOut()
                self.inputCapture?.releasePointerUntilClick("still waiting")
            }
            wayOut = offer
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.wayOutAfter, execute: offer)
        }
    }

    /// How long a busy card stays before it offers a way out.
    static let wayOutAfter: TimeInterval = 10
    private var wayOutOffered = false
    /// The picture has been up since the window opened: a busy card after
    /// it is a stall, not the first connection.
    private var pictureWasLive = false

    /// The busy card is gone, or has become an error with its own button.
    private func endWayOut() {
        wayOut?.cancel()
        wayOut = nil
        wayOutOffered = false
    }
    private var wayOut: DispatchWorkItem?

    func setError(_ title: String, detail: String? = nil) {
        // The mouse back first: a game that had it, and a stream that has
        // ended, left the pointer hidden and frozen over a Try Again it could
        // not reach -- and the way to get it back is only said the first time.
        inputCapture?.streamEnded()
        closeOwned()
        hideStatusWhenPlaced = false
        endWayOut()
        metalView?.dropComposition()
        metalView?.setError(title, detail: detail)
        // Said whichever window is in front: a stream that has ended is not
        // news to put off. Once, though every window is given the card.
        settling?.cancel()
        settling = nil
        if let text = Self.cardVoice.ended(title, detail: detail) {
            Self.speak(text, priority: .high)
        }
    }

    // MARK: - The card, to VoiceOver

    /// What VoiceOver has been told of the card. One for every stream
    /// window: they show the same card, and it is said once.
    static var cardVoice = StreamCardVoice()

    /// Have VoiceOver say `text`.
    private static func speak(_ text: String, priority: NSAccessibilityPriorityLevel) {
        let say = { MainActor.assumeIsolated { DS.announce(text, priority: priority) } }
        if Thread.isMainThread { say() } else { DispatchQueue.main.async(execute: say) }
    }

    /// How long a busy card stays the same before it is said: a card that
    /// passes through "Connecting", "Waiting for video" and a picture in a
    /// second says nothing.
    static let cardSettles: TimeInterval = 0.8
    private var settling: DispatchWorkItem?
    private var settlingTitle: String?

    /// Say a busy card's title once it has stayed. The title only: under
    /// "Reconnecting…" the detail counts seconds, and would never settle.
    /// From the window in front, and only if the card is still up -- the
    /// first frame takes it down.
    private func speakWhenSettled(_ title: String) {
        guard Self.cardVoice.isNew(title) else { return }
        guard settling == nil || settlingTitle != title else { return }
        settling?.cancel()
        settlingTitle = title
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.settling = nil
            guard !self.isClosing, self.hasKeyboard,
                  self.metalView?.isShowingBusyStatus == true,
                  let text = Self.cardVoice.settled(title) else { return }
            Self.speak(text, priority: .medium)
        }
        settling = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cardSettles, execute: work)
    }

    /// Take the status card away -- once the host has placed the window. The
    /// first frames arrive before that, showing the application where and
    /// as big as it was on the PC, about to be moved and laid out again; the
    /// card stays over them for the fraction of a second that takes.
    func hideStatus() {
        endWayOut()
        inputCapture?.streamResumed()
        pictureWasLive = true
        settling?.cancel()
        settling = nil
        Self.cardVoice.cleared()
        guard firstPlacementDone || metalView?.isShowingError == true else {
            hideStatusWhenPlaced = true
            return
        }
        metalView?.hideStatus()
    }

    /// Name what is sitting on top of this window on the PC, or pass nil once
    /// nothing is.
    ///
    /// Worth saying out loud because the picture alone does not explain itself.
    /// The covering window is inside the captured rectangle, so it does arrive in
    /// the video — but a Windows dialog appearing inside what is supposed to be
    /// one application's window reads as SolStream having broken, and when it is
    /// system-modal it silently eats every click while the application behind it
    /// goes on looking completely normal.
    /// The window's own subtitle rather than another view in the title bar
    /// accessory: that accessory is a fixed-width holder with the quality pill
    /// pinned to its trailing edge, so a label placed beside the pill has no room
    /// and is silently clipped to nothing. AppKit sizes and truncates the
    /// subtitle itself, next to the title; `titleBar` keeps it room there.
    func setOccludedBy(_ name: String?) {
        occludedBy = name?.isEmpty == false ? name : nil
        applySubtitle()
    }

    /// The connection came back, and the PC says again what covers the window,
    /// if anything does: nothing said is nothing in front.
    func forgetOcclusion() {
        wasOccluded = false
        setOccludedBy(nil)
    }

    /// The PC says its input is blocked -- a secure screen, the screen saver,
    /// an administrator's app in front -- or no longer is. Said in the
    /// subtitle for as long as it lasts, in every window: the note at the
    /// foot fades after a few seconds, and after it clicks went nowhere with
    /// nothing to say why.
    func setInputBlocked(_ short: String?) {
        inputBlocked = short?.isEmpty == false ? short : nil
        applySubtitle()
    }

    /// Another app on the PC has the keyboard there, so what is typed here
    /// goes to it; nil once none does.
    func setKeyboardElsewhere(_ app: String?) {
        keyboardElsewhere = app?.isEmpty == false ? app : nil
        applyKeyboardElsewhere()
    }

    /// This window, or a dialog of it, took or lost the keyboard on the Mac.
    /// Taking it asks the PC for the keyboard as well, so what the PC said
    /// before is left unsaid until it has had the time to answer.
    private func keyboardChanged() {
        keyboardAskedFor?.cancel()
        let settled = DispatchWorkItem { [weak self] in
            self?.keyboardAskedFor = nil
            self?.applyKeyboardElsewhere()
            self?.sayUnnotedWarning()
        }
        keyboardAskedFor = settled
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.keyboardSettles, execute: settled)
        applyKeyboardElsewhere()
        sayUnnotedWarning()
        onKeyboardChange?()
    }

    /// Said only in the window being typed in: with the keyboard on the Mac
    /// somewhere else, what has it on the PC is nobody's trouble.
    private func applyKeyboardElsewhere() {
        guard !isClosing else { return }
        let now = Self.typingGoesTo(keyboardElsewhere, hasKeyboard: hasKeyboard,
                                    askedFor: keyboardAskedFor != nil)
        guard now != typingGoesTo else { return }
        // Not true any more, so not left up for the rest of its time.
        if let before = typingGoesTo, noteState.withdraw(Self.typingNote(before)) { showNote() }
        typingGoesTo = now
        applySubtitle()
        guard let now else { return }
        Log.info("[input] typing goes to another app on the PC")
        // Not over the reason nothing at all gets there.
        if inputBlocked == nil { tell(Self.typingNote(now)) }
    }

    static func typingGoesTo(_ app: String?, hasKeyboard: Bool, askedFor: Bool) -> String? {
        hasKeyboard && !askedFor ? app : nil
    }

    static func typingNote(_ app: String) -> String {
        "What you type goes to \(app) on the PC. Click in this window to type here again."
    }

    /// Longer than the PC takes to bring a window forward and say so.
    private static let keyboardSettles: TimeInterval = 1.5

    private var occludedBy: String?
    private var inputBlocked: String?
    /// What the PC last said, and what of it this window shows.
    private var keyboardElsewhere: String?
    private var typingGoesTo: String?
    private var keyboardAskedFor: DispatchWorkItem?

    private func applySubtitle() {
        // Not "in front" while a dialog is shown over it: what covers the
        // picture on the PC is, most likely, that dialog, there to be seen.
        warning = Self.subtitle(inputBlocked: inputBlocked, offScreen: offScreen.said,
                                         typingGoesTo: typingGoesTo,
                                         occludedBy: ownedWindows.isEmpty ? occludedBy : nil)
        applyTitleBar()
        sayUnnotedWarning()
    }

    /// The app's title on the PC, all of it: what menus and alerts call this
    /// window. The title bar may show less of it beside a warning.
    private(set) var appTitle = "" {
        didSet { metalView?.describe(appTitle) }
    }
    /// What the title bar warns of now, or empty.
    private var warning = ""

    /// Only the title bar says these; the other warnings have a note, which is
    /// read out. Not before the PC has had the time to bring the app forward
    /// for a window that has just taken the keyboard.
    private func sayUnnotedWarning() {
        let unnoted = Self.unnotedWarning(warning, inputBlocked: inputBlocked,
                                          typingGoesTo: offScreen.said == nil ? typingGoesTo : nil)
        let heard = hasKeyboard && keyboardAskedFor == nil && !isClosing
        MainActor.assumeIsolated { warningVoice.take(unnoted, heard: heard) }
    }
    private lazy var warningVoice = MainActor.assumeIsolated { WarningVoice() }

    /// `warning` as VoiceOver says it, when nothing but the title bar tells of
    /// it: the app minimised or hidden on the PC, or another in front of it.
    static func unnotedWarning(_ warning: String, inputBlocked: String?,
                               typingGoesTo: String?) -> String? {
        guard inputBlocked == nil, typingGoesTo == nil, !warning.isEmpty else { return nil }
        return warning.replacingOccurrences(of: "⚠ ", with: "")
    }

    private func applyTitleBar() {
        guard let window else { return }
        let font = NSFont.titleBarFont(ofSize: NSFont.systemFontSize)
        let shown = Self.titleBar(title: appTitle, warning: warning,
                                  room: window.frame.width - Self.titleLeft - Self.pillRoom) {
            ($0 as NSString).size(withAttributes: [.font: font]).width
        }
        if window.title != shown.title {
            window.title = shown.title
        }
        // The Window menu takes the title bar's words otherwise.
        if shown.title != appTitle {
            NSApp.changeWindowsItem(window, title: appTitle, filename: false)
        }
        if window.subtitle != shown.subtitle { window.subtitle = shown.subtitle }
        // VoiceOver reads the title bar's words otherwise, cut as they are.
        window.setAccessibilityTitle(warning.isEmpty || appTitle.isEmpty ? appTitle + warning
                                     : "\(appTitle) – \(warning)")
    }

    /// The width of the quality pill's place at the end of the title bar, and
    /// of the three buttons with the gap after them at its start.
    private static let pillRoom: CGFloat = 78
    private static let titleLeft: CGFloat = 83

    /// What the title bar shows. AppKit gives the title all the room it wants
    /// and the subtitle what is left, so behind a long title -- a web page's --
    /// a warning was cut away whole, with nothing to say it was there. The
    /// title is cut instead; and in a window too narrow for both, the warning
    /// takes its place, cut itself if it must be: AppKit would run it on under
    /// the quality pill.
    static func titleBar(title: String, warning: String, room: CGFloat,
                         width: (String) -> CGFloat) -> (title: String, subtitle: String) {
        guard !warning.isEmpty else { return (title, "") }
        let left = room - width(" – " + warning)
        if width(title) <= left { return (title, warning) }
        guard left >= leastTitle else { return (cut(warning, to: room, width: width), "") }
        return (cut(title, to: left, width: width), warning)
    }

    /// The longest start of `text` that fits in `room`, with its ellipsis.
    private static func cut(_ text: String, to room: CGFloat, width: (String) -> CGFloat) -> String {
        if width(text) <= room { return text }
        let letters = Array(text)
        var fits = 0, over = letters.count
        while over - fits > 1 {
            let middle = (fits + over) / 2
            if width(String(letters[..<middle]) + "…") <= room { fits = middle } else { over = middle }
        }
        return String(letters[..<fits]).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Less of a title than this says nothing: about five letters.
    private static let leastTitle: CGFloat = 48

    /// Kept short on purpose. AppKit centres the title and the quality pill
    /// sits in a right-hand accessory, so a long subtitle runs under the pill
    /// on a narrow window instead of being truncated clear of it. Input
    /// blocked first: it is why nothing works, where a window in front only
    /// covers part of the picture. Minimised or hidden before in front: a host
    /// from before it knew the difference names the desktop, "Program Manager",
    /// as covering a window that is not there. Typing that goes to another app
    /// before in front: most often it is the same app, and this is the worse
    /// half of it.
    static func subtitle(inputBlocked: String?, offScreen: OffScreenWatch.Reason?,
                         typingGoesTo: String? = nil, occludedBy: String?) -> String {
        if let inputBlocked, !inputBlocked.isEmpty { return "⚠ \(inputBlocked)" }
        if let offScreen { return "⚠ \(offScreen.words)" }
        if let typingGoesTo, !typingGoesTo.isEmpty { return "⚠ Typing goes to \(typingGoesTo)" }
        if let occludedBy, !occludedBy.isEmpty { return "⚠ \(occludedBy) in front" }
        return ""
    }

    /// Handler for the overlay's "Try Again" button. Only shown alongside an
    /// error, so setting this does not put a button in front of a working
    /// stream.
    var onRetry: (() -> Void)? {
        get { metalView?.onRetry }
        set { metalView?.onRetry = newValue }
    }
}

/// A short note over the picture the first time a window takes the mouse.
///
/// Gaming mode can take the mouse without a click -- the game hiding its
/// cursor, the window coming forward over it -- and a pointer that vanishes
/// the moment it touches the window, with nothing on screen to say why, reads
/// as a fault. Once per window: after that the user knows. A view of its own,
/// not the status overlay, which `MetalView.present()` hides on every frame.
final class CaptureHint: DS.Box {
    static let text = "The game has the mouse. ⌃⌥ gives it back."

    private var pendingDismiss: DispatchWorkItem?
    private let label: NSTextField

    /// - Parameter text: what it says; the same box carries the note about
    ///   files dropped on the window, with words of its own.
    init(text: String = CaptureHint.text) {
        label = DS.label(text, font: DS.caption, colour: DS.textSecondary)
        super.init(fill: DS.surface, stroke: DS.edge, radius: DS.Metric.buttonRadius)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // Onto more lines in a window too narrow for one. The notes are
        // sentences, and what to do about it is the last of them: on one line,
        // "Answer it at the PC." was the part cut off in any window under
        // some 830 points wide. Cut only past `maxLines`, which the longest
        // note stays inside in the narrowest window.
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = Self.maxLines
        label.cell?.truncatesLastVisibleLine = true
        addSubview(label)
        // One line's height unless the words need more.
        let oneLine = heightAnchor.constraint(equalToConstant: Self.lineHeight)
        oneLine.priority = .defaultLow
        NSLayoutConstraint.activate([
            oneLine,
            heightAnchor.constraint(greaterThanOrEqualToConstant: Self.lineHeight),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DS.Space.x3),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -DS.Space.x3),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: Self.padY),
        ])
        alphaValue = 0
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The box's height around one line, as it has always been.
    static let lineHeight: CGFloat = 28
    /// Above and below the words once they run to more than one line.
    private static let padY: CGFloat = 6
    /// The most lines a note runs to before it is cut.
    static let maxLines = 8
    /// What the view the note lies over keeps clear on each side of it.
    static let margin = DS.Space.x4

    deinit { NotificationCenter.default.removeObserver(self) }

    /// The words wrap at the width the view under the note leaves them, and
    /// that is the view's to change: a label knows how tall it is only for a
    /// width it has been told, and one told once stayed wrapped for a narrow
    /// window after the window was dragged wide.
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification,
                                                  object: nil)
        guard let superview else { return }
        superview.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(roomChanged),
                                               name: NSView.frameDidChangeNotification,
                                               object: superview)
        roomChanged()
    }

    @objc private func roomChanged() {
        guard let superview else { return }
        let room = superview.bounds.width - 2 * Self.margin - 2 * DS.Space.x3
        guard room > 0, label.preferredMaxLayoutWidth != room else { return }
        label.preferredMaxLayoutWidth = room
        needsLayout = true
    }

    /// A note about the picture never takes a click meant for it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    var text: String {
        get { label.stringValue }
        set { label.stringValue = newValue }
    }

    /// Show the note until told otherwise: a transfer under way.
    func hold() {
        pendingDismiss?.cancel()
        pendingDismiss = nil
        shownGeneration += 1
        isHidden = false
        fade(to: 1)
    }

    /// Show the note, and take it away again after `seconds`.
    func flash(for seconds: TimeInterval = 2.5) {
        pendingDismiss?.cancel()
        shownGeneration += 1
        isHidden = false
        fade(to: 1)
        let dismiss = DispatchWorkItem { [weak self] in self?.dismiss() }
        pendingDismiss = dismiss
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: dismiss)
    }

    func dismiss() {
        pendingDismiss?.cancel()
        pendingDismiss = nil
        guard !isHidden else { return }
        let generation = shownGeneration
        fade(to: 0) { [weak self] in
            // Unless the note was shown again during the fade -- held or
            // flashed. Asking only whether a dismissal was pending missed a
            // hold, which leaves none: the next composition's note, or a new
            // drop's "Sending…", vanished as the last one finished fading.
            guard let self, self.shownGeneration == generation else { return }
            self.isHidden = true
        }
    }

    /// Counts every time the note is shown, so a fade-out can tell whether
    /// it is still the one it was hiding.
    private(set) var shownGeneration = 0

    /// Whether to skip the fade. Replaceable so a test can see the fade run
    /// whatever the Mac running it is set to.
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func fade(to alpha: CGFloat, then completion: (() -> Void)? = nil) {
        guard !reducesMotion() else {
            alphaValue = alpha
            completion?()
            return
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            animator().alphaValue = alpha
        }, completionHandler: completion)
    }
}

/// Has VoiceOver say a warning that only the title bar shows, once it has
/// stood for a second: the PC tells of the keyboard and of what is in front one
/// after the other, and in between a window on its way out is still named.
@MainActor
final class WarningVoice {
    private let voice: DS.Announcer
    private let settles: TimeInterval

    init(settles: TimeInterval = 1, voice: DS.Announcer? = nil) {
        self.settles = settles
        self.voice = voice ?? DS.Announcer()
    }

    /// - Parameter heard: this window has the keyboard. Without it nothing is
    ///   said, nor taken as said: it is news on coming back to the window.
    func take(_ warning: String?, heard: Bool) {
        guard let warning else { return voice.reset() }
        guard heard else { return voice.hush() }
        voice.sayWhenSettled(warning, after: settles)
    }
}

/// What VoiceOver has been told of the card over the picture -- the stream
/// waiting, or ended -- so that it is said when it changes and only then.
/// The card is set on every stream window, and again while its words stay
/// the same; VoiceOver's focus is on the picture, which says nothing.
struct StreamCardVoice: Equatable {
    private(set) var said: String?

    /// The stream has ended: what to say, or nil when it has been.
    mutating func ended(_ title: String, detail: String?) -> String? {
        let text = Self.sentence(title, detail)
        guard !text.isEmpty, text != said else { return nil }
        said = text
        return text
    }

    /// Whether a busy card with this title has yet to be said.
    func isNew(_ title: String) -> Bool { !title.isEmpty && title != said }

    /// The busy card has stayed: what to say, or nil when it has been.
    mutating func settled(_ title: String) -> String? {
        guard isNew(title) else { return nil }
        said = title
        return title
    }

    /// The card went away: the same words next time are news again.
    mutating func cleared() { said = nil }

    /// The title and the detail as VoiceOver reads them, one after the other.
    static func sentence(_ title: String, _ detail: String?) -> String {
        guard let detail, !detail.isEmpty else { return title }
        guard !title.isEmpty else { return detail }
        let ends = title.last.map { ".!?\u{2026}:".contains($0) } ?? false
        return title + (ends ? " " : ". ") + detail
    }
}

/// What the note at the foot of a stream window shows: a flashed note for its
/// time, over the progress lines held beneath it -- sending, receiving, or
/// news held until replaced -- the earliest begun shown while several are;
/// and under them all the quiet one, shown only when nothing else is.
/// One note for all of them, each kept apart, so a file's report is not
/// wiped by the next file's 0% and a send's result by a receive's percent.
struct TransferNoteState: Equatable {
    enum Source: Equatable { case sending, receiving, told }

    private(set) var held: [Source] = []
    private var heldText: [Source: String] = [:]
    private(set) var flashed: String?
    var quiet: String?

    mutating func hold(_ text: String?, as source: Source) {
        guard let text else {
            held.removeAll { $0 == source }
            heldText[source] = nil
            return
        }
        if !held.contains(source) { held.append(source) }
        heldText[source] = text
    }

    mutating func flash(_ text: String) { flashed = text }
    mutating func expireFlash() { flashed = nil }
    /// Take `text` back if it is what is flashed now. True when it was.
    mutating func withdraw(_ text: String) -> Bool {
        guard flashed == text else { return false }
        flashed = nil
        return true
    }

    private var pressing: String? { flashed ?? held.first.flatMap { heldText[$0] } }
    var shown: String? { pressing ?? quiet }
    var showsQuiet: Bool { pressing == nil && quiet != nil }
}
