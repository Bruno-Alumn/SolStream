import AppKit
import XCTest
import InputCapture
import SolStreamLogging
@testable import SolStreamClient

/// The stats popover carries the stream's quick settings -- sound and its
/// quality, mouse mode, video quality -- and a way to the rest. Each has to be there, inside the popover's
/// edge, and do what it says when used.
final class QualityPillTests: XCTestCase {

    /// The defaults these tests write through StreamSettings and InputCapture,
    /// put back afterwards so running the tests changes nobody's settings.
    private static let touchedKeys = [
        "SolStream.volume", "SolStream.muted", "SolStream.streamsAudio",
        "SolStream.soundQuality",
        "SolStream.videoQuality", "SolStream.pointerMode", "SolStream.followsHostCursor",
    ]
    private var saved: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.solStream
        saved = [:]
        for key in Self.touchedKeys {
            if let value = defaults.object(forKey: key) { saved[key] = value }
        }
        let settings = StreamSettings.shared
        settings.volume = 0.7
        settings.isMuted = false
        settings.streamsAudio = true
        settings.soundQuality = .high
        settings.videoQuality = .automatic
        settings.pointerMode = .desktop
        settings.followsHostCursor = true
        QualityPill.commandLineOverrides = []
    }

    override func tearDown() {
        let defaults = UserDefaults.solStream
        for key in Self.touchedKeys {
            if let value = saved[key] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        QualityPill.commandLineOverrides = []
        super.tearDown()
    }

    /// Below the pill, over the stream: an edge is named by the way up the
    /// view counts, and this one counts from the bottom.
    func testThePopoverHangsBelowThePill() {
        let pill = QualityPill()
        XCTAssertEqual(pill.popoverEdge, pill.isFlipped ? .maxY : .minY)
        XCTAssertFalse(pill.isFlipped)
        XCTAssertTrue(QualityPill.animatesPopover(reducesMotion: false))
        XCTAssertFalse(QualityPill.animatesPopover(reducesMotion: true))
    }

    func testThePopoverOffersItsControlsAndFitsThem() throws {
        let detail = detail()

        XCTAssertEqual(detail.bounds.width, QualityPill.detailWidth)
        // A popover hangs from a title bar; past this it starts to cover the
        // application it describes on a laptop screen.
        XCTAssertLessThanOrEqual(detail.bounds.height, 460, "the popover has grown too tall")

        let toggles = Self.all(SolarSegments.self, in: detail)
        XCTAssertEqual(toggles.count, 1, "no mouse-mode toggle in the popover")
        XCTAssertEqual(toggles.first?.segmentCount, 2)

        let sliders = Self.all(NSSlider.self, in: detail)
        XCTAssertEqual(sliders.count, 1, "no volume slider in the popover")
        XCTAssertEqual(sliders.first?.doubleValue ?? 0, 70, accuracy: 0.01)
        XCTAssertEqual(sliders.first?.isContinuous, true, "the volume must follow the drag")

        let menus = Self.all(NSPopUpButton.self, in: detail)
        XCTAssertEqual(menus.count, 2, "the popover should have the video's and the sound's quality")
        let video = try XCTUnwrap(Self.videoMenu(in: detail), "no video quality menu in the popover")
        XCTAssertEqual(video.numberOfItems, StreamSettings.VideoQuality.allCases.count)
        XCTAssertEqual(video.titleOfSelectedItem, StreamSettings.VideoQuality.automatic.title)
        let sound = try XCTUnwrap(Self.soundMenu(in: detail), "no sound quality menu in the popover")
        XCTAssertEqual(sound.itemTitles, StreamSettings.SoundQuality.allCases.map(\.title))
        XCTAssertEqual(sound.titleOfSelectedItem, "High")
        XCTAssertTrue(sound.isEnabled)
        XCTAssertTrue(Self.words(in: detail).contains("256 kbps. Changing it restarts the picture."))
        // What the sound is doing is under its volume, not under its quality.
        let order = Self.words(in: detail)
        let playing = try XCTUnwrap(order.firstIndex(of: "Playing from the PC."))
        XCTAssertLessThan(playing, try XCTUnwrap(order.firstIndex(of: "Sound quality")))

        let mute = try XCTUnwrap(Self.muteButton(in: detail), "no mute button in the popover")
        let link = try XCTUnwrap(Self.settingsLink(in: detail), "no way to Settings in the popover")

        Self.assertInside(detail, toggles + sliders + menus + [mute, link])

        // The settings rows' controls share one column.
        let columns = ([toggles.first, sliders.first?.superview, video, sound] as [NSView?]).compactMap { $0 }
        let lefts = columns.map { $0.convert($0.bounds, to: detail).minX }
        XCTAssertEqual(Set(lefts.map { $0.rounded() }).count, 1, "the controls do not line up: \(lefts)")

        try Self.writePicture(of: detail, named: "solstream-quality-popover.png")
    }

    /// Readable over any stream: the popover's contents sit on a dark,
    /// nearly opaque backing rather than on bare glass.
    func testThePopoverHasABackingThatKeepsItsTextReadable() throws {
        let pill = QualityPill()
        let detail = pill.buildDetail()
        let colour = try XCTUnwrap(detail.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) })
        let rgb = try XCTUnwrap(colour.usingColorSpace(.sRGB))
        XCTAssertGreaterThanOrEqual(rgb.alphaComponent, 0.8)
        XCTAssertLessThan(rgb.redComponent + rgb.greenComponent + rgb.blueComponent, 0.5)
    }

    func testMovingTheVolumeSetsItAndUnmutes() throws {
        StreamSettings.shared.isMuted = true
        let detail = detail()
        let slider = try XCTUnwrap(Self.all(NSSlider.self, in: detail).first)
        let mute = try XCTUnwrap(Self.muteButton(in: detail))
        XCTAssertEqual(mute.accessibilityLabel(), "Unmute")
        try Self.writePicture(of: detail, named: "solstream-quality-popover-muted.png")

        slider.doubleValue = 35
        slider.sendAction(slider.action, to: slider.target)

        XCTAssertEqual(StreamSettings.shared.volume, 0.35, accuracy: 0.001)
        XCTAssertFalse(StreamSettings.shared.isMuted, "dragging the volume left it muted")
        XCTAssertEqual(mute.accessibilityLabel(), "Mute")
    }

    func testTheMuteButtonMutesAndNeverUnmutesIntoSilence() throws {
        StreamSettings.shared.volume = 0
        let detail = detail()
        let slider = try XCTUnwrap(Self.all(NSSlider.self, in: detail).first)
        let mute = try XCTUnwrap(Self.muteButton(in: detail))

        mute.sendAction(mute.action, to: mute.target)
        XCTAssertTrue(StreamSettings.shared.isMuted)
        XCTAssertEqual(mute.accessibilityLabel(), "Unmute")

        mute.sendAction(mute.action, to: mute.target)
        XCTAssertFalse(StreamSettings.shared.isMuted)
        XCTAssertEqual(StreamSettings.shared.volume, 0.5, "unmuted at zero volume, so still silent")
        XCTAssertEqual(slider.doubleValue, 50, accuracy: 0.01)
    }

    func testWithSoundOffTheSoundControlsStandDown() throws {
        StreamSettings.shared.streamsAudio = false
        let detail = detail(audioActive: false)
        XCTAssertEqual(Self.all(NSSlider.self, in: detail).first?.isEnabled, false)
        XCTAssertEqual(Self.muteButton(in: detail)?.isEnabled, false)
        XCTAssertTrue(Self.words(in: detail).contains("Off in Settings, so the PC sends none."),
                      "with sound off the popover still blames the PC for the silence")
        // Nothing is encoded, so there is no quality to choose and no restart
        // to promise.
        XCTAssertEqual(Self.soundMenu(in: detail)?.isEnabled, false)
        XCTAssertFalse(Self.visibleWords(in: detail).contains { $0.contains("kbps") },
                       "with sound off the popover still describes its quality")

        // --no-audio wins over Settings, and is the reason given.
        StreamSettings.shared.streamsAudio = true
        QualityPill.commandLineOverrides = [.audio]
        let flagged = self.detail(audioActive: false)
        XCTAssertEqual(Self.all(NSSlider.self, in: flagged).first?.isEnabled, false)
        XCTAssertTrue(Self.words(in: flagged).contains("Off for this run, by --no-audio."))
    }

    func testMutedIsSaidInWordsAndFollowsTheControls() throws {
        StreamSettings.shared.isMuted = true
        let detail = detail()
        // Mute is remembered across launches: the stream may be playing to a
        // Mac that was told to be quiet yesterday.
        XCTAssertTrue(Self.words(in: detail).contains("Muted on this Mac. The PC is still playing."),
                      "a muted stream reads as playing")
        XCTAssertFalse(Self.words(in: detail).contains("Audio"),
                       "the sound is named twice, once as Audio and once as Sound")

        let slider = try XCTUnwrap(Self.all(NSSlider.self, in: detail).first)
        slider.doubleValue = 40
        slider.sendAction(slider.action, to: slider.target)
        XCTAssertTrue(Self.words(in: detail).contains("Playing from the PC."))
        XCTAssertEqual(pills.last?.accessibilityValue() as? String, "60 frames per second")

        let mute = try XCTUnwrap(Self.muteButton(in: detail))
        mute.sendAction(mute.action, to: mute.target)
        XCTAssertTrue(Self.words(in: detail).contains("Muted on this Mac. The PC is still playing."))
        Self.assertInside(detail, [try XCTUnwrap(Self.settingsLink(in: detail))])
    }

    func testTheMouseToggleSwitchesTheModeAndSaysHowToGetTheMouseBack() throws {
        let detail = detail()
        let toggle = try XCTUnwrap(Self.all(SolarSegments.self, in: detail).first)
        XCTAssertEqual(toggle.selectedSegment, 0)

        var restarts: [Bool] = []
        let observer = NotificationCenter.default.addObserver(
            forName: StreamSettings.didChange, object: nil, queue: nil
        ) { note in
            restarts.append(note.userInfo?[StreamSettings.restartsStreamKey] as? Bool ?? true)
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        toggle.choose(1)
        XCTAssertEqual(InputCapture.pointerMode, .gaming)
        XCTAssertEqual(restarts, [false], "the mouse mode applies to the running stream, once")
        XCTAssertTrue(Self.words(in: detail).contains { $0.hasPrefix("Click in the window to capture the mouse") },
                      "the gaming hint is missing or still describes desktop mode")
        Self.assertInside(detail, [try XCTUnwrap(Self.settingsLink(in: detail))])
        XCTAssertLessThanOrEqual(detail.bounds.height, 460)

        toggle.choose(0)
        XCTAssertEqual(InputCapture.pointerMode, .desktop)
        XCTAssertTrue(Self.words(in: detail).contains { $0.hasPrefix("The PC's pointer goes exactly") })
    }

    func testTheTitleBarChoiceIsOnlyOfferedForOneDrawnInsideTheWindow() throws {
        let plain = detail()
        XCTAssertNil(Self.titleBarToggle(in: plain),
                     "a title bar Windows draws is outside the picture; there is nothing to hide")

        var chosen: [Bool] = []
        let detail = detail(hidesTitleBar: false) { chosen.append($0) }
        let toggle = try XCTUnwrap(Self.titleBarToggle(in: detail), "no title bar choice in the popover")
        XCTAssertEqual(toggle.selectedSegment, 0, "the title bar must show until it is hidden")
        XCTAssertEqual(toggle.toolTip?.hasPrefix("Hide leaves the app's own minimize"), true)
        Self.assertInside(detail, [toggle, try XCTUnwrap(Self.settingsLink(in: detail))])
        // One row more than the 460 the others keep to, for the apps that
        // draw their own title bar.
        XCTAssertLessThanOrEqual(detail.bounds.height, 460 + 40, "the popover has grown too tall")
        // In the same column as the other controls.
        let mouse = try XCTUnwrap(Self.all(SolarSegments.self, in: detail).first { $0 !== toggle })
        XCTAssertEqual(toggle.convert(toggle.bounds, to: detail).minX.rounded(),
                       mouse.convert(mouse.bounds, to: detail).minX.rounded())
        try Self.writePicture(of: detail, named: "solstream-quality-popover-title-bar.png")

        toggle.choose(1)
        toggle.choose(1)
        toggle.choose(0)
        XCTAssertEqual(chosen, [true, false], "each change once, and only changes")

        let hidden = self.detail(hidesTitleBar: true) { _ in }
        XCTAssertEqual(try XCTUnwrap(Self.titleBarToggle(in: hidden)).selectedSegment, 1)
    }

    func testTheGamingHintPromisesTheMenusOnlyOnceTheHostReportsItsCursor() throws {
        StreamSettings.shared.pointerMode = .gaming
        let detail = detail()
        let pill = try XCTUnwrap(pills.last)
        // A host that has not said "hidden" and then shown a cursor -- one
        // older than the report -- keeps the mouse captured through a pause
        // menu, so the menus are not promised.
        XCTAssertTrue(Self.words(in: detail).contains { $0.hasPrefix("Click in the window") })
        XCTAssertFalse(Self.words(in: detail).contains { $0.contains("menus") })

        pill.stats.hostReportsCursor = true
        let following = Self.words(in: detail).first { $0.contains("gives it back in its menus") }
        XCTAssertNotNil(following, "the hint did not follow what the host has shown it can do")
        Self.assertInside(detail, [try XCTUnwrap(Self.settingsLink(in: detail))])
        try Self.writePicture(of: detail, named: "solstream-quality-popover-gaming.png")

        // Turned off in Settings, it is clicks and ⌃⌥ again, whatever the host can do.
        StreamSettings.shared.followsHostCursor = false
        let unchanged = pill.stats
        pill.stats = unchanged  // the next once-a-second sample
        XCTAssertTrue(Self.words(in: detail).contains { $0.hasPrefix("Click in the window") })
    }

    func testAnOpenPopoverKeepsItsFiguresCurrent() throws {
        let detail = detail()
        let pill = try XCTUnwrap(pills.last)
        XCTAssertTrue(Self.words(in: detail).contains("18 Mbps"))

        // As after choosing High: the stream restarts under the open popover.
        var stats = pill.stats
        stats.fps = 30
        stats.bitrateMbps = 34.6
        stats.latencyMs = 14
        stats.audioActive = false
        pill.stats = stats

        let words = Self.words(in: detail)
        XCTAssertTrue(words.contains("35 Mbps"), "the bandwidth is still the one it opened with: \(words)")
        XCTAssertTrue(words.contains("30"))
        XCTAssertTrue(words.contains("14 ms"))
        XCTAssertTrue(words.contains("Nothing playing on the PC right now."))
    }

    func testABitrateFromTheCommandLineHoldsTheQualityMenu() throws {
        QualityPill.commandLineOverrides = [.bitrate]
        let detail = detail()
        let menu = try XCTUnwrap(Self.videoMenu(in: detail))
        XCTAssertFalse(menu.isEnabled, "a choice that --bitrate overrides is still offered")
        XCTAssertTrue(Self.words(in: detail).contains("Set by --bitrate for this run."))
        XCTAssertEqual(Self.soundMenu(in: detail)?.isEnabled, true, "--bitrate held the sound's too")

        QualityPill.commandLineOverrides = [.soundQuality]
        let pinned = self.detail()
        XCTAssertEqual(Self.soundMenu(in: pinned)?.isEnabled, false,
                       "a choice that --sound-quality overrides is still offered")
        XCTAssertTrue(Self.words(in: pinned).contains("Set by --sound-quality for this run."))
        XCTAssertEqual(Self.videoMenu(in: pinned)?.isEnabled, true)
    }

    func testChoosingASoundQualityStoresItOnceAndSaysWhatItCosts() throws {
        let detail = detail()
        let menu = try XCTUnwrap(Self.soundMenu(in: detail))

        var restarts: [Bool] = []
        let observer = NotificationCenter.default.addObserver(
            forName: StreamSettings.didChange, object: nil, queue: nil
        ) { note in
            restarts.append(note.userInfo?[StreamSettings.restartsStreamKey] as? Bool ?? false)
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        menu.selectItem(withTitle: StreamSettings.SoundQuality.dataSaver.title)
        menu.sendAction(menu.action, to: menu.target)
        XCTAssertEqual(StreamSettings.shared.soundQuality, .dataSaver)
        XCTAssertEqual(restarts, [true], "a new sound quality must ask for the stream to restart")
        XCTAssertTrue(Self.words(in: detail).contains("64 kbps. Changing it restarts the picture."),
                      "the note still describes the old quality")
        Self.assertInside(detail, [try XCTUnwrap(Self.settingsLink(in: detail))])

        menu.sendAction(menu.action, to: menu.target)
        XCTAssertEqual(restarts, [true], "choosing the same quality again restarted the stream")
        try Self.writePicture(of: detail, named: "solstream-quality-popover-sound.png")
    }

    /// A host that predates the choice sends PCM whatever it is asked. The
    /// popover says so, rather than claim a quality that is not being used.
    func testAHostThatIgnoresTheSoundQualityIsSaidToHave() throws {
        let detail = detail()
        let pill = try XCTUnwrap(pills.last)
        var stats = pill.stats
        stats.hostIgnoresSoundQuality = true
        pill.stats = stats
        XCTAssertTrue(Self.words(in: detail).contains(
            "SolStream on the PC predates this, so it sends uncompressed sound."))
        Self.assertInside(detail, [try XCTUnwrap(Self.settingsLink(in: detail))])
        XCTAssertLessThanOrEqual(detail.bounds.height, 460)
    }

    /// A host on Windows 10 sends all its sound whatever Settings asks for.
    /// The popover says so, rather than leave Settings' "only the streamed
    /// apps" standing.
    func testAHostThatSendsTheWholePCsSoundIsSaidToHave() throws {
        let detail = detail()
        let pill = try XCTUnwrap(pills.last)
        var stats = pill.stats
        stats.hostSendsWholePC = true
        pill.stats = stats
        XCTAssertTrue(Self.words(in: detail).contains(
            "Playing from the PC. This version of Windows sends all the PC's sound."))
        Self.assertInside(detail, [try XCTUnwrap(Self.settingsLink(in: detail))])
        XCTAssertLessThanOrEqual(detail.bounds.height, 460)
        stats.audioActive = false
        pill.stats = stats
        XCTAssertTrue(Self.words(in: detail).contains(
            "Nothing playing on the PC right now. This version of Windows sends all the PC's sound."))
        Self.assertInside(detail, [try XCTUnwrap(Self.settingsLink(in: detail))])
        XCTAssertLessThanOrEqual(detail.bounds.height, 460)
    }

    func testChoosingAQualityStoresItOnceAndSaysWhatItMeans() throws {
        let detail = detail()
        let menu = try XCTUnwrap(Self.videoMenu(in: detail))

        var restarts: [Bool] = []
        let observer = NotificationCenter.default.addObserver(
            forName: StreamSettings.didChange, object: nil, queue: nil
        ) { note in
            restarts.append(note.userInfo?[StreamSettings.restartsStreamKey] as? Bool ?? false)
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        menu.selectItem(withTitle: StreamSettings.VideoQuality.high.title)
        menu.sendAction(menu.action, to: menu.target)
        XCTAssertEqual(StreamSettings.shared.videoQuality, .high)
        XCTAssertEqual(restarts, [true], "a new quality must ask for the stream to restart")

        let notes = Self.all(NSTextField.self, in: detail).map(\.stringValue)
        XCTAssertTrue(notes.contains { $0.hasPrefix(StreamSettings.VideoQuality.high.detail) },
                      "the note under the menu still describes the old quality")

        // Choosing it again is not a change, and must not blink the picture.
        menu.sendAction(menu.action, to: menu.target)
        XCTAssertEqual(restarts, [true])
    }

    func testTheSettingsLinkAsksForTheSettingsWindow() throws {
        let detail = detail()
        let link = try XCTUnwrap(Self.settingsLink(in: detail))
        let asked = expectation(forNotification: StreamSettings.openSettingsRequest, object: nil)
        link.sendAction(link.action, to: link.target)
        wait(for: [asked], timeout: 1)
    }

    // MARK: - Helpers

    /// The pills behind each test's popovers. The controls' target is the
    /// pill and AppKit holds targets weakly, so something else has to.
    private var pills: [QualityPill] = []

    private func detail(audioActive: Bool = true, hidesTitleBar: Bool? = nil,
                        onTitleBarChosen: ((Bool) -> Void)? = nil) -> NSView {
        let pill = QualityPill()
        pill.hidesTitleBar = hidesTitleBar
        pill.onTitleBarChosen = onTitleBarChosen
        var stats = QualityPill.Stats()
        stats.fps = 60
        stats.latencyMs = 9
        stats.bitrateMbps = 18
        stats.droppedFrames = 3
        stats.totalFrames = 48_210
        stats.audioActive = audioActive
        stats.hostDisplay = "DISPLAY7 · 2560×1440"
        pill.stats = stats
        pills.append(pill)
        let detail = pill.buildDetail()
        detail.appearance = NSAppearance(named: .darkAqua)
        return detail
    }

    private static func muteButton(in view: NSView) -> NSButton? {
        all(NSButton.self, in: view).first {
            !($0 is NSPopUpButton) && ["Mute", "Unmute"].contains($0.accessibilityLabel() ?? "")
        }
    }

    private static func videoMenu(in view: NSView) -> NSPopUpButton? {
        all(NSPopUpButton.self, in: view).first { $0.accessibilityLabel() == "Video quality" }
    }

    private static func soundMenu(in view: NSView) -> NSPopUpButton? {
        all(NSPopUpButton.self, in: view).first { $0.accessibilityLabel() == "Sound quality" }
    }

    private static func titleBarToggle(in view: NSView) -> SolarSegments? {
        all(SolarSegments.self, in: view).first { $0.accessibilityLabel() == "Title bar" }
    }

    private static func settingsLink(in view: NSView) -> NSButton? {
        all(NSButton.self, in: view).first { $0.title == "All settings" }
    }

    private static func words(in view: NSView) -> [String] {
        all(NSTextField.self, in: view).map(\.stringValue)
    }

    /// The words someone looking at the popover can actually see.
    private static func visibleWords(in view: NSView) -> [String] {
        all(NSTextField.self, in: view).filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
    }

    /// Each of `controls` has a size and lies wholly inside the popover.
    private static func assertInside(_ detail: NSView, _ controls: [NSView],
                                     file: StaticString = #filePath, line: UInt = #line) {
        detail.layoutSubtreeIfNeeded()
        for control in controls {
            let frame = control.convert(control.bounds, to: detail)
            XCTAssertFalse(frame.isEmpty, "\(type(of: control)) has no size", file: file, line: line)
            XCTAssertTrue(detail.bounds.contains(frame),
                          "\(type(of: control)) is cut off by the popover's edge", file: file, line: line)
        }
    }

    /// A picture to look at, for whoever changes this layout next, on the dark
    /// ground the real popover has.
    private static func writePicture(of detail: NSView, named name: String) throws {
        let backdrop = NSView(frame: detail.bounds)
        backdrop.appearance = NSAppearance(named: .darkAqua)
        backdrop.wantsLayer = true
        backdrop.layer?.backgroundColor = NSColor(white: 0.16, alpha: 1).cgColor
        backdrop.addSubview(detail)
        backdrop.layoutSubtreeIfNeeded()
        guard let rep = backdrop.bitmapImageRepForCachingDisplay(in: backdrop.bounds) else { return }
        backdrop.cacheDisplay(in: backdrop.bounds, to: rep)
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        try rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    private static func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + all(type, in: $0) }
    }

    /// A still window's few hundred kilobits are not "0 Mbps".
    func testALowRateKeepsADecimal() {
        XCTAssertEqual(QualityPill.megabits(0.3), "0.3 Mbps")
        XCTAssertEqual(QualityPill.megabits(9.4), "9.4 Mbps")
        XCTAssertEqual(QualityPill.megabits(18), "18 Mbps")
    }

    /// Pressable by VoiceOver, as it says it is a button.
    func testThePillCanBePressedByAssistiveTechnology() {
        let pill = QualityPill()
        pills.append(pill)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(pill)
        XCTAssertTrue(pill.accessibilityPerformPress())
        pill.accessibilityPerformPress()   // and closed again
        window.close()
    }

    /// Pointing at the pill says a mute and that it opens, in words that do
    /// not change with every second's stats; VoiceOver gets a hint of its own.
    func testTheToolTipSaysTheMuteAndWhatAClickOpens() {
        XCTAssertEqual(QualityPill.toolTip(muted: false), "Click for sound, mouse and video.")
        XCTAssertEqual(QualityPill.toolTip(muted: true),
                       "Sound is muted.\nClick for sound, mouse and video.")
        let pill = QualityPill()
        let tip = pill.toolTip
        var stats = QualityPill.Stats()
        stats.fps = 60
        stats.bitrateMbps = 9.8
        pill.stats = stats
        XCTAssertEqual(pill.toolTip, tip, "the stats must not reset the tooltip")
        XCTAssertEqual(pill.accessibilityHelp(), "Shows the sound, mouse and video controls.")
    }

    /// The mark takes the dot's place while muted, and follows a mute made
    /// anywhere at once, not at the next stats tick.
    func testTheMuteMarkFollowsTheSetting() {
        let pill = QualityPill()
        XCTAssertFalse(pill.isShowingMute)
        StreamSettings.shared.isMuted = true
        XCTAssertTrue(pill.isShowingMute)
        XCTAssertTrue(pill.toolTip?.contains("Sound is muted.") ?? false)
        StreamSettings.shared.toggleMute()
        XCTAssertFalse(pill.isShowingMute)
        XCTAssertFalse(pill.toolTip?.contains("muted") ?? true)
    }


    /// With sound off there is nothing for the PC menu's Mute Sound to do.
    func testNoSoundIsSaidForTheMenu() {
        XCTAssertFalse(QualityPill.sendsNoSound)
        StreamSettings.shared.streamsAudio = false
        XCTAssertTrue(QualityPill.sendsNoSound)
        StreamSettings.shared.streamsAudio = true
        QualityPill.commandLineOverrides = [.audio]
        XCTAssertTrue(QualityPill.sendsNoSound)
    }


    /// The mode changed elsewhere -- the PC menu's ⌃⌘G -- moves the open
    /// popover's switch with it.
    func testTheMouseSwitchFollowsAModeSetElsewhere() throws {
        let detail = detail()
        let modes = try XCTUnwrap(Self.all(SolarSegments.self, in: detail).first)
        XCTAssertEqual(modes.selectedSegment, 0)
        StreamSettings.shared.pointerMode = .gaming
        XCTAssertEqual(modes.selectedSegment, 1)
        StreamSettings.shared.pointerMode = .desktop
        XCTAssertEqual(modes.selectedSegment, 0)
    }

    /// External changes from Settings or ⌃⌘K keep the open popover's video
    /// quality menu, sound quality menu, notes and volume slider in sync.
    func testExternalSettingsChangesSyncVideoSoundQualityAndVolumeSlider() throws {
        let detail = detail()
        let video = try XCTUnwrap(Self.videoMenu(in: detail))
        let sound = try XCTUnwrap(Self.soundMenu(in: detail))
        let slider = try XCTUnwrap(Self.all(NSSlider.self, in: detail).first)

        StreamSettings.shared.videoQuality = .dataSaver
        StreamSettings.shared.soundQuality = .dataSaver
        StreamSettings.shared.volume = 0.25

        XCTAssertEqual(video.titleOfSelectedItem, StreamSettings.VideoQuality.dataSaver.title)
        XCTAssertTrue(Self.words(in: detail).contains { $0.contains("8 Mbps") })
        XCTAssertEqual(sound.titleOfSelectedItem, StreamSettings.SoundQuality.dataSaver.title)
        XCTAssertTrue(Self.words(in: detail).contains { $0.contains("64 kbps") })
        XCTAssertEqual(slider.doubleValue, 25, accuracy: 0.01)

        // Unmuting from 0% via ⌃⌘K bumps volume to 50% and must move the thumb.
        StreamSettings.shared.volume = 0
        StreamSettings.shared.isMuted = true
        StreamSettings.shared.toggleMute()
        XCTAssertEqual(slider.doubleValue, 50, accuracy: 0.01)

        // A 1 Hz stats tick must not snap the slider thumb back while the user
        // is mid-drag in `.eventTracking`.
        slider.doubleValue = 73.5
        pills.last?.stats.fps = 59
        XCTAssertEqual(slider.doubleValue, 73.5, accuracy: 0.001)
    }

    /// Clicking the titlebar pill over its label or dot hits the pill itself
    /// and never starts a titlebar window drag.
    func testPillDoesNotDragTitlebarAndHitTestsItself() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 40))
        let pill = QualityPill()
        pill.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(pill)
        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            pill.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        container.layoutSubtreeIfNeeded()
        XCTAssertFalse(pill.mouseDownCanMoveWindow)
        for child in pill.subviews {
            let center = child.convert(NSPoint(x: child.bounds.midX, y: child.bounds.midY), to: container)
            XCTAssertTrue(container.hitTest(center) === pill,
                          "hitTest over \(type(of: child)) must return QualityPill itself")
        }
    }

    /// When PC sound streaming is turned off in Settings or via `--no-audio`,
    /// a persisted `isMuted == true` must not show an un-clearable mute badge,
    /// tooltip, or VoiceOver suffix on the titlebar pill.
    func testMuteBadgeTooltipAndVoiceOverHideWhenPCsSoundIsOff() {
        let pill = QualityPill()
        pill.stats.fps = 60
        StreamSettings.shared.isMuted = true
        XCTAssertTrue(pill.isShowingMute)
        XCTAssertEqual(pill.toolTip, QualityPill.toolTip(muted: true))
        XCTAssertTrue((pill.accessibilityValue() as? String ?? "").contains("sound muted"))

        StreamSettings.shared.streamsAudio = false
        XCTAssertFalse(pill.isShowingMute)
        XCTAssertEqual(pill.toolTip, QualityPill.toolTip(muted: false))
        XCTAssertFalse((pill.accessibilityValue() as? String ?? "").contains("muted"))

        StreamSettings.shared.streamsAudio = true
        XCTAssertTrue(pill.isShowingMute)
        XCTAssertEqual(pill.toolTip, QualityPill.toolTip(muted: true))
        XCTAssertTrue((pill.accessibilityValue() as? String ?? "").contains("sound muted"))

        QualityPill.commandLineOverrides = [.audio]
        pill.stats.fps = 60
        XCTAssertFalse(pill.isShowingMute)
        XCTAssertEqual(pill.toolTip, QualityPill.toolTip(muted: false))
        XCTAssertFalse((pill.accessibilityValue() as? String ?? "").contains("muted"))
    }

}
