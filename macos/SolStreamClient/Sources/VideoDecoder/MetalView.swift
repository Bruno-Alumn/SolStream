import AppKit
import DesignSystem
import MediaSession
import Metal
import CoreVideo
import QuartzCore
import SolStreamLogging

/// A CAMetalLayer-backed view that presents decoded frames and hosts the
/// connection status overlay.
///
/// The drawable is sized to the incoming video rather than the view, so the
/// picture is drawn pixel for pixel and the layer's `resizeAspect` gravity does the
/// scaling. That keeps the picture from being cropped or stretched when the
/// window isn't exactly the stream's size. Not when it is a pixel or two off,
/// though; see `drawnSize`.
public final class MetalView: NSView {
    private let renderer: PictureRenderer
    private let commandQueue: MTLCommandQueue
    private var textureCache: CVMetalTextureCache?
    private var drawableSize: CGSize = .zero

    /// The region of the decoded frame to present, in frame pixels. Nil shows
    /// the whole frame. This is what turns one decoded stream into N
    /// independent windows: each view draws a different sub-rect of the same
    /// CVPixelBuffer, so there is still only one decode.
    public var sourceRect: CGRect? {
        didSet {
            guard oldValue != sourceRect else { return }
            drawableSize = .zero   // force the drawable to be resized
        }
    }

    private let overlay = StatusOverlay()

    // Presentation runs on the main thread but frames arrive on the media
    // queue, and nextDrawable() can block. Queueing a block per frame would
    // build an unbounded backlog and stall the UI, so only the newest frame is
    // kept — for live video a late frame is worth less than a current one.
    private let pendingLock = NSLock()
    private var pendingPixelBuffer: CVPixelBuffer?
    private var presentScheduled = false
    /// Bumped each time a card goes up, and taken with each frame: a frame
    /// handed over before the card does not take it down. Under pendingLock.
    private var statusEpoch = 0
    /// The card up is an error: the stream has ended and Try Again is the way
    /// on. A frame does not take it down -- a host still sending over a
    /// connection that has gone took "Lost the connection" down sixteen
    /// milliseconds after it went up, and when the frames then stopped there
    /// was nothing on the window at all. Main thread only.
    private var showingError = false
    private var pendingEpoch = 0
    /// Which drawables are on their way to the display. Under pendingLock;
    /// not private for the tests.
    var gate = DrawableGate()
    /// The kept frame will be tried again once the gate gives up waiting.
    /// Under pendingLock.
    private var retryScheduled = false
    /// The window is not to be seen -- minimised, on another Space, or covered
    /// -- so frames are kept, newest only, and not drawn. Under pendingLock;
    /// see `setDrawingPaused`.
    private var drawingPaused = false
    /// Paused, but drawn to a few times a second; see `setDrawingPaused`.
    private var coveredTimer: Timer?
    /// The kept frame last drawn that way.
    private var drawnCovered: CVPixelBuffer?
    /// How many were, for the tests.
    private(set) var coveredDraws = 0
    /// Five a second, which is what the PC sends for windows out of sight.
    static let coveredInterval: TimeInterval = 0.2
    /// A drawable waited for longer than this, for a window nobody sees, is a
    /// main thread held up for nothing.
    private static let patienceCovered: TimeInterval = 0.2
    /// A picture that could not be read was logged, which is done once.
    private var saidUndrawable = false
    /// When the texture cache was last flushed; see `present`.
    private var lastFlush = Date.distantPast

    /// Have what every view draws with ready before the first one: built on
    /// the main thread as a stream opened, it held the app up for a third of a
    /// second, the first time after each update.
    public static func prepare() {
        DispatchQueue.global(qos: .userInitiated).async { _ = PictureRenderer.shared }
    }

    /// How large to draw a picture in a view of `view` pixels: as it is, for
    /// the layer to scale, or the view's own size when that is all but the
    /// same. A window is whole points, two pixels each on a Retina display, so
    /// a picture 1601 pixels wide is in one of 1602: centred in it, it was half
    /// a pixel off, and every pixel of its text blended with the next. Three,
    /// for the point of slack besides in `AppWindow.matchWindow`. Not in a
    /// smaller view, which would show less of it.
    static func drawnSize(_ picture: CGSize, in view: CGSize) -> CGSize {
        let view = CGSize(width: view.width.rounded(), height: view.height.rounded())
        guard picture.width >= 1, picture.height >= 1,
              (0...3).contains(view.width - picture.width),
              (0...3).contains(view.height - picture.height) else { return picture }
        return view
    }

    /// This view's size in pixels when a picture of this size is drawn in it
    /// pixel for pixel, from the top left; nil when it is scaled to fit. What
    /// the pointer is mapped by, too.
    public func sizeDrawingUnscaled(_ picture: CGSize) -> CGSize? {
        let view = convertToBacking(bounds).size
        let drawn = Self.drawnSize(picture, in: view)
        return drawn == CGSize(width: view.width.rounded(), height: view.height.rounded()) ? drawn : nil
    }

    public override init(frame frameRect: NSRect) {
        guard let renderer = PictureRenderer.shared,
              let queue = renderer.device.makeCommandQueue() else {
            fatalError("Metal cannot draw pictures on this system; the log says why")
        }
        let device = renderer.device
        self.renderer = renderer
        commandQueue = queue

        super.init(frame: frameRect)

        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay

        if let layer = layer as? CAMetalLayer {
            layer.device = device
            layer.pixelFormat = PictureRenderer.targetFormat
            layer.framebufferOnly = true    // only drawn into, which lets it be compressed
            layer.isOpaque = true
            layer.backgroundColor = NSColor.black.cgColor
            layer.contentsGravity = .resizeAspect
            // Say what these pixels are. A CAMetalLayer with no colorspace is
            // taken to be in the display's own space and passed through without
            // conversion, which on a P3 MacBook panel means sRGB content from
            // Windows gets shown at P3 saturation — reds that glow and skin
            // tones that sunburn. Tagging it sRGB asks the compositor to
            // convert properly for whichever display the window is on.
            layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        }

        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)

        overlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            overlay.topAnchor.constraint(equalTo: topAnchor),
            overlay.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func makeBackingLayer() -> CALayer {
        CAMetalLayer()
    }

    public override var isOpaque: Bool { true }

    /// Insert a floating note below the status/error card so recovery UI is
    /// never obscured by an active toast or composition banner.
    public func addOverlayNote(_ note: NSView) {
        addSubview(note, positioned: .below, relativeTo: overlay)
    }

    /// The cursor to show over the video.
    ///
    /// Set from the host's own cursor, so hovering a text field on Windows gives
    /// an I-beam here too. Applied through a cursor rect rather than
    /// `NSCursor.set()`, because AppKit resets the cursor whenever it crosses a
    /// view boundary and a directly-set cursor is lost the first time the pointer
    /// touches the title bar.
    public var remoteCursor: NSCursor = .arrow {
        didSet {
            guard remoteCursor !== oldValue else { return }
            window?.invalidateCursorRects(for: self)
        }
    }

    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: remoteCursor)
    }

    // MARK: - Clicks

    /// Told of every button press the view is handed. AppKit hands it a left
    /// press only when the press does not start a resize or a move of the
    /// window, which is what makes it the one place that knows a click in
    /// the picture from a grab of the window's edge; and it hands it the
    /// click that brings the window forward. See
    /// `InputCapture.handleViewPress`.
    public var onMouseDown: ((NSEvent) -> Void)?

    /// A click on a stream window that is not the key one goes through to the
    /// application in it, as on a Mac tool window. Only this view: the title
    /// bar and the quality pill in it are not part of it and are unchanged,
    /// and the status card's own controls answer for themselves.
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func mouseDown(with event: NSEvent) {
        onMouseDown?(event)
        super.mouseDown(with: event)
    }

    public override func rightMouseDown(with event: NSEvent) {
        onMouseDown?(event)
        super.rightMouseDown(with: event)
    }

    public override func otherMouseDown(with event: NSEvent) {
        onMouseDown?(event)
        super.otherMouseDown(with: event)
    }

    /// Told of every scroll over the view, whether or not its window has the
    /// keyboard. See `InputCapture.handleViewScroll`.
    public var onScroll: ((NSEvent) -> Void)?

    public override func scrollWheel(with event: NSEvent) {
        onScroll?(event)
        super.scrollWheel(with: event)
    }

    // MARK: - Text from outside the keyboard

    /// Told of text inserted into the view by the system rather than typed:
    /// an emoji or symbol picked in the Character Viewer, or dictation. Set,
    /// the view takes the keyboard focus, which is what makes the system
    /// offer it those at all.
    ///
    /// Keys never come this way. InputCapture takes every key it sends to
    /// the PC before the view would see it, and this view never hands a key
    /// to the input system, so nothing typed on the keyboard can arrive here
    /// as well and be sent twice.
    public var onInsertText: ((String) -> Void)?

    /// The Edit menu's items, for the application in the picture, and whether
    /// it can take one now; see the actions below.
    public var onEditCommand: ((EditCommand) -> Void)?
    public var takesEditCommands: (() -> Bool)?

    /// The input method's word as it is being composed, nil once it is
    /// settled or dropped; see `setMarkedText`.
    public var onMarkedText: ((String?) -> Void)?
    var markedText = ""

    /// Files dragged onto the picture, to send to the PC. True if they are
    /// taken. Set, the view accepts file drags; nil, it accepts none.
    public var onDropFiles: (([URL]) -> Bool)? {
        didSet {
            if onDropFiles == nil {
                unregisterDraggedTypes()
            } else {
                registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes
                    .map(NSPasteboard.PasteboardType.init(rawValue:)))
            }
        }
    }

    /// The same for files that are made only once they are dropped, as Mail
    /// does its attachments and Photos its pictures. Told only when the drag
    /// has no files that exist already.
    public var onDropPromises: (([NSFilePromiseReceiver]) -> Bool)?

    /// The file URLs a drag carries.
    static func fileURLs(in drag: NSDraggingInfo) -> [URL] {
        drag.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                            options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// The promises of files a drag carries.
    static func filePromises(in drag: NSDraggingInfo) -> [NSFilePromiseReceiver] {
        drag.draggingPasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self],
                                            options: nil) as? [NSFilePromiseReceiver] ?? []
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if onDropFiles != nil, !Self.fileURLs(in: sender).isEmpty { return .copy }
        if onDropPromises != nil, !Self.filePromises(in: sender).isEmpty { return .copy }
        return []
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let files = Self.fileURLs(in: sender)
        if !files.isEmpty { return onDropFiles?(files) ?? false }
        let promises = Self.filePromises(in: sender)
        return promises.isEmpty ? false : onDropPromises?(promises) ?? false
    }

    public override var acceptsFirstResponder: Bool { onInsertText != nil }

    /// Commands a key would have sent through the input system. Only a key
    /// handed to the input method sends one -- one it settled a word with and
    /// then passed on, as Korean does with Return -- and that key is the PC's:
    /// `handToInputMethod` says it was not taken, and it goes on there.
    public override func doCommand(by selector: Selector) {
        passedOn = true
    }

    /// Hands a key to the input method; the tests' stand-in for one.
    lazy var offersKey: (NSEvent) -> Bool = { [weak self] in self?.inputContext?.handleEvent($0) ?? false }
    /// Set while a conversion key is with the input method: what it writes
    /// the word as instead.
    private var converted: String?
    private var isConverting = false

    /// Set while a key is with the input method, when it passes the key on.
    private var passedOn = false
    /// Set while the input method is told to forget its word.
    private var isDiscarding = false
    /// Tells it so; the tests' answers.
    lazy var forgetsMarkedText: () -> Void = { [weak self] in self?.inputContext?.discardMarkedText() }

    // MARK: - The Edit menu

    // Its items look for whoever answers these, the first responder first: in
    // a stream window that is this view, and with none of them here the whole
    // menu was grey over an application that pastes perfectly well.
    @objc public func undo(_ sender: Any?) { edit(.undo) }
    @objc public func redo(_ sender: Any?) { edit(.redo) }
    @objc public func cut(_ sender: Any?) { edit(.cut) }
    @objc public func copy(_ sender: Any?) { edit(.copy) }
    @objc public func paste(_ sender: Any?) { edit(.paste) }
    public override func selectAll(_ sender: Any?) { edit(.selectAll) }

    private func edit(_ command: EditCommand) {
        guard canEdit else { return }
        onEditCommand?(command)
    }

    /// Only while this window has the keyboard. The menu goes on to ask the
    /// main window's view when the key window has no answer, so with the
    /// quality popover or Settings in front, ⌘V there would otherwise paste
    /// into the application behind it.
    private var canEdit: Bool {
        window?.isKeyWindow == true && onEditCommand != nil && takesEditCommands?() == true
    }

    private static let editActions: Set<Selector> = [
        #selector(undo(_:)), #selector(redo(_:)), #selector(cut(_:)), #selector(copy(_:)),
        #selector(paste(_:)), #selector(selectAll(_:)),
    ]

    // MARK: - Status overlay

    /// Whether `windowPoint` is over the status card, where the Mac's own
    /// controls are rather than the PC's picture.
    public func isOverStatusCard(_ windowPoint: NSPoint) -> Bool {
        overlay.hitTest(overlay.superview?.convert(windowPoint, from: nil) ?? windowPoint) != nil
    }

    /// Update the overlay.
    public func setStatus(_ title: String, detail: String? = nil, busy: Bool = true) {
        bumpStatusEpoch()
        showingError = false
        overlay.update(title: title, detail: detail, busy: busy, isError: false)
    }

    private func bumpStatusEpoch() {
        pendingLock.lock()
        statusEpoch += 1
        pendingLock.unlock()
    }

    /// Show a terminal error, with a Retry button if a handler is provided.
    public func setError(_ title: String, detail: String? = nil) {
        bumpStatusEpoch()
        if !showingError { errorShownAt = ProcessInfo.processInfo.systemUptime }
        showingError = true
        overlay.update(title: title, detail: detail, busy: false, isError: true)
    }

    /// A busy card that has gone on too long: offer the way back to the apps
    /// beside its spinner, as an error card offers Try Again.
    public func offerWayOut() {
        overlay.offerWayOut()
    }

    public var onRetry: (() -> Void)? {
        get { overlay.onRetry }
        set { overlay.onRetry = newValue }
    }

    /// When the error card went up, on the uptime clock.
    private var errorShownAt: TimeInterval = 0
    /// How long an error card is up before Return presses its button: a
    /// Return typed into the app as the stream dropped is not an answer to a
    /// card that was not there yet.
    public static let errorKeyDelay: TimeInterval = 0.5

    /// Return was pressed: do what the error card's Try Again does, and say
    /// so -- or nothing, and false, with no error card up, none with a
    /// button, or one that has only just appeared. Never for the busy card's
    /// Back to Apps, which is not what Return in an app waiting to come back
    /// was meant for.
    public func pressErrorButton(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard showingError, !overlay.isHidden, let retry = onRetry,
              now - errorShownAt >= Self.errorKeyDelay else { return false }
        retry()
        return true
    }

    public func hideStatus() {
        showingError = false
        overlay.setHidden(true)
    }

    /// Let go of the decoder's pictures the texture cache still holds: the
    /// stream feeding this view has ended. What is on screen stays; the frame
    /// kept while drawing was paused goes, or a hidden window would hold a
    /// picture of a stream that is over until it was seen again.
    public func releasePictures() {
        pendingLock.lock()
        pendingPixelBuffer = nil
        pendingLock.unlock()
        drawnCovered = nil
        if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
    }

    /// What VoiceOver says this view is: without it, the largest part of the
    /// window was nothing at all to it. A group, so that the card's words and
    /// its Try Again are still reached inside.
    public func describe(_ title: String) {
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title.isEmpty ? "Picture from the PC" : "\(title) on the PC")
    }

    /// Whether a status or error card is up.
    public var isShowingStatus: Bool { !overlay.isHidden }
    /// A card is up and it is a busy one, not an error.
    public var isShowingBusyStatus: Bool { !overlay.isHidden && !showingError }
    public var isShowingError: Bool { !overlay.isHidden && showingError }

    // MARK: - Presentation

    /// Present a decoded frame. Safe to call from any thread.
    public func displayFrame(_ pixelBuffer: CVPixelBuffer) {
        pendingLock.lock()
        pendingPixelBuffer = pixelBuffer
        pendingEpoch = statusEpoch
        // Paused, the frame is only kept: no trip to the main thread for a
        // picture nobody can see. `setDrawingPaused(false)` draws it.
        let alreadyScheduled = presentScheduled || drawingPaused
        if !drawingPaused { presentScheduled = true }
        pendingLock.unlock()

        guard !alreadyScheduled else { return }

        DispatchQueue.main.async { [weak self] in
            self?.presentPending()
        }
    }

    /// Whether a frame is waiting to be drawn; for the tests.
    var hasPendingFrame: Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return pendingPixelBuffer != nil
    }

    /// Draw the frame waiting, if there is one. Main thread.
    private func presentPending() {
        pendingLock.lock()
        // Paused after this was scheduled: kept for the resume.
        guard !drawingPaused else {
            presentScheduled = false
            pendingLock.unlock()
            return
        }
        // The display has as many as it can take: kept until it has shown
        // one, and replaced meanwhile by anything newer. See `DrawableGate`.
        let now = CACurrentMediaTime()
        guard pendingPixelBuffer == nil || gate.isOpen(at: now) else {
            presentScheduled = false
            let retry = retryScheduled ? nil : gate.opensAt
            retryScheduled = true
            pendingLock.unlock()
            if let retry {
                DispatchQueue.main.asyncAfter(deadline: .now() + (retry - now)) { [weak self] in
                    self?.retryPending()
                }
            }
            return
        }
        let next = pendingPixelBuffer
        let epoch = pendingEpoch
        pendingPixelBuffer = nil
        presentScheduled = false
        pendingLock.unlock()

        if let next { present(next, epoch: epoch) }
    }

    /// Nothing came of a drawable the kept frame waited for, perhaps.
    private func retryPending() {
        pendingLock.lock()
        retryScheduled = false
        pendingLock.unlock()
        presentPending()
    }

    /// A drawable reached the display: draw the frame that waited for it. Any
    /// thread.
    func drawableShown(_ id: Int) {
        pendingLock.lock()
        gate.shown(id)
        let draws = pendingPixelBuffer != nil && !presentScheduled && !drawingPaused
        if draws { presentScheduled = true }
        pendingLock.unlock()
        guard draws else { return }
        DispatchQueue.main.async { [weak self] in
            self?.presentPending()
        }
    }

    /// Stop drawing while macOS says the window cannot be seen, and start
    /// again, at once, when it can. Main thread.
    ///
    /// The decoder goes on as before: every picture is decoded, so the next
    /// one is never waiting on a keyframe. Only the newest is kept meanwhile,
    /// and resuming draws it straight away -- before, the frames that came
    /// while the window was hidden were dropped in `present`, and the window
    /// came back showing whatever it last drew until the next one arrived,
    /// which with the PC sending few for a hidden window could be a while.
    /// - Parameter covered: paused only for being behind something, or on
    ///   another Space, where it can still be looked at by other means: shared
    ///   in a video call, which showed the others the picture from the moment
    ///   it was covered for as long as it was. The newest frame is drawn a few
    ///   times a second then, and kept all the same: macOS need not show what
    ///   was drawn out of sight once the window is back.
    public func setDrawingPaused(_ paused: Bool, covered: Bool = false) {
        pendingLock.lock()
        let changed = drawingPaused != paused
        drawingPaused = paused
        let hasStashed = !paused && pendingPixelBuffer != nil && !presentScheduled && !retryScheduled
        // Seen again: drawn at once, whatever was on its way before.
        if changed, !paused { gate.open() }
        pendingLock.unlock()
        if paused, covered {
            guard coveredTimer == nil else { return }
            let timer = Timer(timeInterval: Self.coveredInterval, repeats: true) { [weak self] in
                guard let self else { return $0.invalidate() }
                self.drawCovered()
            }
            timer.tolerance = Self.coveredInterval / 4
            RunLoop.main.add(timer, forMode: .common)
            coveredTimer = timer
        } else {
            stopDrawingCovered()
        }
        guard !paused, changed || hasStashed else { return }
        presentPending()
    }

    /// Whether a covered window is drawn to; see `setDrawingPaused`.
    public var isDrawingCovered: Bool { coveredTimer != nil }

    private func stopDrawingCovered() {
        coveredTimer?.invalidate()
        coveredTimer = nil
        drawnCovered = nil
        coveredRest = 0
        coveredRestsUntil = 0
    }

    /// How long covered drawing rests after a draw that kept the main thread
    /// waiting, and until when. Longer each time it does again: a graphics
    /// card is busy for a moment, a display sleeps for hours.
    private var coveredRest: TimeInterval = 0
    private var coveredRestsUntil: TimeInterval = 0

    /// The rest after a draw that took `took`, the last one having been
    /// `last`; 0 for none. Pure, for the tests.
    static func coveredRest(after took: TimeInterval, last: TimeInterval) -> TimeInterval {
        guard took > patienceCovered else { return 0 }
        return min(max(last * 2, 3), 60)
    }

    private func drawCovered() {
        pendingLock.lock()
        let next = pendingPixelBuffer
        let epoch = pendingEpoch
        pendingLock.unlock()
        guard let next, next !== drawnCovered,
              CACurrentMediaTime() >= coveredRestsUntil else { return }
        drawnCovered = next
        coveredDraws += 1
        let began = CACurrentMediaTime()
        present(next, epoch: epoch, covered: true)
        // With the display asleep, say. The picture is kept meanwhile.
        let now = CACurrentMediaTime()
        coveredRest = Self.coveredRest(after: now - began, last: coveredRest)
        coveredRestsUntil = now + coveredRest
    }

    /// Whether drawing is paused; see `setDrawingPaused`.
    public var isDrawingPaused: Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return drawingPaused
    }

    /// Whether a picture leaves the card where it is, and only `hideStatus`
    /// takes it away: the owner has a reason to wait. Main thread.
    public var holdsStatus = false

    private func present(_ pixelBuffer: CVPixelBuffer, epoch: Int, covered: Bool = false) {
        guard let metalLayer = layer as? CAMetalLayer, let textureCache else { return }
        // Nothing to see: minimised, on another Space, or covered. Keep the
        // newest frame so resuming draws it at once instead of leaving the
        // window blank or stale until the PC emits another frame.
        if !covered, let window, !window.occlusionState.contains(.visible) {
            pendingLock.lock()
            if pendingPixelBuffer == nil {
                pendingPixelBuffer = pixelBuffer
                pendingEpoch = epoch
            }
            pendingLock.unlock()
            return
        }

        // The cache keeps the surfaces of textures made from it until it is
        // flushed, which nothing did: a rebuilt decoder's pictures -- some tens
        // of megabytes at 4K -- stayed until later frames happened to age
        // them out. Once a second is plenty. A stream that ends is flushed by
        // `releasePictures`, since no frame comes to do it here.
        let now = Date()
        if now.timeIntervalSince(lastFlush) >= 1 {
            CVMetalTextureCacheFlush(textureCache, 0)
            lastFlush = now
        }

        let frameWidth = CVPixelBufferGetWidth(pixelBuffer)
        let frameHeight = CVPixelBufferGetHeight(pixelBuffer)
        guard frameWidth > 0, frameHeight > 0 else { return }

        // Clamp the crop to the frame; the host's window can extend past the
        // captured display, and there is no picture there to draw.
        let full = CGRect(x: 0, y: 0, width: frameWidth, height: frameHeight)
        let crop = (sourceRect ?? full).intersection(full).integral
        guard crop.width >= 1, crop.height >= 1 else { return }

        let size = Self.drawnSize(crop.size, in: convertToBacking(bounds).size)
        if size != drawableSize {
            drawableSize = size
            metalLayer.drawableSize = size
        }

        guard let planes = renderer.planes(of: pixelBuffer, cache: textureCache) else {
            if !saidUndrawable {
                saidUndrawable = true
                Log.error("[video] cannot draw a \(frameWidth)x\(frameHeight) picture of format "
                          + "\(CVPixelBufferGetPixelFormatType(pixelBuffer))")
            }
            return
        }
        guard let drawable = metalLayer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer(),
              renderer.draw(planes, part: crop, into: drawable.texture,
                            with: commandBuffer)
        else { return }
        // Not for a covered window: nothing drawn there need ever be shown,
        // and `drawCovered` has its own rests.
        if !covered {
            pendingLock.lock()
            let id = gate.handOver(at: CACurrentMediaTime())
            pendingLock.unlock()
            drawable.addPresentedHandler { [weak self] _ in self?.drawableShown(id) }
        }
        commandBuffer.present(drawable)
        // The decoder may write its next picture over this one the moment it is
        // released, and it has not been drawn yet -- it is when the GPU gets
        // to it. `planes` are kept until then by `draw`.
        commandBuffer.addCompletedHandler { _ in
            withExtendedLifetime(pixelBuffer) {}
        }
        commandBuffer.commit()
        // Dismiss the card only once a frame from the current epoch has been
        // committed, never on an early return above an undrawn surface.
        pendingLock.lock()
        let afterCard = epoch == statusEpoch
        pendingLock.unlock()
        if afterCard && !showingError && !holdsStatus { overlay.setHidden(true) }
    }
}

/// The "connecting / failed" card drawn over the video surface.
private final class StatusOverlay: NSView {
    private let card = DS.card()
    private let spinner = NSProgressIndicator()
    /// Shown beside the title only when something failed: the words carry the
    /// severity, the coral dot makes it findable at a glance.
    private let failedDot = DS.Dot(state: .danger)
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let retryButton = DS.Button(title: "Try Again", style: .primary, target: nil, action: nil)

    var onRetry: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        // The card always sits over video, so it holds the dark theme regardless
        // of the system appearance — a light card over someone's application
        // would be the brightest thing on screen, which is the opposite of the
        // intent.
        //
        // Said once, here, as the card's appearance, and that covers everything:
        // the card is a Solar card (`surface`, a hairline edge, radius 12) whose
        // colours resolve against the appearance it is drawn in, and so do the
        // labels, the dot, the spinner and the button inside it. Nocturne's card
        // fixed its own two colours by hand and then had to name the appearance
        // anyway, because the text inside followed the system and came out
        // near-black on the dark card in the light theme.
        card.appearance = NSAppearance(named: .darkAqua)
        addSubview(card)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.startAnimation(nil)

        titleLabel.font = DS.headline
        titleLabel.textColor = DS.text
        titleLabel.alignment = .center
        // Onto a second line in a narrow window: the PC's name is the end of it.
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 2
        titleLabel.cell?.truncatesLastVisibleLine = true

        detailLabel.font = DS.body
        detailLabel.textColor = DS.textSecondary
        detailLabel.alignment = .center
        // Sentences, and what to do is the last of them. Cut only where the
        // window has no room for them, and then with an ellipsis.
        detailLabel.maximumNumberOfLines = 0
        detailLabel.cell?.truncatesLastVisibleLine = true
        detailLabel.setContentCompressionResistancePriority(.defaultHigh - 50, for: .vertical)

        retryButton.target = self
        retryButton.action = #selector(retryTapped)
        retryButton.isHidden = true

        failedDot.isHidden = true
        let titleRow = NSStackView(views: [failedDot, titleLabel])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = DS.Space.x2

        let stack = NSStackView(views: [spinner, titleRow, detailLabel, retryButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = DS.Space.x2
        stack.setCustomSpacing(DS.Space.x3, after: spinner)
        stack.setCustomSpacing(DS.Space.x4, after: detailLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        // Never past the window's edges: it is centred, so what did not fit was
        // cut from both ends of every line. Plain numbers, set in `fitWords`,
        // and not tied to this view's own size: tied, the words pushed the
        // window wider, and the application on the PC with it.
        let mostWidth = card.widthAnchor.constraint(lessThanOrEqualToConstant: Self.widest)
        let mostHeight = card.heightAnchor.constraint(lessThanOrEqualToConstant: Self.widest)
        [mostWidth, mostHeight].forEach { $0.priority = .required - 1 }
        (self.mostWidth, self.mostHeight) = (mostWidth, mostHeight)
        let leastWidth = card.widthAnchor.constraint(greaterThanOrEqualToConstant: 280)
        leastWidth.priority = .defaultHigh
        // And no wider than its words need.
        let snug = card.widthAnchor.constraint(equalToConstant: 280)
        snug.priority = .init(100)
        padding = [
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            card.bottomAnchor.constraint(equalTo: stack.bottomAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: card.leadingAnchor),
            card.trailingAnchor.constraint(greaterThanOrEqualTo: stack.trailingAnchor),
        ]
        NSLayoutConstraint.activate(padding + [
            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.centerYAnchor.constraint(equalTo: centerYAnchor),
            mostWidth, mostHeight, leastWidth, snug,

            stack.centerXAnchor.constraint(equalTo: card.centerXAnchor),
        ])
        fitWords()
    }

    /// The card's distance from the window's edges, at the least.
    private static let margin = DS.Space.x2
    private static let widest: CGFloat = 460
    private var mostWidth: NSLayoutConstraint?
    private var mostHeight: NSLayoutConstraint?
    /// Something is under way, which the spinner shows where there is room.
    private var isBusy = false
    /// Between the card's edge and what is in it; see `fitWords`.
    private var padding: [NSLayoutConstraint] = []

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitWords()
    }

    /// The words wrap at the width this window leaves them. A small window
    /// gives up the card's padding before it gives up words.
    private func fitWords() {
        // In the lowest window the spinner, the words and the button do not
        // all go in, and the words were squeezed to a sliver of a line. The
        // title says as much as the spinner.
        let crowded = bounds.height > 0 && bounds.height < 200
            && !detailLabel.isHidden && !retryButton.isHidden
        spinner.isHidden = !isBusy || crowded
        guard bounds.width > 0 else { return }
        let small = bounds.width < 440 || bounds.height < 260
        let pad = small ? DS.Space.x3 : DS.Space.x6
        padding.forEach { $0.constant = pad }
        mostWidth?.constant = max(80, min(Self.widest, bounds.width - 2 * Self.margin))
        mostHeight?.constant = max(80, bounds.height - 2 * Self.margin)
        let room = max(80, min(380, bounds.width - 2 * Self.margin - 2 * pad))
        detailLabel.preferredMaxLayoutWidth = room
        // The dot beside the title, whether or not it is up.
        titleLabel.preferredMaxLayoutWidth = room - failedDot.intrinsicContentSize.width - DS.Space.x2
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Let clicks through to the video view except on the card itself.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let inCard = card.frame.contains(convert(point, from: superview))
        return inCard ? super.hitTest(point) : nil
    }

    func update(title: String, detail: String?, busy: Bool, isError: Bool) {
        titleLabel.stringValue = title
        failedDot.isHidden = !isError

        detailLabel.stringValue = detail ?? ""
        detailLabel.isHidden = (detail ?? "").isEmpty

        isBusy = busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }

        retryButton.title = "Try Again"
        retryButton.style = .primary
        retryButton.isHidden = !(isError && onRetry != nil)
        fitWords()

        setHidden(false)
    }

    /// The same button, as a way out rather than an answer: secondary, beside
    /// a spinner that goes on.
    func offerWayOut() {
        guard onRetry != nil, !isHidden else { return }
        retryButton.title = "Back to Apps"
        retryButton.style = .secondary
        retryButton.isHidden = false
        fitWords()
    }

    func setHidden(_ hidden: Bool) {
        guard isHidden != hidden else { return }
        isHidden = hidden
        if hidden { spinner.stopAnimation(nil) }
    }

    @objc private func retryTapped() {
        onRetry?()
    }
}

extension MetalView: NSMenuItemValidation {
    public func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action, Self.editActions.contains(action) else { return true }
        return canEdit
    }
}

/// Just enough of a text input client for the system to insert text: an
/// insertion point with nothing around it, no marked text, and every
/// insertion handed to `onInsertText`. Marked text -- dictation's words before
/// it settles on them -- is not shown, and what it settles on arrives as an
/// insertion. A replacement range cannot be honoured, since the text is
/// already in a Windows application, and is ignored.
extension MetalView: NSTextInputClient {
    /// Give a key to the Mac's input method, which answers through the
    /// methods below. True if it took the key.
    public func handToInputMethod(_ event: NSEvent) -> Bool {
        passedOn = false
        return offersKey(event) && !passedOn
    }

    /// Offer the input method a key with which it may write the word it is
    /// composing another way, ⌃K in katakana. True if it did. If not, the word
    /// is as it was and nothing was typed: a key it has no use for goes on to
    /// AppKit, which may answer with a command or with text over the word, and
    /// neither is meant.
    public func handConversion(_ event: NSEvent) -> Bool {
        guard !markedText.isEmpty else { return false }
        passedOn = false
        converted = markedText
        isConverting = true
        let taken = offersKey(event)
        isConverting = false
        guard taken, !passedOn, let converted, !converted.isEmpty else { return false }
        setMarked(converted)
        return true
    }

    /// Type what the input method is composing as it stands, with the input
    /// method told.
    public func settleComposition() {
        let text = markedText
        dropComposition()
        if !text.isEmpty { onInsertText?(text) }
    }

    /// Drop whatever the input method is composing, with the input method
    /// told: the window is losing the keyboard, and a word left half made
    /// would hold every key there when it comes back.
    public func dropComposition() {
        guard !markedText.isEmpty else { return }
        // An input method that answers by typing the word is not heard: it is
        // dropped, or typed once already by `settleComposition`.
        isDiscarding = true
        forgetsMarkedText()
        isDiscarding = false
        setMarked("")
    }

    public func insertText(_ string: Any, replacementRange: NSRange) {
        guard !isDiscarding else { return }
        guard !isConverting else { return passedOn = true }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        setMarked("")
        guard !text.isEmpty else { return }
        onInsertText?(text)
    }

    /// The input method's word before it settles on it. Nothing is typed on
    /// the PC until it does; the window shows it meanwhile (`onMarkedText`).
    public func setMarkedText(_ string: Any, selectedRange: NSRange,
                              replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if isConverting { converted = text } else { setMarked(text) }
    }

    public func unmarkText() {
        // Settling is the input method's to do, with insertText; this only
        // forgets what was being composed.
        if isConverting { converted = nil } else { setMarked("") }
    }

    private func setMarked(_ text: String) {
        guard text != markedText else { return }
        markedText = text
        onMarkedText?(text.isEmpty ? nil : text)
    }

    public func selectedRange() -> NSRange {
        NSRange(location: (markedText as NSString).length, length: 0)
    }

    public func markedRange() -> NSRange {
        markedText.isEmpty ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: 0, length: (markedText as NSString).length)
    }

    public func hasMarkedText() -> Bool { !markedText.isEmpty }

    public func attributedSubstring(forProposedRange range: NSRange,
                                    actualRange: NSRangePointer?) -> NSAttributedString? {
        nil
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    /// Where the system draws what goes beside the insertion point -- the
    /// Character Viewer's popover, dictation's microphone. The caret is in a
    /// Windows application this side cannot see, so the middle of the
    /// picture, a line high: the popover then opens over the picture rather
    /// than off the bottom of the window.
    public func firstRect(forCharacterRange range: NSRange,
                          actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        // While composing, by the note that shows the word at the foot of the
        // picture, so the input method's candidates open beside it.
        let line = markedText.isEmpty
            ? NSRect(x: bounds.midX, y: bounds.midY - 10, width: 1, height: 20)
            : NSRect(x: bounds.midX, y: bounds.minY + 64, width: 1, height: 20)
        return window.convertToScreen(convert(line, to: nil))
    }

    public func characterIndex(for point: NSPoint) -> Int { 0 }
}
