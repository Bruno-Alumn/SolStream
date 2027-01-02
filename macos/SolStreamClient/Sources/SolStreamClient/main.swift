import Cocoa
import AppKit
import SolStreamLogging
import MediaSession
import AgentChannel
import DesignSystem
import VideoDecoder
import InputCapture

/// SolStream macOS client entry point.
struct SolStreamApp {
    static func main() {
        ignoreSIGPIPE()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    /// A write to a socket or pipe that has been shut answers EPIPE instead of
    /// ending SolStream. The default for SIGPIPE is to end the process with no
    /// crash report: a stream stopping or restarting quit the app, as a send
    /// on its media socket raced the shutdown. The sockets SolStream makes
    /// refuse the signal themselves; this covers any other, in any library.
    static func ignoreSIGPIPE() {
        signal(SIGPIPE, SIG_IGN)
    }
}

SolStreamApp.main()

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// `host`, or the address the connection reached when that is the one
    /// that says how far away the PC is; see `StreamSettings.route`.
    private func route(_ host: String) -> String {
        StreamSettings.route(host: host, reached: agent?.reachedIPv4)
    }

    /// Every pairing was forgotten this run: nothing is saved to reopen.
    private var forgotPairings = false
    /// The display stays on while a stream is open; see StayAwake.
    let stayAwake = StayAwake()
    private var connectWindow: ConnectWindow?
    var agent: AgentConnection?
    /// Files sent from the PC with Send to Mac; one per connection.
    /// Not private, for the tests.
    var fileReceiver: FileReceiver?
    /// The stream window showing files from the PC coming in, until the last
    /// report.
    private weak var receivingWindow: AppWindow?
    /// How far the file from the PC has come, as last said there.
    private var receivingProgress: String?
    /// The files from the PC that came since they were last shown in Finder,
    /// or the ones shown then.
    private var receivedFiles: [URL] = []
    private var receivedFilesShown = false
    /// For the tests.
    var showInFinder: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    var openLink: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var session: StreamSession?
    var appWindows: [AppWindow] = []
    private(set) var picker: AppPicker?
    private var clipboard: ClipboardBridge?

    /// What the running stream was opened with, so a lost one can be opened
    /// again without going back through the picker. See `recoverMedia`.
    var mediaRequest: AgentConnection.MediaRequest?
    var streamConfig: StreamConfig?
    var streamDisplay: RemoteDisplay?
    var streamHost: String?
    private(set) var recoveringMedia = false
    /// Counts the streams that have ended. A restart waiting for the PC
    /// compares it, so that one begun for an earlier stream does nothing to
    /// the one there is now.
    private var streamsEnded = 0
    /// Windows the PC opened meanwhile, followed once the stream is back.
    private(set) var missedOpens = Follow.Missed()
    private var mediaRecoveryAttempts = 0
    /// When the stream was last restarted to recover it, newest last. The
    /// attempts above count from zero again at each first picture, so a PC
    /// that ends the stream a few seconds after every restart was restarted
    /// for ever; this counts them across pictures, in a window of time.
    private var mediaRestarts: [Date] = []
    /// See `mediaRestarts`.
    static let restartLimit = (count: 5, within: TimeInterval(120))
    /// The agent channel's final failure is on the stream windows, and the
    /// picture's own troubles must not paint over it. See `notice(for:)`.
    private var connectionLostShown = false
    /// Why the channel has not come back, while the windows wait for it.
    private var reconnectTrouble = ReconnectTrouble()
    /// Try Again was pressed, and the windows are closing for it: the picker
    /// that follows connects again if the connection has ended for good.
    private var retryAsked = false
    /// Every window says the stream has ended (`showEnded`), until a picture
    /// comes again. Nothing is added to it meanwhile; see `addToStream`.
    private(set) var streamEnded = false
    /// Pictures are coming now: `.live` or `.streaming` said so, and nothing
    /// since has said they stopped.
    var pictureLive = false {
        didSet {
            guard pictureLive, !oldValue else { return }
            offerQuietNote()
            screensChanged()
        }
    }
    /// What the PC says is wrong at its end, and what of it this stream's
    /// windows have been told.
    private var hostNotes = HostNotes()

    /// An application asked for from outside the picker -- by a launcher,
    /// or as the one reopened at launch -- waiting for the picker's lists to
    /// be found in. See `open(link:)`.
    var pendingOpen: AppLink? {
        // Whatever asks for an open asks afresh: only Try Again names a window.
        didSet {
            pendingWindow = nil
            leftOpen = []
        }
    }
    /// The PC window Try Again asks for again, set just after `pendingOpen`:
    /// the window itself, while it is still there, rather than the app by
    /// name, which found another of its windows or launched a second copy.
    var pendingWindow: LeftOpen?
    /// The other windows Try Again was streaming, to come back beside it; set
    /// just after `pendingOpen`. Handed to `comingBack` once the picker opens
    /// what that asks for, and to `bringBackNext` once the stream has begun.
    var leftOpen: [LeftOpen] = []
    var comingBack: [LeftOpen] = []
    private(set) var bringingBack: [LeftOpen] = []
    /// One of them is on its way.
    private var isBringingBack = false
    /// How often in a row the PC gave no list to find it in.
    private var bringBackTries = 0
    /// The PC window `streamLink` was opened for. Others can be streamed
    /// beside it, and they are not what the link names.
    private var linkedWindowID: UInt64?
    /// While `presentApps` opens its windows one by one, the tiles of those
    /// not open yet; see there.
    private var unopenedTiles: [CGRect] = []
    /// The picker Add App put up over the running stream, and the apps it
    /// listed; see `showAddPicker`. Apart from `picker`, which is the one a
    /// stream starts from and goes back to.
    private(set) var addPicker: AppPicker?
    private var addPickerApps: [RemoteApp] = []
    /// The app being started on the PC to be added to the stream, by name,
    /// until the PC answers. One at a time: see `add`.
    private var addingLaunch: String?
    /// A launcher clicked while Add App is up, until its app is found in the
    /// PC's lists and `add` takes it on: a second click meanwhile is refused
    /// there, not left to clear the first one's progress. See `addFromLink`.
    private var addingFromLink = false
    /// Counts the streams `presentApps` opened, so an add answered late can
    /// tell whether the stream it was for is still the one on screen.
    private var streamsOpened = 0
    /// Whether the PC has been asked for fewer pictures, with every stream
    /// window out of sight, and the check waiting to ask; see `HiddenRate`.
    private var hiddenRate = HiddenRate()
    private var hiddenRateCheck: DispatchWorkItem?
    /// A pairing-token sheet is up, and over which window; see `promptForToken`.
    private var tokenPromptOpen = false
    private weak var tokenPromptParent: NSWindow?
    /// The PC being woken, for `pendingOpen` or since Wake was pressed in the
    /// Connect window; see `LaunchWake`. Kept once it has given up, so one
    /// launcher click wakes the PC once.
    private(set) var launchWake: LaunchWake?
    /// A wake pressed in the Connect window for a PC that something else may
    /// keep from answering, as being on another network: sent again until it
    /// answers, or the picker goes. One that may be waking is `launchWake`'s.
    private(set) var handedWake: WakeCall?
    /// The search for a launcher's PC at another address; see `MovedPC`.
    private var movedPC: MovedPC?
    /// The search for the PC of a stream that lost it; see `lookForStreamPC`.
    private var streamPCSearch: MovedPC?
    /// It answered at its old address again, and was left to come back there.
    private(set) var preferredOldAddress = false
    /// Handed over before launching had finished, and opened once it has.
    private var queuedLink: AppLink?
    var didFinishLaunching = false
    private var receivedLink = false
    /// Which PC the picker is showing, what it can launch, and how to have
    /// it list them again.
    private(set) var pickerHost: String?
    var pickerApps: [RemoteApp] = []
    private var refillPicker: (() -> Void)?
    /// What is being opened, then what the stream on screen is: kept at quit
    /// for next time, and what Add to Dock adds.
    private var openingLink: AppLink?
    private(set) var streamLink: AppLink?
    private(set) var lastStreamed: AppLink?
    /// Asking whether to leave one PC's stream for a launcher's (see `open`).
    private var askingToOpen = false
    /// Started with `--host`: a test, or someone at a terminal. Nothing they
    /// open is kept for next time.
    private var commandLineSession = false

    /// How the app list is put on screen, whether it is the window in use, and
    /// how a PC is looked for on the network and knocked at. A test's own
    /// there: no list comes up over the person's work, and nothing is sent.
    var showList: (_ list: AppPicker, _ quietly: Bool) -> Void = { $0.show(quietly: $1) }
    /// The tests open stream windows without putting them on screen, and
    /// connect to a PC of their own.
    var showsWindows = true
    var newConnection: (_ host: String) -> AgentConnection = { AgentConnection(host: $0) }
    var isInUse: (NSWindow) -> Bool = { NSApp.isActive && $0.isKeyWindow }
    var discover: MovedPC.Discover = MovedPC.onTheNetwork
    var reach: (_ address: String, _ timeoutMs: Int32) -> Bool = {
        ConnectWindow.canReach(host: $0, port: StreamPorts.agent, timeoutMs: $1) == .open
    }

    private var settingsWindow: SettingsWindow?
    private var settingsObservers: [NSObjectProtocol] = []
    /// A settings change waiting out its debounce; see `scheduleMediaRestart`.
    private var pendingRestart: DispatchWorkItem?

    /// Set once from the command line, then reused when the picker sends us
    /// round the loop again.
    private var agentHostOverride: String?
    private var displayQuery: String?
    private var baseConfig = StreamConfig()

    /// `--host <ip>` connects immediately; `--test-screenshot` grabs the window
    /// and exits (used by the UI tests).
    private var testMode = false
    /// Where that grab is written; `--screenshot-path <path>` moves it, so
    /// runs side by side do not write over each other's.
    private var screenshotPath = "/tmp/solstream_internal_screenshot.png"
    /// Set by --test-dropdown so the capture targets the list, not the window
    /// behind it.
    private var dropdownWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A Mac that slept stopped hearing the PC, and the stream's watchdog
        // counts awake time only: five seconds of "Reconnecting…" after every
        // wake. Restarted at once instead, when there is a stream to restart.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartStreamAfterWake() }
        }
        NSApp.setActivationPolicy(.regular)
        // Never tabs, whatever the Mac prefers: two stream windows made tabs
        // of one hid one app behind the other, and the tab bar took its
        // height out of a picture sized to the PC's window.
        NSWindow.allowsAutomaticWindowTabbing = false
        buildMenu()
        observeSettings()
        // The bundle's version, which packaging stamps from the repository's
        // VERSION file -- the one place a version is written. Not the pretend
        // one: the log has to say what is really running.
        Log.startSession(version: "v" + Updater.bundleVersion(.main))

        let arguments = CommandLine.arguments
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else {
                return nil
            }
            return arguments[index + 1]
        }
        // --test-dropdown too, here rather than where it is acted on below:
        // the launch path, which reopens the last app outside a test, runs
        // before that.
        // And the app a UI test launches: it reopens no last app, saves none
        // at quit, and checks for no update -- the person's PC and settings
        // are not the test's to touch.
        testMode = arguments.contains("--test-screenshot") || arguments.contains("--test-dropdown")
            || TokenStore.environmentDirectory != nil
        if let path = value(after: "--screenshot-path") { screenshotPath = path }

        // --screenshot-after <seconds> waits long enough for real frames to
        // arrive before capturing, which is how a live stream gets verified.
        var captureDelay: TimeInterval = 2.0
        if let seconds = value(after: "--screenshot-after").flatMap(TimeInterval.init) {
            captureDelay = seconds
            testMode = true
        }

        // Each of these wins over the Settings window for this run: the test
        // harness, and anybody debugging from a terminal, must get exactly what
        // they typed, whatever was last chosen in the window.
        var config = StreamConfig()
        var overrides: Set<StreamSettings.Override> = []
        if let kbps = value(after: "--bitrate").flatMap(Int.init) {
            config.bitrateKbps = kbps
            overrides.insert(.bitrate)
            Log.info("[stream] bitrate \(kbps) kbit/s")
        }
        if let fps = value(after: "--fps").flatMap(Int.init), fps > 0 {
            config.frameRate = fps
            overrides.insert(.frameRate)
            Log.info("[stream] \(fps) fps")
        }
        if let name = value(after: "--video-codec") {
            // Settings' names: automatic, h264, hevc. "hevc" offers H.264
            // second, as the setting does, so a PC without HEVC still streams.
            let all = StreamSettings.VideoCodecChoice.allCases
            if let choice = all.first(where: {
                $0.rawValue.caseInsensitiveCompare(name) == .orderedSame
                    || $0.title.caseInsensitiveCompare(name) == .orderedSame
            }) {
                config.videoCodecs = choice.codecs(
                    hardwareHEVC: VideoDecoder.decodesInHardware(.hevc))
                overrides.insert(.videoCodec)
                Log.info("[stream] video codec \(choice.title): offering "
                         + config.videoCodecs.map(\.title).joined(separator: ", "))
            } else {
                Log.error("[stream] --video-codec \(name) is not one of "
                          + all.map(\.rawValue).joined(separator: ", ") + "; using Settings")
            }
        }
        if arguments.contains("--no-audio") {
            config.audio = false
            overrides.insert(.audio)
            Log.info("[stream] no sound from the host")
        }
        if let name = value(after: "--sound-quality") {
            // By the name Settings stores (dataSaver, standard, high, lossless)
            // or the one it shows, so either can be typed.
            let all = StreamSettings.SoundQuality.allCases
            if let quality = all.first(where: {
                $0.rawValue.caseInsensitiveCompare(name) == .orderedSame
                    || $0.title.caseInsensitiveCompare(name) == .orderedSame
            }) {
                config.audioEncoding = quality.encoding
                overrides.insert(.soundQuality)
                Log.info("[stream] sound quality \(quality.title): \(quality.encoding.summary)")
            } else {
                Log.error("[stream] --sound-quality \(name) is not one of "
                          + all.map(\.rawValue).joined(separator: ", ") + "; using Settings")
            }
        }
        if let from = value(after: "--sound-from") {
            // "apps" for the streamed apps' sound alone, "pc" for everything.
            switch from.lowercased() {
            case "apps", "app":
                config.audioSource = .apps
                overrides.insert(.soundSource)
                Log.info("[stream] sound from the streamed apps only")
            case "pc", "system":
                config.audioSource = .system
                overrides.insert(.soundSource)
                Log.info("[stream] sound from the whole PC")
            default:
                Log.error("[stream] --sound-from \(from) is not apps or pc; using Settings")
            }
        }
        // Fields a command-line flag set, which the Settings window does not
        // override; see `StreamSettings.apply`.
        QualityPill.commandLineOverrides = overrides

        let host = value(after: "--host")
        // The agent may be reached somewhere other than the stream host — over
        // an SSH port forward during development, for instance.
        let agentHost = value(after: "--agent-host")

        // --agent-token supplies the host's shared secret once; it is remembered
        // per host afterwards. It is shown on SolStream's own window on the
        // host, under "Pairing token".
        if let token = value(after: "--agent-token"), let target = agentHost ?? host {
            AgentConnection.rememberToken(token, for: target)
            Log.info("[agent] token stored for \(target)")
        }

        self.agentHostOverride = agentHost
        // --display picks which host display to park applications on, by device
        // name or adapter substring.
        self.displayQuery = value(after: "--display")
        self.baseConfig = config

        commandLineSession = host != nil
        didFinishLaunching = true
        let queued = queuedLink
        queuedLink = nil
        // False when the system started SolStream to hand it a file: a
        // launcher's link, which is on its way if it is not here already.
        let defaultLaunch = notification.userInfo?["NSApplicationLaunchIsDefaultLaunchKey"]
            as? Bool ?? true

        if let host, let launchQuery = value(after: "--launch") {
            // Starts an installed application by name, skipping the picker.
            startLaunching(host: host, agentHost: agentHost ?? host, matching: launchQuery)
        } else if let host, let appWindowQuery = value(after: "--app-window") {
            startSingleApp(host: host, agentHost: agentHost ?? host, matching: appWindowQuery)
        } else if let host {
            showPicker(host: host)
        } else if let queued {
            open(link: queued)
        } else if !defaultLaunch {
            // Started to be handed something -- a link, which may still be on
            // its way -- or by the system restoring the session at log-in,
            // which hands over nothing. A moment's wait tells the two apart,
            // and without a link it is an ordinary start.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, !self.receivedLink else { return }
                self.startWithoutLink()
            }
        } else {
            startWithoutLink()
        }

        // --test-input drives the host pointer to a known spot shortly before
        // the screenshot, so the cursor's position in the captured frame proves
        // input reached the host.
        if arguments.contains("--test-input") {
            DispatchQueue.main.asyncAfter(deadline: .now() + max(1, captureDelay - 2)) { [weak self] in
                self?.appWindows.first?.sendTestPointer(normalizedX: 0.75, normalizedY: 0.75)
            }
        }

        // --test-close-after <seconds> closes the streamed window exactly as the
        // red traffic-light button does — window.close(), so windowWillClose and
        // onClose run unchanged — and then leaves the app up so the picker that
        // follows can be read. Driving the real button needs accessibility
        // permission and a synthetic click; this is the same code path without
        // either, and the path is the whole point of the test.
        if let after = value(after: "--test-close-after").flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in
                Log.info("[test] closing the streamed window")
                self?.appWindows.first?.close()
            }
        }

        // --test-dropdown photographs the host list, which is otherwise only
        // reachable with the mouse.
        if arguments.contains("--test-dropdown") {
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.5, captureDelay - 1.5)) {
                [weak self] in
                self?.dropdownWindow = self?.connectWindow?.openDropdownForTesting()
            }
        }

        if testMode {
            DispatchQueue.main.asyncAfter(deadline: .now() + captureDelay) { [weak self] in
                self?.captureTestScreenshot()
            }
        } else {
            // Not in the test paths: they photograph the app on a timer, and
            // a check would put network traffic and log lines into a run that
            // is meant to show one thing.
            MainActor.assumeIsolated { Updater.shared.start() }
        }
    }

    /// The last app again, or the connect window.
    private func startWithoutLink() {
        if StreamSettings.shared.reopensLastApp, !testMode, let last = AppLink.last() {
            Log.info("[app] reopening \"\(last.name)\" on \(last.host), as it was at quit")
            open(link: last)
        } else {
            showConnectWindow()
        }
    }

    /// What opens next time: what is on screen now, or, with nothing on
    /// screen, what a launcher or Reopen the Last App is still waking the PC
    /// for or connecting to -- not one already handed to the PC to start,
    /// which is `openingLink`'s and is kept after a failure too. Quitting during one wake that failed used to
    /// forget the app for good. Nothing at all, nothing does: an app walked
    /// away from -- Back, leaving the PC -- is no longer waiting.
    static func linkToRemember(streaming: AppLink?, waitingToOpen: AppLink?) -> AppLink? {
        streaming ?? waitingToOpen
    }

    /// The apps on screen, the one to open again first. Worked out from the
    /// windows when it is asked, not kept: `streamLink` is set when a stream
    /// opens and outlives the window it was opened for, so with an app added
    /// beside it and its own window closed, quitting remembered the app that
    /// had been closed and the Dock menu left it out as "on screen".
    ///
    /// The app the stream was opened for counts while a window of its is
    /// left, or one with no app of its own -- another program's, which its
    /// click opened; then each other window's app.
    /// - Parameter windowLinks: each stream window's app, nil where it has none.
    static func appsOnScreen(windowLinks: [AppLink?], streamLink: AppLink?) -> [AppLink] {
        var apps: [AppLink] = []
        if let streamLink,
           windowLinks.contains(where: { $0.map { $0.likelySameApp(as: streamLink) } ?? true }) {
            apps.append(streamLink)
        }
        for link in windowLinks.compactMap({ $0 })
            where !apps.contains(where: { $0.likelySameApp(as: link) }) {
            apps.append(link)
        }
        return apps
    }

    private var appsOnScreen: [AppLink] {
        Self.appsOnScreen(windowLinks: appWindows.map(\.link), streamLink: streamLink)
    }

    /// Whether files are coming from the PC now. Not while the connection is
    /// away: they wait for it up to 25 minutes, and may never come.
    private var isReceivingNow: Bool {
        fileReceiver.map { $0.hasFilesToCome && $0.agent.isSessionUp } ?? false
    }

    /// ⌘Q in the middle of sending files dropped the rest of them without a
    /// word, and one of a file coming in deleted what had come. Asked about, but never in the way of the Mac shutting down,
    /// restarting or logging out, nor of an update that has already started
    /// the new copy.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if testMode || MainActor.assumeIsolated({ Updater.shared.isRelaunching })
            || Self.isSystemQuit(NSAppleEventManager.shared().currentAppleEvent) {
            return .terminateNow
        }
        guard !quitAgreed, appWindows.contains(where: { $0.isSendingHere }) || isReceivingNow else {
            return .terminateNow
        }
        // Not over a question already up, this one or another: the block below
        // would wait until that was answered and then ask, or quit in the
        // middle of what the answer had started.
        guard !quitAsked, sender.modalWindow == nil else {
            NSSound.alert()
            return .terminateCancel
        }
        quitAsked = true
        // Asked once this has answered, not from in here: AppKit asks an app
        // one quit at a time, and a shutdown that came while the question was
        // up waited behind it. From the run loop, not the main queue, which
        // would stand still under the alert, and the sending with it.
        RunLoop.main.perform { [weak self] in
            guard let self else { return }
            defer { self.quitAsked = false }
            guard self.mayDropTransfers() else { return }
            self.quitAgreed = true
            sender.terminate(nil)
        }
        return .terminateCancel
    }
    /// The question about files being sent was answered with Quit.
    private var quitAgreed = false
    /// That question is up, or about to be.
    private var quitAsked = false

    /// Whether a quit comes from the Mac shutting down, restarting or logging
    /// out, which says so in the event that asks for it.
    static func isSystemQuit(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventClass == AEEventClass(kCoreEventClass),
              event.eventID == AEEventID(kAEQuitApplication) else { return false }
        return event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
    }

    /// Whether to quit with files on their way, as the person says.
    private func mayDropTransfers() -> Bool {
        guard let alert = AppWindow.quitAlert(
            sending: appWindows.contains { $0.isSendingHere }, receiving: isReceivingNow,
            pc: pcLabel(streamHost ?? pickerHost ?? "")) else { return true }
        guard !askingAboutSends else { return false }
        askingAboutSends = true
        defer { askingAboutSends = false }
        let goes = alert.runModal() == .alertSecondButtonReturn
        Log.info("[transfer] Quit with files on their way: \(goes ? "goes on" : "called off")")
        return goes
    }

    private var askingAboutSends = false

    /// Whether to go on with something that closes the stream windows: at
    /// once, unless files are on their way to the PC from one of them, and
    /// then as the person says. `verb` is the button that goes on.
    private func mayDropSends(_ verb: String) -> Bool {
        guard appWindows.contains(where: { $0.isSendingHere }) else { return true }
        // ⌘Q over the question itself: it is still the one to answer.
        guard !askingAboutSends else { return false }
        askingAboutSends = true
        defer { askingAboutSends = false }
        let alert = AppWindow.sendingAlert(verb: verb, pc: pcLabel(streamHost ?? ""))
        let goes = alert.runModal() == .alertSecondButtonReturn
        Log.info("[transfer] \(verb) during a send: \(goes ? "goes on" : "called off")")
        return goes
    }

    func applicationWillTerminate(_ notification: Notification) {
        appWindows.forEach { $0.rememberPlace() }
        if !commandLineSession, !testMode, !forgotPairings {
            AppLink.setLast(Self.linkToRemember(streaming: appsOnScreen.first,
                                                waitingToOpen: pendingOpen))
        }
        // Synchronous: the process is about to exit and the host needs to see
        // us go, or it stays busy for every other client.
        session?.stop()
        PromisedFiles.removeAll()
        fileReceiver?.removeParts()
        // Last, as it holds the quit for a second or two: an update promised
        // for when the stream closes, which is now. The PC is let go first,
        // not left connected to a Mac that is only unpacking.
        if !testMode, !commandLineSession {
            MainActor.assumeIsolated {
                Updater.shared.installBeforeQuit { agent?.disconnect() }
            }
        }
    }

    func applicationWillResignActive(_ notification: Notification) {
        appWindows.forEach { $0.appIsLeaving() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// A click on the Dock icon with nothing on screen brings back whichever
    /// window the app is at. Closing the connect window while Settings was
    /// open, then Settings, used to leave a running app with no window and no
    /// way back to one but ⌘Q.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Stream windows are only out of sight when minimised, and AppKit's
        // own answer to the click is to bring one of those back.
        guard !flag, appWindows.isEmpty, !testMode else { return true }
        if let picker {
            picker.show()
        } else {
            showConnectWindow()
        }
        return false
    }

    /// A launcher's link, handed over by the system: from a launcher in the
    /// Dock, Spotlight or Launchpad (`AppLauncher`), which opens it with
    /// `open -b`, or any file `open` names -- ignored unless it is one. No
    /// document types are declared, so Finder and the Dock hand SolStream
    /// nothing dropped or double-clicked.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !testMode else { return }
        // One application at a time, so the last one asked for.
        guard let link = urls.compactMap(Self.link(at:)).last else {
            Log.error("[app] asked to open \(urls.map(\.lastPathComponent)), which is not a "
                      + "SolStream link")
            return
        }
        receivedLink = true
        if didFinishLaunching {
            open(link: link)
        } else {
            queuedLink = link
        }
    }

    /// The link in a file, if it is one. Small, or it is not ours.
    static func link(at url: URL) -> AppLink? {
        guard url.isFileURL, url.pathExtension == AppLink.fileExtension,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size < 64 * 1024,
              let data = try? Data(contentsOf: url) else { return nil }
        return AppLink.decode(data)
    }

    // MARK: - Flow

    /// Open `link`'s application as though it had been picked, from whatever
    /// SolStream is showing.
    ///
    /// Through the picker, always: it is where a pairing token is asked for
    /// and where a PC that is asleep, or an app that is gone, is said -- so a
    /// launcher clicked with the PC off shows why, and the list to pick from
    /// instead. The picker finds the application in its lists when they come
    /// (`openPending`) and opens it as a click on its row would.
    /// - Parameter moved: the PC was just found at this address, having left the
    ///   one the link was kept with: it is not looked for again.
    private func open(link: AppLink, moved: Bool = false) {
        // Not a stream that is lost: its address may be the dead one now, and
        // the launcher's the one that works.
        let link = link.at(anyOf: [agent?.isSessionUp == true ? streamHost : nil, pickerHost])
        if showsWindows { NSApp.activate(ignoringOtherApps: true) }
        // Whichever window it is: one added beside the first is on screen
        // too, and opened again it was added twice. And the stream's own app
        // with its first window closed is on screen still in the windows it
        // opened: switching to it would end the stream it is in. Those have
        // no app of their own; a window that has one is another app's, added
        // beside it, and brought forward it answered a click on this app's
        // launcher with that other app.
        if let window = (appWindows.first(where: { $0.link?.likelySameApp(as: link) == true })
            ?? (streamLink?.likelySameApp(as: link) == true
                ? appWindows.first(where: { $0.link == nil }) : nil))?.window {
            Log.info("[app] \"\(link.name)\" is on screen already; bringing it forward")
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }
        Log.info("[app] asked to open \"\(link.name)\" on \(link.host)")
        if let addPicker, !appWindows.isEmpty, let agent, let host = streamHost,
           AppLink.sameHost(host, link.host) {
            // Add App is up: the launcher is what to add, beside the rest.
            addFromLink(link, host: host, agent: agent, picker: addPicker)
            return
        }
        if !appWindows.isEmpty, AppLink.sameHost(streamHost, link.host) {
            // One application at a time, as Switch App: the stream closes and
            // the picker comes back over the same connection, and opens this.
            guard mayDropSends("Switch App") else { return }
            // The app closed on the PC while that was asked, and the picker is
            // back: opened from there, as any launcher is.
            guard !appWindows.isEmpty else { return open(link: link, moved: moved) }
            pendingOpen = link
            // On a connection that has ended for good the picker could only
            // show its old failure, and the launcher had to be clicked twice.
            retryAsked = agent?.willReconnect == false
            closeForSwitch()
            return
        }
        if let picker, let agent, let host = pickerHost, AppLink.sameHost(host, link.host),
           !agent.willReconnect {
            // A picker over a connection that has ended for good -- the PC
            // went to another Mac, or refused this one -- has nothing coming:
            // it sat there with its old failure and the launcher did nothing.
            // The click asks again, over a new connection. Not `leaveHost`:
            // the session an update may be waiting on is the same one still.
            Log.info("[app] the connection to \(host) has ended; connecting again")
            picker.close()
            forgetPicker()
            agent.disconnect()
            self.agent = nil
            pendingOpen = link
            showPicker(host: host)
            self.picker?.showWaiting("Connecting to \(pcLabel(host)) to open \(link.name)…")
            lookForMovedPC(link)
            return
        }
        if let picker, let agent, AppLink.sameHost(pickerHost, link.host) {
            pendingOpen = link
            picker.show()
            // One still looking is left to: what it is to do when it ends --
            // ask for a token, say what failed -- would go with it.
            lookAgain(for: agent)
            if let host = pickerHost { reach(host, toOpen: link, agent: agent, picker: picker) }
            // Listed again only over a live connection. One still connecting
            // or reconnecting fills the list when it greets, and asking now
            // would answer with two empty lists -- shown as a PC with
            // nothing on it, over whatever the picker was saying.
            if agent.isSessionUp { refillPicker?() }
            return
        }
        // Another PC while one is streaming: said first, not done -- a
        // misclick in Spotlight or a launcher left from another PC ended a
        // game mid-session.
        // Not over a stream that has already ended: there is nothing to end.
        if !appWindows.isEmpty, session != nil, !connectionLostShown, let current = streamHost {
            // One question at a time: a launcher clicked while this is up is
            // left, not stacked -- answered in the wrong order, the older click
            // won over the newer.
            guard !askingToOpen else {
                Log.info("[app] still asking about the last launcher; \"\(link.name)\" left")
                return
            }
            askingToOpen = true
            defer { askingToOpen = false }
            let alert = NSAlert()
            alert.messageText = "Open \(link.name) on \(pcLabel(link.host))?"
            alert.informativeText = "This ends the stream from \(pcLabel(current))"
                + (streamLink.map { " (\($0.name))" } ?? "")
                + (appWindows.contains { $0.isSendingHere }
                    ? ", and files still being sent to it won't all arrive." : ".")
            alert.addButton(withTitle: "Open")
            alert.addButton(withTitle: "Cancel")
            alert.letsTheMacShutDown()
            guard alert.runModal() == .alertFirstButtonReturn else {
                Log.info("[app] kept the stream from \(current) rather than open \"\(link.name)\"")
                return
            }
        }
        leaveHost()
        pendingOpen = link
        showPicker(host: link.host)
        // Said from the start, so a slow PC reads as one being reached for
        // this app rather than a list nobody asked for.
        picker?.showWaiting("Connecting to \(pcLabel(link.host)) to open \(link.name)…")
        if !moved { lookForMovedPC(link) }
    }

    /// Look for the PC elsewhere while the picker tries the address `link` was
    /// kept with, and go there if that one has not answered. Again with every
    /// further try: a PC just woken, or a Mac just on its network, may only
    /// now be found.
    private func lookForMovedPC(_ link: AppLink) {
        movedPC?.stop()
        movedPC = nil
        guard agentHostOverride == nil, let picker, let agent else { return }
        let name = TokenStore.name(for: link.host)
        let others = TokenStore.addresses(pairedLike: link.host, named: nil)
            .filter { !AppLink.sameHost($0, link.host) }
        guard name != nil || !others.isEmpty else { return }
        movedPC = MovedPC(host: link.host, name: name, others: others, discover: discover,
                          isNamesake: { TokenStore.isNamesake($0, of: link.host) },
                          reach: { [reach] in reach($0, 3000) }) {
            [weak self, weak picker, weak agent] address in
            guard let self, let picker, let agent, self.picker === picker, self.agent === agent,
                  !agent.isSessionUp || agent.answeredByAnotherPC, let waiting = self.pendingOpen,
                  AppLink.sameHost(waiting.host, link.host) else { return }
            Log.info("[app] \(link.host) is not answering; its PC is at \(address) now")
            let left = self.leftOpen
            let clicked = self.pendingWindow
            picker.close()
            self.forgetPicker()
            agent.disconnect()
            self.agent = nil
            var there = waiting
            there.host = address
            self.open(link: there, moved: true)
            self.pendingWindow = clicked?.at(address)
            self.leftOpen = left.map { $0.at(address) }
        }
    }

    /// The picker's PC is at `address`: its list from there, and what was to
    /// be opened in it. Everything the picker does names the PC by the address
    /// it was opened with, so it is opened again, over the connection that is
    /// there already -- without coming forward, if it was not in use: the PC
    /// may be found long after the person turned to something else.
    private func movePicker(to address: String, over agent: AgentConnection) {
        guard let picker, !AppLink.sameHost(pickerHost, address) else { return }
        var link = pendingOpen
        link?.host = address
        let clicked = pendingWindow, left = leftOpen, typed = picker.searchText
        let inUse = isInUse(picker.window)
        let minimised = picker.window.isMiniaturized
        // An open under way goes on over the same connection, and says on the
        // new list how it went; no second one beside it meanwhile.
        let opening = picker.openingText, opened = picker.busyKey
        // And knows what is installed before the new list does, or it takes
        // Paint 3D's window for Paint; see `LaunchMatch`.
        let apps = pickerApps
        picker.close()
        forgetPicker()
        pendingOpen = link
        showPicker(host: address, reusing: agent, quietly: !inUse)
        pickerApps = apps
        self.picker?.searchText = typed
        if let opening { self.picker?.showBusy(opening, key: opened) }
        if minimised { self.picker?.window.miniaturize(nil) }
        pendingWindow = clicked?.at(address)
        leftOpen = left.map { $0.at(address) }
        comingBack = comingBack.map { $0.at(address) }
    }

    /// The PC being streamed has not answered for a while: look for it at
    /// another address, as a launcher does. It may have come back from a
    /// restart with a new one, or the Mac has left its network and the PC's
    /// Tailscale address is the one that works. The stream goes on from there,
    /// in the windows it has; see `AgentConnection.look`.
    private func lookForStreamPC(_ agent: AgentConnection) {
        guard let host = streamHost else { return }
        lookForLostPC(agent, at: host) { [weak self] in self?.appWindows.isEmpty == false }
    }

    /// The same for whatever still waits for the PC `agent` lost at `host`.
    private func lookForLostPC(_ agent: AgentConnection, at host: String,
                               isWanted: @escaping () -> Bool) {
        guard agentHostOverride == nil, streamPCSearch?.isRunning != true,
              !agent.isSessionUp else { return }
        let name = TokenStore.name(for: host)
        // Not where it has been looked for: the first to answer is told, and
        // the one that is not it may answer first every time.
        let ruledOut = agent.ruledOutAddresses
        let isRuledOut = { (address: String) in ruledOut.contains { AppLink.sameHost($0, address) } }
        let others = TokenStore.addresses(pairedLike: host, named: nil)
            .filter { !AppLink.sameHost($0, host) && !isRuledOut($0) }
        guard name != nil || !others.isEmpty else { return agent.tryInUseAgain() }
        // No head start: the address it had has had its tries.
        let search = MovedPC(host: host, name: name, others: others, headStart: 0,
                             discover: discover,
                             isNamesake: { isRuledOut($0) || TokenStore.isNamesake($0, of: host) },
                             reach: { [reach] in reach($0, 3000) }) {
            [weak self, weak agent] address in
            let look = {
                guard let self, let agent, self.agent === agent, isWanted() else { return }
                agent.look(at: address)
            }
            // A PC that has only restarted answers at all its addresses at
            // once, and the stream would stay on the way through Tailscale.
            // Once per loss: something else may answer at the old one.
            guard let self, let agent, !self.preferredOldAddress, !agent.answeredByAnotherPC
            else { return look() }
            DispatchQueue.global(qos: .userInitiated).async { [reach = self.reach] in
                let isBack = reach(host, 1000)
                DispatchQueue.main.async {
                    guard isBack else { return look() }
                    self.preferredOldAddress = true
                    agent.retryUnanswered()
                }
            }
        }
        search.onNotFound = { [weak agent] in agent?.tryInUseAgain() }
        streamPCSearch = search
    }

    /// The PC being streamed is at `address` now, and has proved it.
    private func streamMoved(to address: String) {
        guard !appWindows.isEmpty, let old = streamHost else { return }
        Log.info("[app] the PC streamed from \(old) is at \(address) now")
        streamHost = address
        streamLink?.host = address
        // Or the Dock menu offers to reopen the app that is on screen.
        if let last = lastStreamed, AppLink.sameHost(last.host, old) { lastStreamed?.host = address }
        for window in appWindows where window.link != nil { window.link?.host = address }
        bringingBack = bringingBack.map { $0.at(address) }
        // Another way there can mean another quality: Automatic is not the
        // same over Tailscale as at home. For the restart that follows.
        if let request = mediaRequest, let config = streamConfig,
           let fresh = Self.applying(StreamSettings.shared, to: request, config: config,
                                     host: route(address),
                                     overrides: QualityPill.commandLineOverrides) {
            mediaRequest = fresh.request
            streamConfig = fresh.config
        }
    }

    /// A launcher was clicked under a picker for its PC: when the PC has yet to
    /// answer, it is tried again, and woken. Not private, for the tests.
    func reach(_ host: String, toOpen link: AppLink, agent: AgentConnection, picker: AppPicker) {
        if launchWake?.isRunning == true, !agent.lastFailureMightBeAsleep,
           picker.failureShown == nil {
            // Woken from the Connect window, and the first try is still
            // out: the wake goes on, for this app now.
            picker.showWaiting(LaunchWake.waking(pcLabel(host), app: link.name))
            // `isConnected` is a socket, not an answer: one stuck waiting on a
            // sleeping PC counts, and that is the case here.
        } else if !agent.isConnected || agent.lastFailureMightBeAsleep {
            // A picker that has been failing to reach the PC since before
            // this click: a new request, so a new wake, and a new try.
            launchWake?.stop()
            launchWake = nil
            if let movedPC, movedPC.isRunning {
                // Not woken before it is known not to be elsewhere, awake.
                picker.showWaiting("Connecting to \(pcLabel(host)) to open \(link.name)…")
                agent.retryUnanswered()
                movedPC.onNotFound = { [weak self, weak agent, weak picker] in
                    guard let self, let picker, self.picker === picker,
                          agent?.isSessionUp != true else { return }
                    _ = self.wakeForLauncher(host: host, agent: agent, picker: picker)
                }
            } else if !wakeForLauncher(host: host, agent: agent, picker: picker) {
                agent.retryUnanswered()
            }
        }
    }

    /// `lookForMovedPC` with a further try over `agent`, unless it is still
    /// looking or the PC has answered.
    private func lookAgain(for agent: AgentConnection?) {
        guard let agent, self.agent === agent, !agent.isSessionUp, movedPC?.isRunning != true,
              let host = pickerHost else { return }
        if let link = pendingOpen {
            if AppLink.sameHost(link.host, host) { lookForMovedPC(link) }
            return
        }
        // No app asked for: a stream was lost and left for the list, which is
        // where its PC is. A PC chosen by its address is tried at that one.
        // Over the connection it has, as for a stream: what answers elsewhere
        // has to prove it is the PC before the list goes there, and the old
        // address is gone back to if it does not. `onMoved` moves the list.
        guard agent.isReconnecting, appWindows.isEmpty else { return }
        lookForLostPC(agent, at: host) { [weak self, weak picker] in
            picker != nil && self?.picker === picker
        }
    }

    /// Wake the PC a launcher asked for, when it does not answer and this Mac
    /// has learned how. True when the wake went out and the picker is
    /// waiting on it. Once per picker: a PC that did not wake in time is
    /// said as the failure it is.
    private func wakeForLauncher(host: String, agent: AgentConnection?,
                                 picker: AppPicker?) -> Bool {
        guard launchWake == nil, let agent, let picker, let link = pendingOpen,
              AppLink.sameHost(link.host, host), agent.lastFailureMightBeAsleep
        else { return false }
        let targets = WakeOnLAN.targets(for: host)
        guard !targets.isEmpty else { return false }
        let call = WakeCall(targets)
        guard call.wasSent else { return false }
        // By its name, as "Connecting to…" just said it; the log keeps the
        // address.
        let label = pcLabel(host)
        // From another network the wake can't reach it: said at once, not
        // after a minute of "Waking…". Tried all the same, as below: the PC
        // may be awake and only slow to answer at this address, and nothing
        // else tries a first connection again.
        let elsewhere = WakeOnLAN.reaches(
            targets, fromBroadcasts: HostBrowser.interfaceBroadcasts()) == false
        if elsewhere {
            Log.info("[app] \(host) is not answering, and is on a network this Mac isn't on: "
                     + "a wake can't reach it; trying it again meanwhile")
            picker.showFailure(LaunchWake.otherNetwork(label), isConnection: true)
        } else {
            Log.info("[app] \(host) is not answering; woke it to open \"\(link.name)\"")
            picker.showWaiting(LaunchWake.waking(label, app: link.name))
        }
        startLaunchWake(call, host: host, agent: agent, picker: picker, elsewhere: elsewhere)
        return true
    }

    /// Connect was pressed in the Connect window while its Wake may still be
    /// at work. The picker goes on from there: it says the PC is waking, tries
    /// every few seconds, and says so when a minute has gone by. It used to
    /// say, in red, that the PC does not answer and to check it is awake.
    func goOnWaking(_ call: WakeCall, mayBeWaking: Bool) {
        guard mayBeWaking, launchWake == nil, let picker, let agent, let host = pickerHost else {
            handedWake = call
            return
        }
        picker.showWaiting(LaunchWake.waking(pcLabel(host), app: pendingOpen?.name))
        startLaunchWake(call, host: host, agent: agent, picker: picker, elsewhere: false)
    }

    private func startLaunchWake(_ call: WakeCall, host: String, agent: AgentConnection,
                                 picker: AppPicker, elsewhere: Bool) {
        let label = pcLabel(host)
        launchWake = LaunchWake(call, retry: { [weak self, weak agent] in
            agent?.retryUnanswered()
            self?.lookAgain(for: agent)
        }, notWoken: { [weak picker, weak agent] in
            // Refused, say: it woke, and what is wrong is on show already.
            if picker?.failureShown != nil, agent?.lastFailureMightBeAsleep != true { return }
            Log.error("[app] \(host) did not answer within a minute of the wake; "
                      + "trying every half minute")
            // Away from its network that has been said already, and "hasn't
            // woken" would blame a wake that never arrived.
            guard !elsewhere else { return }
            picker?.showFailure(LaunchWake.notWoken(label), isConnection: true)
        })
    }

    /// What to open for `link`: the window `windowID` names while the PC still
    /// lists it -- the one Try Again was streaming, whatever its title says
    /// now -- and otherwise the app as a launcher finds it.
    static func choice(for link: AppLink, windowID: UInt64?, windows: [RemoteWindow],
                       apps: [RemoteApp]) -> AppPicker.Choice? {
        if let windowID, let window = windows.first(where: { $0.id == windowID }) {
            return .running(window)
        }
        return link.choice(windows: windows, apps: apps)
    }

    /// Told that its list did not come, whoever clicked a launcher is not
    /// waiting on it: the app opened by itself at some later refresh.
    func listFailed(_ message: String, on picker: AppPicker?) {
        let said = picker?.listFailed(message, wayOut: "Choose Back, then connect again.",
                                      toOpen: pendingOpen != nil) == true
        if let link = pendingOpen, picker?.isOpening == true {
            // As when the list comes with another app opening; see `openPending`.
            Log.info("[app] not opening \"\(link.name)\": something else is opening already")
            NSSound.alert()
        } else if !said {
            return
        }
        pendingOpen = nil
        launchWake?.stop()
    }

    /// The application `pendingOpen` asks for, now that the picker has lists
    /// to find it in.
    private func openPending(windows: [RemoteWindow], apps: [RemoteApp], host: String,
                             agent: AgentConnection) {
        guard let link = pendingOpen, AppLink.sameHost(link.host, host), let picker else { return }
        // No apps is a PC that has not answered yet, or a list that failed
        // to come, not one without the application: every PC has a Start
        // Menu. Taken as the answer, it said "isn't on the PC any more" for an
        // app that was, after one timed-out list; the next fill brings it.
        guard !apps.isEmpty else { return }
        // Its address is another PC's now, one this Mac is paired with too:
        // not the one to open it on. Its own may still be found.
        if agent.answeredByAnotherPC {
            let say = { [weak self, weak picker] in
                guard let self, let picker, self.picker === picker, self.pendingOpen != nil
                else { return }
                self.pendingOpen = nil
                picker.showFailure("\(self.pcLabel(host)) has the address \(link.name) was kept "
                                   + "with now. Choose an app here, or go back for another PC.")
            }
            if let movedPC, movedPC.isRunning { movedPC.onNotFound = say } else { say() }
            return
        }
        let window = pendingWindow
        let left = leftOpen
        pendingOpen = nil
        guard !picker.isOpening else {
            // One open at a time, as on the list itself; the picker is
            // showing the other one's progress.
            Log.info("[app] not opening \"\(link.name)\": something else is opening already")
            NSSound.alert()
            return
        }
        // Its own number, not one given out again since the PC restarted.
        let still = window.flatMap { Self.stillThere($0, in: windows)?.id }
        guard let choice = Self.choice(for: link, windowID: still, windows: windows,
                                       apps: apps) else {
            Log.error("[app] \"\(link.name)\" is not on \(host) any more")
            picker.showFailure("\(link.name) isn't on \(pcLabel(host)) any more. Choose another app.")
            return
        }
        picker.highlight(choice)
        open(choice: choice, host: host, agent: agent)
        comingBack = left
    }

    /// Make `link`'s launcher, with its icon from the PC, and put it in the
    /// Dock -- or, where the Dock cannot be changed, show it in Finder to be
    /// dragged there.
    /// - Parameter windowID: an open window of the app, whose icon stands in
    ///   when its shortcut gives none -- Steam's, on some PCs.
    private func addToDock(_ link: AppLink, windowID: UInt64?, agent: AgentConnection,
                           over parent: NSWindow?) {
        guard let path = link.path else {
            Self.inform("SolStream can't tell which app this window belongs to",
                        "Add the app itself to the Dock: right-click it in the app list.",
                        over: parent)
            return
        }
        // This SolStream, so a development build makes launchers for itself;
        // a bare binary has no bundle and stands in for the released one.
        let opener = Bundle.main.bundleIdentifier ?? "com.solstream.macclient"
        let fromWindow: (@escaping (CGImage?) -> Void) -> Void = { done in
            guard let windowID else { return done(nil) }
            agent.icon(windowID: windowID, completion: done)
        }
        func made(_ image: CGImage?) {
            DispatchQueue.main.async {
                do {
                    let launcher = try AppLauncher.make(link, icon: image, opener: opener)
                    // Said, either way it does not simply appear: a second
                    // Add to Dock did nothing visible at all, and a Dock that
                    // could not be changed opened Finder with no word why.
                    switch AppLauncher.addToDock(launcher) {
                    case .added:
                        break
                    case .alreadyThere:
                        Self.inform("\(link.name) is already in the Dock",
                                    "Its launcher has been refreshed from the PC.", over: parent)
                    case .failed:
                        // Said first, Finder after: revealed first, Finder came
                        // to the front and the reason was left behind it.
                        Self.inform("Drag \(launcher.deletingPathExtension().lastPathComponent) "
                                        + "to the Dock",
                                    "SolStream couldn't change the Dock on this Mac, so it "
                                        + "will show it in Finder for you to drag there.",
                                    over: parent) {
                            NSWorkspace.shared.activateFileViewerSelecting([launcher])
                        }
                    }
                } catch {
                    Log.error("[launcher] could not make one for \"\(link.name)\": \(error)")
                    Self.inform("Couldn't add \(link.name) to the Dock",
                                error.localizedDescription, over: parent)
                }
            }
        }
        agent.icon(path: path, size: 256) { shortcutIcon in
            guard shortcutIcon == nil else { return made(shortcutIcon) }
            fromWindow(made)
        }
    }

    private static func inform(_ message: String, _ detail: String, over parent: NSWindow?,
                               then done: (() -> Void)? = nil) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        // A sheet on a window still on screen: the picker can have been put
        // away while the icon was fetched, and a sheet on it would never show.
        if let parent, parent.isVisible {
            alert.beginSheetModal(for: parent) { _ in done?() }
        } else {
            alert.letsTheMacShutDown()
            alert.runModal()
            done?()
        }
    }

    @objc private func addStreamToDock() {
        guard let (link, linked) = dockTarget, let agent else { return }
        // The icon from the window the link was opened for, while it is still
        // streamed; another app's would be the wrong one, and with none the
        // shortcut's own is used.
        addToDock(link, windowID: linked?.remoteWindowID, agent: agent,
                  over: appWindows.first { $0.window?.isKeyWindow == true }?.window)
    }

    /// What Add to Dock adds: the app of the window in front -- or of the
    /// window a dialog in front belongs to -- and that window. With neither
    /// naming one, the app the stream was opened for.
    private var dockTarget: (link: AppLink, window: AppWindow?)? {
        if let front = frontAppWindow {
            let owner = front.ownerID.flatMap { id in appWindows.first { $0.remoteWindowID == id } }
            for candidate in [front, owner].compactMap({ $0 }) {
                if let link = candidate.link { return (link, candidate) }
            }
        }
        guard let streamLink else { return nil }
        return (streamLink, appWindows.first { $0.remoteWindowID == linkedWindowID })
    }

    private func showConnectWindow() {
        // One at a time. Replacing one that was still open dropped its
        // controller and left its window up, with nothing behind its buttons.
        if let connectWindow, connectWindow.isOpen {
            connectWindow.bringToFront()
            return
        }
        let window = ConnectWindow { [weak self] host in
            self?.showPicker(host: host)
        }
        window.onStillWaking = { [weak self] in self?.goOnWaking($0, mayBeWaking: $1) }
        connectWindow = window
        window.show()
    }

    /// Connect to the agent and ask what the host can show.
    ///
    /// This is the ordinary way in: pick one application, get one window. The
    /// agent is consulted before any stream starts, because the encode canvas has
    /// to match the capture display exactly for crops to be pixel-exact.
    /// - Parameter existing: a live connection to carry into the picker rather
    ///   than replacing. Closing a streamed window is not leaving the host, and
    ///   building a second connection to the same agent is what produced the
    ///   spurious "already streaming to another Mac".
    /// - Parameter quietly: see `AppPicker.show`.
    func showPicker(host: String, reusing existing: AgentConnection? = nil,
                    quietly: Bool = false) {
        let agentHost = agentHostOverride ?? host
        let agent = existing ?? newConnection(agentHost)
        // The stream's callbacks must not survive into the picker: they are
        // stored on the connection and it goes on receiving the host's pushes.
        agent.resetCallbacks()
        self.agent = agent
        // Found at another address by the stream it was, as the list came up.
        agent.onMoved = { [weak self, weak agent] address in
            guard let self, let agent, self.agent === agent else { return }
            self.movePicker(to: address, over: agent)
        }

        // Off the PC: the session a stream left the picker in is over.
        // - quitting: the app quits next, and an update waiting for the
        //   stream to close is the quit's to install (`installBeforeQuit`).
        //   Started from here it was only ever begun: the install runs on a
        //   later turn of the main thread, and the quit comes first.
        let leave: (_ quitting: Bool) -> Void = { [weak self] quitting in
            guard let self else { return }
            self.forgetPicker()
            self.agent = nil
            agent.disconnect()
            if self.appWindows.isEmpty, !quitting {
                MainActor.assumeIsolated { Updater.shared.isStreaming = false }
            }
        }
        let picker = AppPicker(host: host, onChoose: { [weak self] choice in
            self?.open(choice: choice, host: host, agent: agent)
        }, onCancel: { [weak self] in
            leave(false)
            guard let self else { return }
            if self.appWindows.isEmpty && !self.testMode {
                self.showConnectWindow()
            }
        })
        // The red button quits rather than going back: Back and Escape already
        // go back to the PC list. With a stream still open somewhere, it only
        // leaves the picker, as before.
        picker.onCloseButton = { [weak self] in
            let quits = self.map { $0.appWindows.isEmpty && !$0.testMode } ?? false
            leave(quits)
            if quits { NSApp.terminate(nil) }
        }
        picker.agent = agent
        picker.onAddToDock = { [weak self, weak agent, weak picker] choice in
            guard let self, let agent else { return }
            var windowID: UInt64?
            if case .running(let window) = choice { windowID = window.id }
            self.addToDock(AppLink.of(choice, host: host, apps: self.pickerApps),
                           windowID: windowID, agent: agent, over: picker?.window)
        }
        picker.onQuit = { [weak self, weak agent, weak picker] window, force in
            guard let self, let agent, let picker else { return }
            self.quitFromPicker(window, force: force, agent: agent, picker: picker)
        }
        self.picker = picker
        pickerHost = host
        showReceiving()
        // The name the Window menu and VoiceOver call the picker by, as the
        // stream's cards call the PC.
        picker.window.title = pcLabel(host)
        showList(picker, quietly)
        MetalView.prepare()     // for the stream that is about to be picked

        // [weak agent] throughout: `agent` stores these closures, so a strong
        // capture makes it retain itself — and pins the picker and its icon
        // cache with it. Delivered on the main thread.
        /// How many states there have been, so that a wait begun in one knows
        /// it has been overtaken, and how many failures in a row.
        var states = 0
        var failures = 0
        agent.onState = { [weak self, weak picker, weak agent] state in
            states += 1
            let current = states
            /// Whether, after a wait, nothing has happened and the person is
            /// still here. A launcher's wake says and tries things itself.
            let stillWaiting: () -> Bool = { [weak self, weak picker] in
                guard let self, let picker else { return false }
                return current == states && self.picker === picker
                    && self.launchWake?.isRunning != true
            }
            switch state {
            case .connecting:
                DispatchQueue.main.asyncAfter(deadline: .now() + FirstConnection.quietAfter) {
                    guard stillWaiting(), let label = self?.pcLabel(host) else { return }
                    picker?.showWaiting(FirstConnection.quiet(label))
                }
            case .failed(let message):
                guard let self else { return }
                failures += 1
                // A first connection was tried once, and doing what its
                // failure said to -- open SolStream on the PC, sign in --
                // changed nothing until Back and Connect.
                if agent?.willReconnect == true {
                    let wait = FirstConnection.retryAfter(failures: failures)
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                        guard stillWaiting() else { return }
                        agent?.retryUnanswered()
                        self.lookAgain(for: agent)
                    }
                }
                let say = { [weak self, weak picker, weak agent] in
                    guard let self, let picker, self.picker === picker else { return }
                    // Asleep, for a launcher: woken, and tried again until it
                    // answers. Each try that fails meanwhile is expected.
                    if self.wakeForLauncher(host: host, agent: agent, picker: picker) {
                        return
                    }
                    if self.launchWake?.isRunning == true {
                        if agent?.willReconnect == true {
                            // Still no answer is the PC still waking; anything
                            // else -- refused, no such name, no route -- is
                            // said, and the tries go on.
                            if agent?.lastFailureMightBeAsleep == true { return }
                        } else {
                            // A refusal no retry can fix -- another Mac
                            // streaming -- ends the wait.
                            self.launchWake?.stop()
                        }
                    }
                    // `explain` already names the host and says what to do.
                    picker.showFailure(message, isConnection: true)
                }
                // The PC may be at another address now, and is being looked
                // for: nothing is said, and nothing woken, until that is over.
                if let movedPC = self.movedPC, movedPC.isRunning {
                    if agent?.willReconnect == true || agent?.answeredByAnotherPC == true {
                        movedPC.onNotFound = { [weak agent] in
                            if agent?.isSessionUp != true { say() }
                        }
                        return
                    }
                    movedPC.stop()
                }
                say()
                // A stream's connection taken over by the picker is tried
                // again too soon for the wait above ever to end, and its PC
                // was left to be found by nobody at a new address.
                if agent?.isReconnecting == true { self.lookAgain(for: agent) }
            case .connected:
                failures = 0
                self?.handedWake = nil
                self?.launchWake?.stop()
                // Another PC's answer, at an address its router handed on, is
                // no reason to stop looking for this one.
                if agent?.answeredByAnotherPC != true { self?.movedPC?.stop() }
                picker?.connectionIsBack(toOpen: self?.pendingOpen != nil)
            case .waiting(let message):
                // The PC answered: it is awake, and saying what it waits on.
                self?.handedWake = nil
                self?.launchWake?.stop()
                self?.movedPC?.stop()
                picker?.showWaiting(message)
            case .needsToken(let host, let rejected):
                self?.handedWake = nil
                // A sheet on the picker the person is already looking at.
                // `report` delivers on the main queue.
                let ask = { [weak self, weak picker, weak agent] in
                    MainActor.assumeIsolated {
                        self?.promptForToken(host: host, rejected: rejected, over: picker?.window,
                                             agent: agent) { message in
                            // Declined: whatever a launcher was waiting to open
                            // is no longer wanted, and must not open, or ask for
                            // the token again, at the next launch.
                            self?.pendingOpen = nil
                            self?.launchWake?.stop()
                            picker?.showFailure(message)
                        }
                    }
                }
                // Not another PC's token while the one wanted may be found.
                if let movedPC = self?.movedPC, movedPC.isRunning,
                   agent?.answeredByAnotherPC == true {
                    movedPC.onNotFound = {
                        guard current == states, self?.picker === picker else { return }
                        ask()
                    }
                    return
                }
                self?.movedPC?.stop()
                ask()
            default:
                break
            }
        }

        // Both lists, then show them together — a half-populated picker that
        // grows under the cursor is worse than a moment's wait. The Start Menu
        // is fetched when the picker opens and then reused: it rarely changes
        // and it is the expensive half, while the host's `windowsChanged` push
        // fires for every window opened or closed anywhere on the PC.
        var cachedApps: [RemoteApp]?
        /// The windows are on show, from this answer or one before it.
        var hasWindows = false
        let fill = ListFill { [weak self, weak agent, weak picker] includeApps, answered in
            // A list put away, or one there is another in place of, asks no
            // more: its connection is a stream's now, or that other list's.
            guard let self, let agent, let picker, self.picker === picker else { return }
            // Down, the PC is asked nothing: held until it is back, the
            // question would come beside the one its greeting asks.
            guard agent.isSessionUp else {
                _ = answered(false)
                return
            }
            // An empty list is asked for again: it is what a failed request
            // gives, and reused, a launcher waiting on its app waited until
            // the next reconnect.
            let reuse = includeApps || cachedApps?.isEmpty == true ? nil : cachedApps
            let show: ([RemoteWindow]?, [RemoteApp]?) -> Void = { [weak self] windows, fresh in
                DispatchQueue.main.async {
                    guard let self, self.picker === picker else { return }
                    // A good list is not replaced by an empty one, which
                    // would list no apps until the next full fill. Kept
                    // first: what is asked next goes by it.
                    if let fresh, !fresh.isEmpty || cachedApps == nil { cachedApps = fresh }
                    let asksAgain = answered(reuse == nil && fresh?.isEmpty == false)
                    // Dropped while it was asked: no answer, not "none". The
                    // reconnect's greeting asks again.
                    guard agent.isSessionUp else { return }
                    guard let windows else {
                        Log.error("[app] \(host) gave no list of its windows")
                        if !asksAgain { picker.fetchIconsSoon() }
                        // Over a list from before, nothing: that one stands.
                        // But an app waiting to open would wait on. Nothing
                        // either while the PC is being asked again, as it is
                        // after a reconnect.
                        if !asksAgain, !hasWindows || picker.isIncomplete
                            || self.pendingOpen != nil {
                            self.listFailed("\(self.pcLabel(host)) didn't send its list of windows "
                                            + "and apps.", on: picker)
                        }
                        return
                    }
                    // Nothing to show yet, and more on its way: still asking.
                    if asksAgain, cachedApps == nil, windows.isEmpty { return }
                    let apps = cachedApps ?? []
                    hasWindows = true
                    picker.present(windows: windows, apps: apps, complete: cachedApps != nil)
                    if cachedApps == nil, !asksAgain {
                        Log.error("[app] \(host) gave no list of its apps")
                        self.listFailed("\(self.pcLabel(host)) didn't send its list of apps.",
                                        on: picker)
                    }
                    self.pickerApps = apps
                    self.openPending(windows: windows, apps: apps, host: host, agent: agent)
                }
            }
            agent.windows { [weak self] windows in
                guard windows != nil, reuse == nil else { return show(windows, reuse) }
                DispatchQueue.main.async {
                    guard let self, self.picker === picker else { return }
                    guard agent.isSessionUp else { return show(windows, nil) }
                    agent.apps { show(windows, $0) }
                }
            }
        }
        // Each greeting is a connection to a PC that is awake: the time to
        // learn how to wake it later. See `WakeOnLAN`.
        agent.onDisplays = { [weak self, weak agent, weak picker] _ in
            // The host sends its displays only once it is satisfied: a token
            // sheet still up over this picker is answering a question nobody
            // is asking any more -- a stored token went through on a
            // reconnect -- and its Cancel would put "needs its pairing token"
            // over a connection that works.
            if let window = picker?.window {
                MainActor.assumeIsolated {
                    if TokenPrompt.withdraw(over: window), self?.tokenPromptParent === window {
                        self?.tokenPromptOpen = false
                        self?.tokenPromptParent = nil
                    }
                }
            }
            picker?.forgetMissingIcons()
            fill(apps: true)
            self?.streamPCSearch?.stop()
            self?.preferredOldAddress = false
            if let agent { WakeOnLAN.learn(from: agent, host: host) }
            if let agent { self?.takeOverFiles(with: agent) }
        }
        agent.onWindowsChanged = { fill(apps: false) }
        agent.onOpenLink = { [weak self] in self?.openLinkFromPC($0) }
        if existing == nil {
            // A new connection: the host says again what blocks it, if anything.
            inputBlockedNow = nil
            inputBlockedShown = false
            inputBlockedShort = nil
            appWindows.forEach { $0.setInputBlocked(nil) }
            keyboardElsewhere(nil)
        }
        agent.onInputBlocked = { [weak self] reason, app in self?.inputBlocked(reason, app: app) }
        agent.onKeyboardElsewhere = { [weak self] in self?.keyboardElsewhere($0) }
        agent.onPushesReset = { [weak self] in self?.resetPushes() }
        agent.onFileOffer = { [weak self, weak agent] id, name, size in
            guard let self, let agent else { return }
            self.receiveFile(FileReceiver.Offer(id: id, name: name, size: size), from: agent)
        }
        refillPicker = { fill(apps: false) }
        picker.onAskAgain = { [weak self, weak agent, weak picker] in
            guard let self, let agent, let picker else { return }
            if agent.isSessionUp { return fill(apps: true) }
            // Its greeting fills the list, if there is to be one.
            if agent.willReconnect {
                picker.showWaiting("Reconnecting to \(self.pcLabel(host))…")
            } else {
                picker.showFailure(Self.openFailedOffline(host: self.pcLabel(host), reconnecting: false,
                                                          lastFailure: agent.lastFailureMessage),
                                   isConnection: true)
            }
        }
        if existing == nil {
            agent.connect()
        } else if agent.isSessionUp {
            // A reused socket produces no second `hello`, so the unprompted
            // `displays` push that normally drives the first fill never comes.
            // Only over one that has greeted: a socket still connecting greets
            // in its own time, and that greeting fills the list.
            fill(apps: true)
        } else if !agent.willReconnect {
            // Refused for good (busy, impersonation) or already closed: nothing
            // is coming, so do not leave the spinner up.
            picker.showFailure(Self.openFailedOffline(host: pcLabel(host), reconnecting: false,
                                                      lastFailure: agent.lastFailureMessage))
        } else {
            lookAgain(for: agent)
        }
        // That last is a connection in its reconnect backoff: the spinner
        // stays, the reconnect's own greeting fills the list, and `onState`
        // puts a real failure on screen. Asking now would get empty lists,
        // which the picker would show as a PC with nothing on it.
    }

    /// Ask for the pairing token over `parent`, or report that there is none.
    @MainActor
    private func promptForToken(host: String, rejected: Bool, over parent: NSWindow?,
                                agent: AgentConnection?,
                                onRefused: @escaping (String) -> Void) {
        // One sheet at a time. A host drops a connection left waiting for a
        // token after two minutes, and its reconnect asks again: a second sheet
        // queued behind the first, and closing it after the first had paired
        // put "needs its pairing token" over a connection that was working.
        // But only while that sheet is still to be seen: its window closed or
        // hidden under it -- Disconnect, a launcher for another PC, Switch
        // App -- ends nothing, and a sheet that was never finished would
        // otherwise stop every later one, for any PC, until a restart.
        if tokenPromptOpen, let shown = tokenPromptParent, shown.isVisible,
           shown.attachedSheet != nil {
            return
        }
        tokenPromptOpen = true
        tokenPromptParent = parent
        TokenPrompt.present(host: host, rejected: rejected, over: parent) { [weak self] token in
            self?.tokenPromptOpen = false
            self?.tokenPromptParent = nil
            guard let token else {
                let message = "\(host) needs its pairing token. It's on SolStream's window "
                    + "on the PC, under \u{201C}Pairing token\u{201D}. Connect again to enter it."
                // Cancelled, not a sheet with no window to go on: the
                // connection is told, or its next reconnect asks again.
                if parent != nil { agent?.declineToken(saying: message) }
                onRefused(message)
                return
            }
            agent?.supplyToken(token)
        }
    }

    /// For the command-line paths, which have no window to ask in.
    private static func logAgentState(_ state: AgentConnection.State) {
        switch state {
        case .failed(let message):
            Log.error("[app] \(message)")
        case .waiting(let message):
            Log.info("[app] \(message)")
        case .needsToken(let host, _):
            Log.error("[app] \(host) needs a pairing token. It is on SolStream's own window "
                      + "on that PC, under \"Pairing token\"; start SolStream here once with "
                      + "--agent-token <token>.")
        default:
            break
        }
    }

    /// The picker's launch path without the picker, for `--launch` and tests.
    private func startLaunching(host: String, agentHost: String, matching query: String) {
        MetalView.prepare()
        let agent = AgentConnection(host: agentHost)
        self.agent = agent
        agent.onState = Self.logAgentState
        agent.onDisplays = { [weak self, weak agent] _ in
            guard let agent else { return }
            // Once only. The host greets EVERY connection with `displays`,
            // including the one after a reconnect, and this is the entry point
            // to the whole open flow. Cleared before the work: `apps` is a
            // round trip and a second push can land inside it.
            agent.onDisplays = nil
            agent.apps { apps in
                guard let match = apps?.first(where: {
                    $0.name.localizedCaseInsensitiveContains(query)
                }) else {
                    Log.error("[app] no installed application matched \"\(query)\"")
                    return
                }
                Log.info("[app] launching \"\(match.name)\"")
                DispatchQueue.main.async { [weak self] in
                    self?.open(choice: .launch(match), host: host, agent: agent)
                }
            }
        }
        agent.connect()
    }

    private func open(choice: AppPicker.Choice, host: String, agent: AgentConnection) {
        openingLink = AppLink.of(choice, host: host, apps: pickerApps)
        // For what Try Again opens alone; `openPending` sets it again.
        comingBack = []
        switch choice {
        case .running(let window):
            attach(window, host: host, agent: agent)

        case .launch(let app):
            // If it is already open, attach to it instead of starting it.
            //
            // Launching an application that is already running usually produces
            // no new window — it raises the one it has, or opens a tab in it — so
            // the host waits out its whole launch timeout before giving up, and
            // the Mac then attaches anyway. That is around 25 seconds of
            // "Starting…" to reach the same place. Checking first makes it
            // instant, and picking an application that is already running is a
            // request to see it, not to start a second copy. Only a window
            // that is surely its own, though, or the one that could be; see
            // `LaunchMatch`.
            picker?.showBusy("Opening \(app.name) on \(pcLabel(host))…")
            agent.windows { [weak self] windows in
                DispatchQueue.main.async {
                    guard let self else { return }
                    // Not launched on no answer: open already, it would be a
                    // second copy.
                    guard let windows else {
                        return self.failOpen(Self.noWindowList(host: self.pcLabel(host)), for: agent)
                    }
                    if let existing = LaunchMatch.existing(app.name, path: app.path, in: windows,
                                                           installed: self.pickerApps) {
                        Log.info("[app] \"\(app.name)\" is already open; attaching to "
                                 + "\"\(existing.title)\"")
                        self.attach(existing, host: host, agent: agent)
                        return
                    }
                    self.launch(app: app, host: host, agent: agent,
                                knownPIDs: Set(windows.map(\.pid)))
                }
            }
        }
    }

    /// Whether an open under way on `agent` is still wanted.
    ///
    /// An open is a chain of round trips to the PC, each answered later, and
    /// the picker it reports to can have been replaced meanwhile -- by a
    /// launcher clicked for another PC, or Disconnect. Every step checks that
    /// its connection is still the one in use before it touches the picker
    /// or goes on, so the old PC's progress, failure or stream never lands
    /// on the new one's picker.
    private func isCurrent(_ agent: AgentConnection) -> Bool {
        guard self.agent === agent else {
            Log.info("[app] dropping an open on a connection that has since been left")
            return false
        }
        return true
    }

    /// Start `app` on the PC and open the window it shows: on a stream of its
    /// own from the picker, or, given `opened`, however that says -- Add App
    /// adds it to the stream running. `busy` and `failed` say how it is going
    /// on the picker unless given.
    private func launch(app: RemoteApp, host: String, agent: AgentConnection,
                        knownPIDs: Set<Int>, streamed: Set<UInt64> = [],
                        busy: ((String) -> Void)? = nil,
                        opened: ((RemoteWindow) -> Void)? = nil,
                        failed: ((String) -> Void)? = nil) {
        guard isCurrent(agent) else { return }
        let opened = opened ?? { [weak self] in self?.attach($0, host: host, agent: agent) }
        let failed = failed ?? { [weak self] in self?.failOpen($0, for: agent) }
        let starting = "Starting \(app.name) on \(pcLabel(host))…"
        if let busy { busy(starting) } else { picker?.showBusy(starting) }
        agent.launch(path: app.path) { [weak self] id, trouble in
            DispatchQueue.main.async {
                guard let self else { return }
                if let trouble {
                    // Nothing to look for: no window can have come of it yet.
                    failed(Self.launchTroubleText(trouble, app: app.name, host: self.pcLabel(host)))
                    return
                }
                guard let id else {
                    // Still not necessarily a failure: an application can open its
                    // window under a title that does not contain the name we
                    // matched on before launching, so try once more now.
                    agent.windows { windows in
                        DispatchQueue.main.async {
                            guard let windows else {
                                return failed(Self.noWindowList(host: self.pcLabel(host)))
                            }
                            guard let existing = LaunchMatch.afterLaunch(
                                app.name, path: app.path, in: windows, knownPIDs: knownPIDs,
                                streamed: streamed) else {
                                failed("\(app.name) didn't open a window. If it opened on the PC's own "
                                       + "screen, pick its Open window row; otherwise try again.")
                                return
                            }
                            Log.info("[app] \"\(app.name)\" was already open; "
                                     + "attaching to \"\(existing.title)\"")
                            opened(existing)
                        }
                    }
                    return
                }
                // Re-enumerate rather than trusting the launch reply: the window
                // list carries the title and caption geometry the stream window
                // needs, and the app may have retitled itself in the moment since
                // it appeared.
                agent.windows { windows in
                    DispatchQueue.main.async {
                        guard let windows else {
                            return failed(Self.noWindowList(host: self.pcLabel(host)))
                        }
                        guard let target = windows.first(where: { $0.id == id }) else {
                            failed("\(app.name) closed its first window, a splash or "
                                   + "update screen. Once it's ready, pick it from the open "
                                   + "windows.")
                            return
                        }
                        opened(target)
                    }
                }
            }
        }
    }

    /// What an open says when the PC does not tell which windows are open.
    private static func noWindowList(host: String) -> String {
        "\(host) didn't say which windows are open. Try again."
    }

    /// Says on the picker, still up, why there is no stream to look at.
    private func failOpen(_ message: String, for agent: AgentConnection) {
        guard isCurrent(agent) else { return }
        picker?.clearBusy()
        // The list was held while the open ran; what opened or closed on the
        // PC meanwhile is shown now, not at its next change.
        if agent.isConnected {
            refillPicker?()
            picker?.showFailure(message)
        } else {
            // With no connection every request fails at once, and the open's
            // own words -- restart SolStream on the PC, the app opened no
            // window -- blamed the PC or the app for a dropped connection.
            picker?.showFailure(Self.openFailedOffline(host: pcLabel(agent.hostName),
                                                       reconnecting: agent.willReconnect,
                                                       lastFailure: agent.lastFailureMessage),
                                isConnection: true)
        }
    }

    /// What a launch held up by Windows' administrator prompt says.
    static func launchTroubleText(_ trouble: AgentConnection.LaunchTrouble, app: String,
                                  host: String) -> String {
        switch trouble {
        case .needsApproval:
            // Not "try again": once approved the app is already running, and a
            // second launch of one that needs administrator rights asks again.
            return "\(app) is waiting for an answer on \(host)'s own screen, usually "
                + "Windows asking for administrator permission, which can't be given from "
                + "here. Answer it at the PC, then pick \(app)'s Open window row. To avoid "
                + "this, turn off \u{201C}Run as administrator\u{201D} for the app on the PC."
        case .declined:
            return "\(app) needs administrator permission and \(host) declined. Open it again "
                + "and choose Yes on the PC."
        case .missing:
            // Not "uninstalled": a game on a drive that isn't plugged in, or
            // a network share that is down, looks the same from here.
            return "\(app) can't be found on \(host). It may have been uninstalled or moved, "
                + "or be on a drive that isn't connected. Choose another app, or check the PC."
        case .refused:
            return "Windows wouldn't start \(app) on \(host). Open it on the PC once to see "
                + "why, then try again."
        }
    }

    /// What to say when the PC agreed to stream but its picture would not
    /// start. Its reason is written for the log -- "the hardware HEVC encoder
    /// would not open at 4096x2560" -- so it is read for what to do, not shown.
    static func startTroubleText(_ reason: String?, host: String) -> String {
        let why = (reason ?? "").lowercased()
        if why.contains("graphics.capture is not available") {
            return "\(host)'s Windows can't capture apps. Update Windows on the PC, then open "
                + "the app again."
        }
        if why.contains("media feature pack") {
            return "\(host)'s Windows is missing the Media Feature Pack. On the PC, add it in "
                + "Settings under Optional features, restart the PC, then open the app again."
        }
        if why.contains("window could not be captured") {
            return "\(host) couldn't capture the app's window. Check it's still open and the PC "
                + "is unlocked, then open the app again."
        }
        if why.contains("could not be captured") || why.contains("nothing was ever captured") {
            return "\(host) couldn't capture the picture. Check the PC is unlocked with its "
                + "screen on, then open the app again."
        }
        if why.contains("encoder") {
            // HEVC that will not open falls back to H.264 on the PC before
            // it answers, so H.264 is worth saying only while HEVC failed.
            return why.contains("hevc")
                ? "The PC's graphics card couldn't encode HEVC. Choose H.264 in Settings, then "
                    + "open the app again."
                : "The PC's graphics card couldn't start encoding. Close anything recording "
                    + "on the PC, then open the app again."
        }
        // Not a bare "port": "the media keys would not import" has one.
        if why.contains("udp port") || why.contains("is taken") {
            return "Another program on \(host) is using SolStream's port. Restart the PC, then "
                + "connect again."
        }
        return "\(host) couldn't start the picture. Restart SolStream on the PC, then open the "
            + "app again."
    }

    /// What a failed open says when the connection is what failed.
    /// - Parameter lastFailure: what ended a connection that will not come
    ///   back, said again: shown a moment before, on a screen that has gone,
    ///   it is the one thing that says whether connecting again can help --
    ///   it cannot while another Mac is streaming.
    static func openFailedOffline(host: String, reconnecting: Bool,
                                  lastFailure: String? = nil) -> String {
        if reconnecting {
            return "The connection to \(host) dropped. SolStream is reconnecting; "
                + "try again once the list refreshes."
        }
        if let lastFailure, !lastFailure.isEmpty { return lastFailure }
        return "The connection to \(host) ended. Choose Back, then connect again."
    }

    /// Stream one window, keeping the picker up until there is one to look at.
    ///
    /// The picker is closed in `presentApps`, as a window is about to appear, so
    /// every failure on the way — no display, a refused or dead media session —
    /// puts its reason on the picker the person is still looking at.
    private func attach(_ window: RemoteWindow, host: String, agent: AgentConnection) {
        guard isCurrent(agent) else { return }
        picker?.showBusy("Opening \(window.title) on \(pcLabel(host))…")
        start(host: host, agent: agent, targets: [window])
    }

    /// NVENC's H.264 maximum, and now a number both ends have to agree on.
    ///
    /// Above it the handshake succeeds and no frame ever arrives, with the
    /// reason only in the host's own log — and a 16" MacBook Pro at More Space
    /// asks for 4112x2658, so this is reachable with ordinary hardware rather
    /// than a pathological setup. Every request the Mac sends is clamped to it,
    /// and the host clamps to the same figure -- per axis, which a request
    /// already inside it leaves alone -- so the two arrive at the same canvas
    /// rather than at two that merely resemble each other.
    private static let encoderLimit = 4096

    ///
    /// Both sides by the same factor, so a canvas keeps the display's shape:
    /// clamped each on its own, a 5120x1440 ultrawide became 4096x1440, and
    /// every crop of it came out narrower than its window -- drawn squeezed
    /// between bars. Even, as the encoder wants it.
    static func clampedToEncoder(width: Int, height: Int) -> (width: Int, height: Int) {
        guard width > encoderLimit || height > encoderLimit, width > 0, height > 0 else {
            return (width, height)
        }
        let scale = min(Double(encoderLimit) / Double(width), Double(encoderLimit) / Double(height))
        func even(_ value: Int) -> Int { max(2, Int((Double(value) * scale).rounded(.down)) & ~1) }
        return (even(width), even(height))
    }

    /// How many of the PC's pixels a full-screen window on this Mac shows; see
    /// `AppWindow.pixelsPerPoint`.
    /// - Parameter screen: the one the app is to be shown on.
    private static func screenPixels(of display: RemoteDisplay,
                                     on screen: NSScreen? = .main) -> (width: Int, height: Int)? {
        guard let screen else { return nil }
        let scale = AppWindow.pixelsPerPoint(backing: screen.backingScaleFactor,
                                             isVirtual: display.isVirtual)
        return (Int((screen.frame.width * scale).rounded()),
                Int((screen.frame.height * scale).rounded()))
    }

    /// The canvas this Mac wants the host to render at: anything larger is
    /// bitrate spent on pixels that get thrown away and anything smaller is
    /// upscaled. Clamped to the encoder's maximum.
    private static func desiredCanvas(for display: RemoteDisplay, on screen: NSScreen?) -> CGSize? {
        guard let pixels = screenPixels(of: display, on: screen) else { return nil }
        let clamped = clampedToEncoder(width: pixels.width, height: pixels.height)
        return CGSize(width: clamped.width, height: clamped.height)
    }

    /// Resolve the capture display, size it to this Mac, then open the windows.
    ///
    /// The displays are asked for again first. The connection outlives each
    /// visit to the picker, and the list from its greeting never saw a virtual
    /// display set up on the PC since -- so the Mac went on warning that there
    /// was none, and streaming the real monitor. A plain request, which every
    /// host answers; failing that, the list already held.
    private func start(host: String, agent: AgentConnection, targets: [RemoteWindow]) {
        agent.refreshDisplays { [weak self] displays in
            DispatchQueue.main.async {
                self?.start(host: host, agent: agent, targets: targets,
                            displays: Self.displaysToUse(answer: displays, held: agent.displays))
            }
        }
    }

    /// The capture display after a canvas change: as the PC lists it now, or,
    /// with no listing to go on, at the size the canvas reply said it set --
    /// never at its old size, which every crop would then be worked out from.
    static func resizedCapture(_ capture: RemoteDisplay, listed: [RemoteDisplay]?,
                               achieved: CGSize?) -> RemoteDisplay {
        if let listed = listed?.first(where: { $0.name == capture.name }) { return listed }
        guard let achieved else { return capture }
        return capture.resized(width: Int(achieved.width), height: Int(achieved.height))
    }

    /// The displays to pick from: the PC's answer when it gave one, even an
    /// empty one, and the list already held only when there was no answer.
    static func displaysToUse(answer: [RemoteDisplay]?, held: [RemoteDisplay]) -> [RemoteDisplay] {
        answer ?? held
    }

    private func start(host: String, agent: AgentConnection, targets: [RemoteWindow],
                       displays: [RemoteDisplay]) {
        guard isCurrent(agent) else { return }
        guard let capture = Self.selectDisplay(from: displays, preferring: displayQuery) else {
            Log.error("[app] host reported no displays")
            failOpen("\(pcLabel(host)) didn't offer a screen to capture. Check someone is signed in to "
                     + "Windows on the PC, then try again.", for: agent)
            return
        }
        Self.logCapture(capture)
        // Only ever resize a virtual display. A physical monitor is somebody's
        // actual screen, and changing its mode to suit a remote client would be
        // rude at best.
        let shownOn = openingLink
            .flatMap { StreamPlaces.place(for: StreamPlaces.key(for: $0), or: StreamPlaces.otherKeys(for: $0)) }
            .flatMap { StreamPlaces.screen(of: $0, among: NSScreen.screens.map(\.visibleFrame)) }
            .map { NSScreen.screens[$0] } ?? NSScreen.main
        guard capture.isVirtual, let wanted = Self.desiredCanvas(for: capture, on: shownOn),
              Int(wanted.width) != capture.width || Int(wanted.height) != capture.height else {
            openApps(host: host, agent: agent, targets: targets,
                     display: capture, config: baseConfig)
            return
        }

        Log.info("[app] asking the host to render at \(Int(wanted.width))x\(Int(wanted.height))")
        agent.setCanvas(display: capture.name,
                        width: Int(wanted.width), height: Int(wanted.height)) { [weak self] achieved in
            guard let self else { return }
            guard achieved != nil else {
                Log.info("[app] host kept \(capture.width)x\(capture.height)")
                DispatchQueue.main.async {
                    self.openApps(host: host, agent: agent, targets: targets,
                                  display: capture, config: self.baseConfig)
                }
                return
            }
            // Re-enumerate rather than patching the size in: a mode change can move
            // the display's origin too, and every tile is expressed in
            // virtual-desktop coordinates.
            agent.refreshDisplays { displays in
                DispatchQueue.main.async {
                    let updated = Self.resizedCapture(capture, listed: displays, achieved: achieved)
                    Log.info("[app] host now rendering at \(updated.width)x\(updated.height) "
                             + "@ \(updated.x),\(updated.y)"
                             + (displays?.contains { $0.name == capture.name } == true
                                ? "" : " (not listed again; the size it said it set)"))
                    self.openApps(host: host, agent: agent, targets: targets,
                                  display: updated, config: self.baseConfig)
                }
            }
        }
    }

    private static func logCapture(_ capture: RemoteDisplay) {
        Log.info("[app] capture display \(capture.name) "
                 + "\(capture.width)x\(capture.height) @ \(capture.x),\(capture.y) "
                 + "[\(capture.adapter)]\(capture.isVirtual ? " virtual" : "")")
    }

    /// Stream one or more Windows applications, each in its own native window.
    ///
    /// The agent is consulted BEFORE the stream launches, because the encode
    /// canvas has to match the capture display exactly: when it does, the
    /// scale factor is 1.0 and every crop is pixel-exact rather than resampled.
    private func startSingleApp(host: String, agentHost: String, matching query: String) {
        MetalView.prepare()
        let queries = query.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }

        let agent = AgentConnection(host: agentHost)
        self.agent = agent
        agent.onState = Self.logAgentState

        agent.onDisplays = { [weak self, weak agent] displays in
            guard let self, let agent,
                  let capture = Self.selectDisplay(from: displays,
                                                   preferring: self.displayQuery) else {
                Log.error("[app] host reported no displays")
                return
            }
            // Once only — see `startLaunching`. Cleared after the guard, so a
            // push that carried no usable display still leaves a way in.
            agent.onDisplays = nil
            Self.logCapture(capture)

            agent.windows { [weak self] windows in
                guard let self else { return }
                let windows = windows ?? []
                let targets = queries.compactMap { needle in
                    windows.first { $0.title.localizedCaseInsensitiveContains(needle) }
                }
                guard !targets.isEmpty else {
                    Log.error("[app] nothing matched \(queries). Candidates:")
                    // With geometry. "nothing matched" and "matched something
                    // the wrong size" are different problems, and the second one
                    // is invisible without this.
                    for window in windows {
                        Log.error("[app]   \(window.title) "
                                  + "[\(window.x),\(window.y) \(window.width)x\(window.height)]")
                    }
                    return
                }
                DispatchQueue.main.async {
                    self.openApps(host: host, agent: agent, targets: targets,
                                  display: capture, config: self.baseConfig)
                }
            }
        }

        agent.connect()
    }

    /// Get permission before streaming a real monitor, because the crop the user
    /// is shown is not the boundary of what leaves the host.
    ///
    /// Returns true when the session may go ahead: always on a virtual display,
    /// and on a real one only if the person at this Mac said so having been told
    /// what it means. `isVirtual` is the right test rather than `isCaptured` —
    /// `isCaptured` says the host is encoding this display, which is true in
    /// exactly the case being warned about; what makes a display safe to encode
    /// whole is that no ordinary window can be on it.
    ///
    /// Not a silent downgrade to something safer, either. Refusing outright
    /// would make SolStream useless on every PC without the display driver, and
    /// quietly streaming a different display would mean the crops come out of
    /// the wrong pixels — so the choice is put to the person whose desktop it is.
    private func confirmWholeDisplayCapture(host: String, display: RemoteDisplay,
                                            targets: [RemoteWindow]) -> Bool {
        guard !display.isVirtual else { return true }

        let names = targets.map { $0.title }.joined(separator: ", ")
        Log.error("[app] \(display.name) [\(display.adapter)] is a real monitor, not a "
                  + "virtual display. The stream carries the whole of it, so everything "
                  + "on that monitor is sent and not just \(names).")

        // The test paths never see the alert, and must not: they drive the app
        // from the command line and photograph it on a timer, and `runModal`
        // stops that timer ever firing — the run would hang rather than fail.
        // The log line above is the whole of the warning there.
        guard !testMode else { return true }

        let proceed = Self.wholeDisplayAlert(pc: pcLabel(host), names: names).runModal()
            == .alertSecondButtonReturn
        Log.info("[app] whole-monitor capture was \(proceed ? "accepted" : "refused")")
        return proceed
    }

    static func wholeDisplayAlert(pc: String, names: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .critical
        // Not `display.name`, which is Windows' device name, \\.\DISPLAY1.
        alert.messageText = "Streaming this would send everything on \(pc)'s monitor"
        alert.informativeText = """
            You see only \(names), but the whole monitor crosses the network, with any \
            window that opens on it while you're connected.

            To send just the app, set up the virtual display in SolStream on \(pc).
            """
        // "Don't Stream" first, so it is the default and Return is the safe
        // answer to a question about somebody's desktop.
        alert.addButton(withTitle: "Don't Stream")
        alert.addButton(withTitle: "Stream the Whole Monitor")
        alert.letsTheMacShutDown()
        return alert
    }

    /// Lay the chosen windows out side by side on the capture display, then open
    /// one native window per app over a single shared stream.
    /// Not private, for the tests.
    func openApps(host: String, agent: AgentConnection,
                  targets: [RemoteWindow], display: RemoteDisplay,
                  config baseConfig: StreamConfig) {
        guard isCurrent(agent) else { return }
        // The host encodes the whole display and each window shows a crop, so
        // on a real monitor everything on it is sent; asked before any of it is.
        guard confirmWholeDisplayCapture(host: host, display: display, targets: targets) else {
            failOpen("Nothing was streamed. Set up SolStream's virtual display on \(pcLabel(host)) "
                     + "to send one app on its own.",
                     for: agent)
            return
        }

        // What the Settings window chose, under whatever the command line set,
        // for the way to the PC there is now: the list may have moved with it.
        var config = StreamSettings.shared.apply(to: baseConfig, host: route(pickerHost ?? host),
                                                 overrides: QualityPill.commandLineOverrides)
        Log.info("[stream] \(Self.describe(config))")
        // The encode canvas matches the capture display, which makes the scale
        // factor 1.0 and every crop pixel-exact. Fixed for the session: the
        // encoder's output type is set once, so changing it means a new encoder
        // and a new parameter set. Resizing a window therefore resizes the
        // WINDOW within a fixed canvas — no mode change, no reconnect, no black
        // frame.
        // Clamped to the encoder's maximum; see `encoderLimit`.
        (config.width, config.height) = Self.clampedToEncoder(width: display.width,
                                                              height: display.height)
        if config.width != display.width || config.height != display.height {
            Log.info("[canvas] capture display is \(display.width)x\(display.height); "
                     + "clamped to \(config.width)x\(config.height) for the encoder")
        }

        Self.reportIdealCanvas(display: display)

        // The media session is agreed on the agent channel, which has already
        // authenticated both ends, before any window is shown — so the only
        // thing that can fail here is the host declining to capture.
        Task { @MainActor [weak self] in
            // Left while the question about the monitor was up, or since:
            // whatever left it has said there is no stream, and updates would
            // wait for ever for this one to end.
            guard let self, self.isCurrent(agent) else { return }
            var request = AgentConnection.MediaRequest(
                display: display.name,
                fps: config.frameRate,
                bitrate: config.bitrateKbps * 1000,
                audio: config.audio,
                audioEncoding: config.audioEncoding,
                audioSource: config.audioSource,
                videoCodecs: config.videoCodecs)
            // The canvas, said out loud: it is the size every crop is expressed
            // in, so the host must encode exactly this and not the raw source.
            request.width = config.width
            request.height = config.height
            // The negotiation is the start of the stream: an install that
            // finishes during it must not quit the app halfway through, with
            // no session yet for quitting to close. Set back on each way out
            // that ends without a window; `presentApps` keeps it set.
            // Put back as it was on a way out with no window: at the picker when
            // this open came from the picker a stream was switched away from,
            // which is the same session (see `endStream`).
            let sessionBefore = Updater.shared.session
            Updater.shared.session = .streaming
            guard let media = await agent.openMediaSession(request) else {
                // Only for the connection still in use: one left meanwhile
                // has had the flag set by whatever left it.
                if self.isCurrent(agent) { Updater.shared.session = sessionBefore }
                Log.error("[app] \(host) refused the media session")
                self.failOpen("\(self.pcLabel(host)) didn't start streaming. Try again; if it keeps happening, "
                              + "restart SolStream on the PC.", for: agent)
                return
            }
            guard media.streaming else {
                if self.isCurrent(agent) { Updater.shared.session = sessionBefore }
                Log.error("[app] \(host) agreed keys but did not start: "
                          + (media.message ?? "no reason given"))
                self.failOpen(Self.startTroubleText(media.message, host: self.pcLabel(host)), for: agent)
                return
            }
            // Agreed with a PC that has since been left: its connection is
            // gone, and the PC ends the stream with it.
            guard self.isCurrent(agent) else {
                // Left while the PC answered: whatever left it set the flag,
                // and a newer open may have set its own.
                return
            }
            self.mediaRequest = request
            self.presentApps(host: host, agent: agent, targets: targets,
                             display: display, config: config, media: media)
        }
    }

    /// The list gives way to the stream of what was being opened in it.
    /// - Parameter asked: where the PC was when the app was clicked.
    /// - Returns: where it is by now, which is where it is streamed from: the
    ///   list may have moved with it since. See `movePicker`.
    func leaveListForStream(from asked: String) -> String {
        let host = pickerHost ?? asked
        openingLink?.host = host
        // The host has agreed to stream and windows are about to be shown, so
        // the picker has done its job. It was kept open all the way through the
        // negotiation so that a refusal had somewhere to be said; see `attach`.
        picker?.close()
        // With it, a launcher's request still waiting: this open beat it.
        forgetPicker()
        streamHost = host
        streamLink = openingLink
        bringingBack = comingBack
        comingBack = []
        isBringingBack = false
        bringBackTries = 0
        // The last app streamed this run, for the Dock menu's Reopen: what
        // is remembered at quit is the previous run's.
        if let opening = openingLink { lastStreamed = opening }
        // A stream after Forget Paired PCs is a pairing made again: what it
        // streams is worth reopening.
        forgotPairings = false
        openingLink = nil
        return host
    }

    private func presentApps(host: String, agent: AgentConnection, targets: [RemoteWindow],
                             display: RemoteDisplay, config: StreamConfig,
                             media: AgentConnection.MediaSession) {
        let host = leaveListForStream(from: host)
        // The picker's refresh goes with it. Left installed, every window the
        // host opened or closed during the stream — and every reconnect's
        // greeting — re-enumerated windows and the Start Menu for a picker
        // nobody can see. Returning to the picker installs them again.
        agent.onDisplays = nil
        agent.onWindowsChanged = nil

        // Only while something is actually streamed, and Mac-to-PC only while
        // one of these windows has the keyboard: copying a password in another
        // application must not send it to the PC. Built whatever Settings says,
        // and started only if it says so, so that turning sync on mid-stream
        // has a bridge to start; see `applyClipboardSetting`.
        let bridge = ClipboardBridge(agent: agent) { [weak self] in
            self?.appWindows.contains { $0.hasKeyboard } ?? false
        }
        clipboard = bridge
        bridge.onPictureTooLarge = { [weak self] in
            self?.appWindows.first { $0.hasKeyboard }?
                .tell(ClipboardBridge.pictureTooLargeNote)
        }
        bridge.onFilesCopied = { [weak self] note in
            // Not over a send's progress: the files being copied may be the
            // ones on their way, and the send says what became of them.
            guard !AppWindow.isSendingFiles else { return }
            self?.appWindows.first { $0.hasKeyboard }?.tell(note)
        }
        bridge.onTextCut = { [weak self] note in
            guard let self else { return }
            self.frontAppWindow?
                .tell(note)
        }
        if StreamSettings.shared.syncsClipboard {
            bridge.start(resuming: false)
        } else {
            bridge.forgetHandledCopies()
            Log.info("[clipboard] sync is off in Settings")
        }

        let session = StreamSession(host: host, config: config, session: media)
        session.retryReopensApp = streamLink != nil
        self.session = session
        streamsOpened += 1
        hiddenRate = HiddenRate()
        // The sound output keeps the Mac awake by itself, silent or not: let
        // go of with the display, and not before, so nobody listening waits
        // for a slow headset to start again.
        stayAwake.onChange = { [weak self] held in self?.session?.soundMayRest = !held }
        stayAwake.hold()
        streamConfig = config
        streamDisplay = display
        mediaRecoveryAttempts = 0
        mediaRestarts = []
        streamEnded = false
        pictureLive = false
        // No archive downloads and nothing installs while this is set; see
        // Updater.
        MainActor.assumeIsolated { Updater.shared.session = .streaming }

        let tiles = Self.tileLayout(count: targets.count, on: display)
        // The window this stream was opened for, while it is open: what Try
        // Again and Add to Dock mean when there are others beside it.
        linkedWindowID = streamLink == nil ? nil : targets.first?.id

        for (index, target) in targets.enumerated() {
            // The tiles of the windows still to come count as taken: each
            // window is placed as it is made, and the first one, with nothing
            // beside it yet, would otherwise be placed over the others' tiles.
            unopenedTiles = Array(tiles.dropFirst(index + 1))
            addAppWindow(target: target, tile: tiles[index],
                         link: target.id == linkedWindowID ? streamLink : nil)
        }
        unopenedTiles = []

        // Once per PC while SolStream runs, on the window opened last, which
        // is the one in front: a reminder on every window would be nagging,
        // and the log keeps it either way. Not over the input-blocked note,
        // which matters more now; the next open says it instead.
        if inputBlockedNow == nil, let note = session.outdatedHostNote,
           let front = appWindows.last,
           toldOutdatedHosts.insert(AppLink.hostKey(host)).inserted {
            front.tell(note, for: 12)
        }

        wire(session, host: host, agent: agent)

        // The host pushes this whenever its cursor changes shape. Applied to
        // every window: the cursor is global to the host, and only the one the
        // pointer is actually over can show it anyway.
        agent.onCursorShape = { [weak self, weak agent] shape in
            let reportsHidden = agent?.cursorReportsHidden ?? false
            self?.appWindows.forEach { $0.hostCursorChanged(shape, reportsHidden: reportsHidden) }
        }

        // Closing the application on the Windows side ends the stream, without
        // waiting for the poll to catch up. Closing the last
        // window stops the session and returns to the picker, which is the same
        // path as closing it from this end — quitting one application is not a
        // reason to disconnect from the host.
        agent.onWindowClosed = { [weak self] id in
            guard let self else { return }
            self.missedOpens.closed(id)
            if let appWindow = self.appWindows.first(where: { $0.remoteWindowID == id }) {
                appWindow.hostWindowClosed(noticedBy: "pushed by the host")
            } else if let dialog = self.appWindows.lazy.compactMap({ $0.ownedWindow(id: id) }).first {
                // A dialog shown over its window, which the PC does not hold.
                dialog.hostWindowClosed(noticedBy: "pushed by the host")
            } else if self.appWindows.contains(where: { $0.forgetDeferred(id: id) }) {
                Log.info("[follow] window \(id), held until its window came back from the "
                         + "Dock, closed on the PC")
            }
        }

        // A window the streamed application opened -- a dialog, or a sign-in
        // page the Mac's click brought up -- appears here by itself. Set for
        // the stream, here with the rest: the connection carries it through a
        // reconnect and a restarted picture, and the picker's `resetCallbacks`
        // takes it away.
        agent.onWindowOpened = { [weak self, weak agent] opened in
            guard let self, let agent else { return }
            self.follow(opened, agent: agent)
        }

        agent.onOpenLink = { [weak self] in self?.openLinkFromPC($0) }
        agent.onInputBlocked = { [weak self] reason, app in self?.inputBlocked(reason, app: app) }
        agent.onKeyboardElsewhere = { [weak self] in self?.keyboardElsewhere($0) }
        agent.onPushesReset = { [weak self] in self?.resetPushes() }
        agent.onFileOffer = { [weak self, weak agent] id, name, size in
            guard let self, let agent else { return }
            self.receiveFile(FileReceiver.Offer(id: id, name: name, size: size), from: agent)
        }
        agent.onWindowTitle = { [weak self] id, title in
            self?.appWindows.first { $0.remoteWindowID == id }?.hostTitleChanged(title)
        }
        agent.onAttention = { [weak self] id in
            self?.appWindows.first { $0.remoteWindowID == id }?.hostAskedForAttention()
        }
        agent.onFullScreen = { [weak self] id, on in
            self?.appWindows.first { $0.remoteWindowID == id }?.hostFullScreenChanged(on)
        }

        agent.onResized = { [weak self] id, size in
            self?.appWindows.first { $0.remoteWindowID == id }?.hostResizedItself(to: size)
        }

        agent.onDisplaysChanged = { [weak self, weak agent] in
            guard let self, let agent else { return }
            self.checkDisplay(host: self.streamHost ?? host, agent: agent)
        }

        // Named in the title bar of the window it is covering, not broadcast:
        // with two windows open, only one of them may be behind a dialog.
        agent.onOccluded = { [weak self] id, name in
            self?.appWindows.first { $0.remoteWindowID == id }?
                .setOccludedBy(name.isEmpty ? nil : name)
        }

        // The picker's state handler went with it; a stream needs its own. A
        // token the host stops accepting is asked for over the windows, and a
        // refusal no retry can fix is said rather than waited on.
        connectionLostShown = false
        reconnectTrouble.cameBack()
        agent.onState = { [weak self, weak agent] state in
            guard let self else { return }
            // Add App's list as well, which can lie over the window that says so.
            switch state {
            case .failed, .waiting:
                if let picker = self.addPicker, let agent { self.sayOffline(on: picker, agent: agent) }
            default: break
            }
            switch state {
            case .needsToken(let host, let rejected):
                let parent = self.frontAppWindow?.window
                MainActor.assumeIsolated {
                    self.promptForToken(host: host, rejected: rejected, over: parent,
                                        agent: agent) { reason in
                        self.showEnded("Can't reconnect", detail: reason)
                        self.addPicker?.showFailure(reason, isConnection: true)
                    }
                }
            case .failed(let message) where agent?.willReconnect == false:
                self.connectionLostShown = true
                self.showEnded("Lost the connection", detail: message)
            case .failed(let message):
                // Coming back by itself, but not yet. The channel's own words
                // for why, once it has kept failing.
                if self.reconnectTrouble.failed(message), !self.streamEnded {
                    self.appWindows.forEach { $0.setStatus("Reconnecting…", detail: message) }
                }
                if self.reconnectTrouble.shouldLook, let agent { self.lookForStreamPC(agent) }
            case .waiting(let message):
                // The host is still holding the connection this Mac lost; the
                // channel knocks again by itself and says when it gives up.
                self.appWindows.forEach { $0.setStatus("Reconnecting…", detail: message) }
            default:
                break
            }
        }

        // The host forgets every window it was managing when the socket drops,
        // so a reconnect has to say it all again.
        agent.onMoved = { [weak self] in self?.streamMoved(to: $0) }
        agent.onReconnected = { [weak self, weak agent] in
            guard let self, let agent else { return }
            self.streamPCSearch?.stop()
            self.preferredOldAddress = false
            // Fired only once the greeting's display list is in, so the host is
            // satisfied: a token sheet still up over a stream window asks a
            // question nobody is asking any more, and its Cancel would end a
            // stream that just came back. As the picker does; see `showPicker`.
            MainActor.assumeIsolated {
                for window in self.appWindows.compactMap(\.window) {
                    if TokenPrompt.withdraw(over: window), self.tokenPromptParent === window {
                        self.tokenPromptOpen = false
                        self.tokenPromptParent = nil
                    }
                }
            }
            self.reconnectTrouble.cameBack()
            // Whatever it answered, or did not, before: this may be another day.
            self.growthAsked = nil
            self.canvasChange = nil
            // At an address it moved to, how to wake it there is not known.
            if let there = self.streamHost, WakeOnLAN.targets(for: there).isEmpty {
                WakeOnLAN.learn(from: agent, host: there)
            }
            self.clipboard?.hostCameBack()
            self.addPicker?.connectionIsBack()
            self.addPicker?.forgetMissingIcons()
            self.refillAddPicker?()
            let lost = self.session
            // The windows are placed again once it is known that they are still
            // the ones streamed; see `isAnotherWindow`. No list is no news: the
            // PC says of each by itself whether it is alive.
            agent.windows { [weak self, weak agent] listed in
                DispatchQueue.main.async {
                    guard let self, let agent, self.agent === agent, agent.isConnected else { return }
                    let now = Dictionary((listed ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                    // Before they are placed again: where the display is now.
                    self.followDisplay(in: agent.displays, place: false, resized: true)
                    var stillThere = false
                    for window in self.appWindows {
                        if let same = now[window.remoteWindowID],
                           AppWindow.isAnotherWindow(windowClass: window.windowClass, pid: window.pid,
                                                     now: same) {
                            window.hostWindowReplaced()
                        } else {
                            stillThere = true
                            window.reassertOnHost()
                        }
                    }
                    // The host ends the media session whenever the agent channel
                    // drops — a Wi-Fi blip, a missed heartbeat, a host restart —
                    // so the picture is gone even though the windows came back.
                    // Ask again, when there is a window left to show it in.
                    guard stillThere else { return }
                    // Unless it is back already: a restart under way when the
                    // channel dropped is held until it is up, and goes ahead
                    // of the list asked for here.
                    guard self.session == nil || self.session === lost else { return }
                    self.mediaRecoveryAttempts = 0
                    self.recoverMedia(host: host, agent: agent)
                }
            }
        }

        // STARTED LAST, AND THAT IS THE POINT. `start()` calls `onPhase`
        // synchronously — `.waitingForVideo`, and `.failed` when the socket
        // will not open at all — so starting it up where the session is built,
        // before this handler exists and before there is a window to put a
        // message in, threw both away. The one failure the user most needs to
        // hear about was the one that vanished: the windows stayed on
        // "Connecting to <host>" for ever, with the reason only in the log.
        //
        // Nothing above this line needs the socket. The host does not send a
        // byte until the client's first packet reaches it — that ping is what
        // gets through the NAT — so the only cost of starting here is the few
        // milliseconds spent building the windows.
        session.start()
        // The window shown above took the keyboard before there was a session
        // to send to.
        appWindows.forEach { $0.inputBecameLive() }

        // The request was built before the host was asked, and Settings can be
        // open beside the picker while it answers. A change made in that wait
        // found no windows to restart, so it is caught up with here; the
        // debounce and the recovery guards treat it like any other.
        if let request = mediaRequest,
           Self.applying(StreamSettings.shared, to: request, config: config, host: route(host),
                         overrides: QualityPill.commandLineOverrides) != nil {
            Log.info("[app] settings changed while the stream was opening")
            scheduleMediaRestart()
        }
    }

    /// Open one native window on the running stream, showing `target` on
    /// `tile` of the capture display: the whole of it for one window, its own
    /// share when there are more.
    ///
    /// The stream's session, connection and display must be set; `presentApps`
    /// sets them before its first window, and `addToStream` checks them.
    /// - Parameter whenPlaced: see `AppWindow.show`.
    /// - Parameter link: the app it is opened for; see `AppWindow.link`.
    @discardableResult
    func addAppWindow(target: RemoteWindow, tile: CGRect, link: AppLink? = nil,
                      whenPlaced: Bool = false, quietly: Bool = false,
                      beside: Bool = false) -> AppWindow? {
        guard let session, let agent, let host = streamHost, let display = streamDisplay else {
            Log.error("[app] no stream to open \"\(target.title)\" on")
            return nil
        }
        // Stepped away from the window in front, before this one is.
        let previous = frontAppWindow?.window
        // What the others cover, asked afresh each time: each window may grow
        // into whatever they leave free, and no further.
        let appWindow = AppWindow(session: session, agent: agent, remote: target,
                                  display: display, tile: tile) { [weak self] in
            guard let self else { return [] }
            return self.appWindows.filter { $0.remoteWindowID != target.id }.map(\.occupied)
                + self.unopenedTiles
        }
        appWindow.link = link
        appWindow.onPlaced = { [weak self] in
            self?.neighboursChanged(except: target.id)
        }
        appWindow.onFirstPlaced = { [weak self] in self?.bringBackNext() }
        appWindow.onSendingChange = { [weak self] in self?.showReceiving() }
        appWindow.onScreenChange = { [weak self] in self?.screensChanged() }
        appWindow.onShownChange = { [weak self] in
            self?.refreshHiddenRate()
        }
        appWindow.onDeferredOwnedReady = { [weak self] waiting in
            self?.followDeferred(waiting)
        }
        appWindow.onClose = { [weak self, weak appWindow] in
            guard let self else { return }
            let host = self.streamHost ?? host
            // Read first: off the list, nothing holds it and it is gone.
            let heldBlockedNote = appWindow != nil && self.blockedWindow === appWindow
            let goneOnPC = appWindow.flatMap {
                $0.goneWith ?? ($0.closedOnPC ? $0.link?.name ?? target.title : nil)
            }
            self.appWindows.removeAll { $0 === appWindow }
            // A dialog of its that had to have a tile of its own goes with
            // it, as one shown over it does. A window its clicks opened in
            // another program -- a browser -- stays: it is that program's.
            for dialog in self.appWindows where dialog.ownerID == target.id {
                Log.info("[follow] closing \"\(dialog.window?.title ?? "")\" "
                         + "(window \(dialog.remoteWindowID)): the window it belongs to closed")
                // The last to go, it is the one that says why the list is back.
                dialog.goneWith = goneOnPC
                dialog.close()
            }
            // What it still had to say goes on in another, and not in one of
            // those dialogs.
            self.showReceiving()
            if heldBlockedNote { self.keepBlockedNote() }
            // The one it showed or kept waiting is over, or has yet to be told.
            self.offerQuietNote()
            // Its part of the display is free again, for the others to grow
            // into and for whatever is added next. One left on its own has the
            // whole display, as it always had.
            self.neighboursChanged()
            // The one seen may have been the one that closed.
            self.refreshHiddenRate()
            guard self.appWindows.isEmpty else {
                // It may have been an app in full screen, which the display
                // was left alone for.
                self.screensChanged()
                // It may have been the one waited for to be placed.
                return self.bringBackNext()
            }
            // Nothing left to add to: the picker the stream goes back to
            // takes its place.
            self.closeAddPicker()
            // End the media session by asking, not by dropping the socket.
            // The UDP BYE alone only sets `running = false` on the host: the
            // capture, encoder, sender and receive threads, the socket and
            // the keys all survive until something starts a new session, and
            // any key or mouse button still held is never released.
            // Still the session, as far as an update is concerned: the
            // picker comes straight back over the same connection, and an
            // install that quit the app now would take it away mid-Switch
            // App or mid-Retry. Leaving the picker ends it.
            self.endStream(keepsSession: !self.testMode) { agent.closeMediaSession() }
            // KEEP THE AGENT CONNECTION. The host's one-client gate cannot
            // tell a new connection from the last one's teardown still
            // running, and answers "busy". Nothing needs the disconnect: the
            // close path already sent `lock off`, which restores the window.
            let redial = self.retryAsked && !agent.willReconnect
            self.retryAsked = false
            guard !self.testMode else { return }
            if redial {
                // Try Again on a connection that has ended for good -- the PC
                // went to another Mac, or refused this one. Carried into the
                // picker it could only show its old failure, with the app
                // still to be found again after Back and the PC list. A new
                // connection asks the PC afresh, and the picker opens the app
                // when it answers or says why it will not. Only for the
                // button: a window merely closed asks for nothing.
                Log.info("[app] the connection to \(host) has ended; Try Again connects again")
                agent.disconnect()
                self.showPicker(host: host)
            } else {
                self.showPicker(host: host, reusing: agent)
                if let goneOnPC { self.picker?.note(Self.closedOnPCNote(goneOnPC)) }
            }
        }
        // Gaining the keyboard sends a Mac copy held back until now, before
        // the ⌘V that follows; losing it brings the PC's last copy over
        // before the paste in whatever application is next.
        appWindow.onKeyboardChange = { [weak self] in
            self?.clipboard?.syncNow()
            self?.offerQuietNote()
        }
        appWindow.onQuietNoteOver = { [weak self] in self?.offerQuietNote() }
        appWindow.onHostClipboardSet = { [weak self] sequence in
            self?.clipboard?.adopt(remoteSequence: sequence)
        }
        appWindow.setStatus("Connecting to \(pcLabel(host))", detail: target.title)
        // A StreamSession cannot be restarted in place — stop() releases the
        // decoder and start() does not build another — so recovering means a
        // new session. Closing the windows runs the path that already exists
        // for that, back to the picker with the host connection still up,
        // and the picker opens the same application again, as Switch App
        // does for a launcher: Try Again said it would, and left the app to
        // be found and clicked again. A whole display, with no app to name,
        // goes back to the list.
        appWindow.onRetry = { [weak self, weak appWindow] in
            guard let self, self.mayDropSends("Try Again") else { return }
            // The app of the window whose Try Again it was, when it has one:
            // each window says the stream has ended, and the one clicked is
            // the one wanted back. Otherwise the app the stream was opened
            // for, as before.
            if let own = appWindow?.link, let appWindow {
                Log.info("[app] retry after a lost stream; opening \"\(own.name)\" again")
                self.pendingOpen = own
                self.pendingWindow = Self.leftOpen(appWindow)
            } else if let link = self.streamLink {
                Log.info("[app] retry after a lost stream; opening \"\(link.name)\" again")
                self.pendingOpen = link
                // The window the stream was opened for, not whichever is
                // first: one added beside it is another app.
                self.pendingWindow = self.appWindows
                    .first { $0.remoteWindowID == self.linkedWindowID }.map(Self.leftOpen)
            } else {
                Log.info("[app] retry after a lost stream; returning to the picker")
            }
            // With those the last Try Again had not come to yet.
            self.leftOpen = Self.leftOpen(self.appWindows.map(Self.leftOpen) + self.bringingBack,
                                          besides: self.pendingWindow?.windowID,
                                          opening: self.pendingOpen)
            self.retryAsked = true
            self.appWindows.forEach { $0.close() }
        }
        appWindows.append(appWindow)
        showReceiving()
        // What the host last said about its cursor, before the window can
        // become key: it only pushes on change, and the push that said a
        // game had hidden it went to the picker.
        if let shape = agent.lastCursorShape {
            appWindow.hostCursorChanged(shape, reportsHidden: agent.cursorReportsHidden)
        }
        // Where the app was last put, for a window somebody asked for: one
        // the PC opened by itself goes beside the window it came from.
        if let link, !quietly, !testMode {
            appWindow.placeKey = StreamPlaces.key(for: link)
            appWindow.otherPlaceKeys = StreamPlaces.otherKeys(for: link)
        }
        if showsWindows {
            appWindow.show(after: previous, whenPlaced: whenPlaced, quietly: quietly,
                           beside: beside,
                           others: appWindows.compactMap { $0 === appWindow ? nil : $0.window })
        }
        appWindow.setInputBlocked(inputBlockedShort)
        appWindow.setKeyboardElsewhere(keyboardElsewhereNow)
        // Held in the one somebody opened, which is the one they look at; one
        // that came by itself leaves it where it is, if it is anywhere.
        if let note = inputBlockedNow, blockedWindow == nil || !(quietly || beside) {
            holdBlockedNote(note, in: appWindow)
            if appWindow.hasKeyboard { MainActor.assumeIsolated { DS.announce(note) } }
        }

        // Size the host window to this one and pin it there. The window owns
        // its own geometry so the initial placement and a later drag go
        // through identical code, and the lock is taken only once the window
        // is where it belongs — it enforces whatever geometry it finds.
        appWindow.placeAndLock()
        // The PC types into the window in front there: the one with the
        // keyboard here, which a window opened beside it is not.
        if beside { focusWindowInUse() } else { agent.focus(windowID: target.id) }
        Log.info("[app] \"\(target.title)\" -> tile \(tile)")
        return appWindow
    }

    /// Put the PC's window in front again whose Mac window has the keyboard:
    /// something started there meanwhile has come forward, and would be typed
    /// into. With another Mac app in use, its window does it on becoming key.
    private func focusWindowInUse() {
        guard let inUse = appWindows.compactMap(\.windowWithKeyboard).first else { return }
        agent?.focus(windowID: inUse)
    }

    /// The session's own reports, routed to the windows — and, when the picture
    /// is lost, into `recoverMedia` rather than straight to an error.
    ///
    /// Split out of `presentApps` because a recovered session needs exactly the
    /// same handlers as the first one.
    /// Not private: the tests ask what it leaves out.
    func wire(_ session: StreamSession, host: String, agent: AgentConnection) {
        // The watchdog speaks once frames have been arriving and then stop, or
        // once a new session has gone a few seconds without its first picture
        // -- "Waiting for video" says so until then.
        session.onLiveness = { [weak self, weak agent, weak session] liveness in
            guard let self else { return }
            switch liveness {
            case .live:
                self.mediaRecoveryAttempts = 0
                // Not over a connection that has ended for good: its pictures
                // are the last of a stream that is about to stop, and Try
                // Again is still the only way back.
                guard !self.connectionLostShown else { return }
                self.streamEnded = false
                self.pictureLive = true
                self.appWindows.forEach { $0.hideStatus() }
                // Pictures again after an error said the stream had ended,
                // or after they had been gone long enough to let go.
                self.stayAwake.pictureBack()
                // Asked, not only told of: a window that opened behind others,
                // or on a locked Mac, never changes to being out of sight.
                self.refreshHiddenRate()
                self.bringBackNext()
                self.followMissed()
            case .stalled(let seconds):
                self.pictureLive = false
                self.stayAwake.pictureLost()
                // Whether the other channel is as silent is what decides, if
                // it comes to `.failed`, which of the two to go by.
                if session?.isSilent == true { agent?.probe() }
                self.show(self.notice(for: .stalled(seconds: seconds), agent: agent, host: host))
            case .lost:
                self.pictureLive = false
                self.stayAwake.pictureLost()
                if self.mediaRecoveryAttempts >= 3 {
                    // Three restarts in a row and not one picture from any of
                    // them. A restart that shows one starts the count again
                    // (`.streaming`), so this is a stream that cannot be got
                    // back by restarting it, and Try Again is the honest offer
                    // rather than a fourth "Reconnecting…" and a fifth.
                    // Whether this session heard the PC at all decides what
                    // to check; held weakly, since the session holds this.
                    self.showEnded("Lost the stream",
                                   detail: StreamSession.lostDetail(
                                       pc: pcLabel(host),
                                       heardHost: session?.hasHeardHost ?? true,
                                       port: session?.mediaPort ?? 0))
                    return
                }
                // With the agent channel down too, `onReconnected` recovers.
                let notice = self.notice(for: .lost, agent: agent, host: host)
                if case .restart = notice, let agent {
                    self.recoverMedia(host: host, agent: agent, countsTowardLimit: true)
                } else {
                    self.show(notice)
                }
            }
        }

        // A new session has said nothing yet, and what the last one said may
        // no longer be so.
        hostConditionsChanged([])
        session.onHostConditions = { [weak self] in self?.hostConditionsChanged($0) }
        session.onHostLetGo = { [weak self] in self?.appWindows.forEach { $0.hostLetGo() } }

        session.onPhase = { [weak self, weak agent, weak session] phase in
            guard let self else { return }
            switch phase {
            case .streaming:
                // A session that reaches its first frame has recovered, so the
                // next loss starts counting from zero. Only `.live` reset this
                // before, and a fresh session never reports `.live`, so three
                // recoveries over a long stream used up every retry it had.
                self.mediaRecoveryAttempts = 0
                guard !self.connectionLostShown else { return }
                self.streamEnded = false
                self.pictureLive = true
                self.appWindows.forEach { $0.hideStatus() }
                // As `.live` does, and for the same stream: a fresh session
                // never reports `.live`, so one that came back after an error
                // card, or after its picture had been gone long enough to let
                // go, let the display sleep in the middle of a film.
                self.stayAwake.pictureBack()
                // Asked, not only told of: a window that opened behind others,
                // or on a locked Mac, never changes to being out of sight.
                self.refreshHiddenRate()
                self.bringBackNext()
                self.followMissed()
            case .failed(let message):
                self.pictureLive = false
                self.stayAwake.pictureLost()
                guard session?.wentSilent == true, let agent else {
                    self.streamFailed(message, agent: agent, host: host)
                    return
                }
                // Both channels silent is the network gone, or the PC. A new
                // stream would be asked for over a socket that finds out last
                // when it is back: it is given up instead, and
                // `onReconnected` restarts the stream.
                agent.dropIfUnanswered(for: Self.channelSilence) { [weak self, weak agent, weak session] dropped in
                    guard let self, let session, self.session === session else { return }
                    if dropped {
                        self.show(self.notice(for: .failed(message), agent: agent, host: host,
                                              channel: .returning))
                    } else {
                        self.streamFailed(message, agent: agent, host: host)
                    }
                }
            case .waitingForVideo:
                self.pictureLive = false
                guard !self.connectionLostShown else { return }
                self.appWindows.forEach { $0.setStatus("Waiting for video") }
            default:
                break
            }
        }
    }

    /// How long the agent channel has to have left a question unanswered, once
    /// the stream has ended for want of a word from the PC. The question was
    /// put one to two and a half seconds into that silence, and the stream ends
    /// after five; see `AgentConnection.probe`.
    private static let channelSilence: TimeInterval = 2

    /// The media session is over: restarted, or the windows say why not.
    private func streamFailed(_ message: String, agent: AgentConnection?, host: String) {
        let notice = notice(for: .failed(message), agent: agent, host: host)
        guard case .restart = notice, let agent else {
            // Not "Stream failed" while the channel is coming back by
            // itself: its Try Again closes the windows that
            // `onReconnected` is about to restore.
            show(notice)
            return
        }
        Log.info("[app] stream failed (\(message)); restarting it")
        // On the next turn: `start()` reports a socket that will not
        // open synchronously, from inside itself, and tearing the
        // session down from in there would run `stop()` mid-`start()`.
        DispatchQueue.main.async { [weak self] in
            self?.recoverMedia(host: host, agent: agent, countsTowardLimit: true)
        }
    }

    /// `AppDelegate.notice(for:channel:...)`, with what this stream knows put in.
    /// - Parameter canRestart: in place of whether the recovery has tries left.
    /// - Parameter channel: in place of what `agent` says of itself.
    private func notice(for trouble: StreamTrouble, agent: AgentConnection?, host: String,
                        canRestart: Bool? = nil, channel: ChannelOutlook? = nil) -> StreamNotice {
        let channel = channel ?? agent.map {
            Self.outlook(isConnected: $0.isConnected, willReconnect: $0.willReconnect)
        } ?? .gone
        return Self.notice(for: trouble, channel: channel, host: pcLabel(host),
                           canRestart: canRestart ?? (mediaRecoveryAttempts < 3),
                           finalErrorShown: connectionLostShown,
                           channelTrouble: reconnectTrouble.message)
    }

    /// Put a notice on every stream window. `.restart` is for the caller to act
    /// on, and shows nothing here.
    /// Every window says the stream has ended, and the display may sleep
    /// again: a window left saying so -- the PC shut down while nobody was
    /// at the Mac -- must not keep the screen on until someone comes back.
    private func showEnded(_ title: String, detail: String) {
        streamEnded = true
        pictureLive = false
        appWindows.forEach { $0.setError(title, detail: detail) }
        stayAwake.release()
    }

    private func show(_ notice: StreamNotice) {
        switch notice {
        case .status(let title, let detail):
            appWindows.forEach { $0.setStatus(title, detail: detail) }
        case .error(let title, let detail):
            showEnded(title, detail: detail)
        case .restart, .keep:
            break
        }
    }

    /// How often the Mac has woken.
    private var wakes = 0

    /// After the Mac wakes: the stream again, from a fresh media session,
    /// when there is one on screen and the channel is up -- otherwise the
    /// channel's own reconnect brings it back.
    ///
    /// Two seconds on, not at once: the network is often not back the moment
    /// the Mac is, and a restart then looked a name up on the main thread and
    /// failed for want of a route. And only for the session that was showing
    /// when the Mac woke, if no picture has come since: a stream already back
    /// by itself, or one a recovery started meanwhile, is left alone.
    /// A picture means one DECODED, as for the watchdog and the pill: after a
    /// wake, packets can come back to a decoder that shows nothing.
    ///
    /// And only once the PC has answered. On a connection that died in the
    /// night the restart was a request nobody heard, and it took away the
    /// silent session whose end, after five seconds, is what connects again:
    /// the stream was back ten seconds later than with no restart at all.
    func restartStreamAfterWake() {
        wakes += 1
        guard let woken = session, let agent else { return }
        let wake = wakes
        let framesAtWake = woken.framesDecoded
        let notBefore = DispatchTime.now() + 2
        agent.askWhetherItAnswers { [weak self, weak woken, weak agent] answers in
            guard answers else { return }
            DispatchQueue.main.asyncAfter(deadline: max(notBefore, .now())) {
                // An answer from before the Mac slept again says nothing now.
                guard let self, self.wakes == wake, let woken, self.session === woken,
                      woken.framesDecoded == framesAtWake,
                      !self.appWindows.isEmpty, !self.connectionLostShown,
                      let host = self.streamHost, let agent, self.agent === agent,
                      agent.isConnected
                else { return }
                Log.info("[app] no picture since the Mac woke; restarting the stream from \(host)")
                self.recoverMedia(host: host, agent: agent)
            }
        }
    }

    /// Whether a recovering restart now would be one too many, given those in
    /// `restarts` -- which is pruned to the window and, when not, has now added.
    static func restartsExhausted(_ restarts: inout [Date], now: Date) -> Bool {
        restarts.removeAll { now.timeIntervalSince($0) > restartLimit.within }
        guard restarts.count < restartLimit.count else { return true }
        restarts.append(now)
        return false
    }

    /// Whether the PC's list says `display` is no longer where, or what, the
    /// stream took it for. Where it is as well as how big: the same display in
    /// another place on the PC's desktop puts the app off the captured area,
    /// and every tile is in desktop coordinates. An empty list says nothing.
    static func hasMoved(_ display: RemoteDisplay, in displays: [RemoteDisplay]) -> Bool {
        !displays.isEmpty && !displays.contains {
            $0.name == display.name && $0.width == display.width && $0.height == display.height
                && $0.x == display.x && $0.y == display.y
        }
    }

    /// The display the stream shows, when the PC's list has it at another
    /// place and it is otherwise as it was: a monitor beside it was turned off,
    /// or came back, and Windows laid the rest out again. Nil when it has not
    /// moved, and when more than its place changed.
    ///
    /// Only SolStream's virtual display. A real monitor is streamed because
    /// somebody agreed to that one being seen, and Windows can hand its name to
    /// another as monitors come and go.
    static func sameElsewhere(_ display: RemoteDisplay, in displays: [RemoteDisplay]) -> RemoteDisplay? {
        guard display.isVirtual, hasMoved(display, in: displays) else { return nil }
        return displays.first {
            $0.name == display.name && $0.adapter == display.adapter
                && $0.width == display.width && $0.height == display.height
        }
    }

    /// Go with the display the stream shows, if it only moved. The picture is
    /// of the same pixels as before; what has to follow is where on the PC's
    /// desktop the windows are held.
    /// - Parameter resized: also if it is another size, as long as the windows
    ///   are still on it. Only for a caller that opens a new session next: the
    ///   one there is stays at the old size.
    /// - Parameter place: whether to put them there; false when the caller is
    ///   about to say everything about them again.
    /// - Returns: whether it had moved, and the windows with it.
    @discardableResult
    private func followDisplay(in displays: [RemoteDisplay], place: Bool, resized: Bool = false) -> Bool {
        guard let display = streamDisplay,
              let moved = Self.sameElsewhere(display, in: displays)
                ?? (resized ? CanvasGrowth.resized(display, in: displays, tiles: appWindows.map(\.tile)) : nil)
        else { return false }
        if moved.width == display.width, moved.height == display.height {
            Log.info("[app] \(display.name) moved on the PC's desktop, from "
                     + "\(display.x),\(display.y) to \(moved.x),\(moved.y); its windows go with it")
        } else {
            Log.info("[app] \(display.name) is \(moved.width)x\(moved.height) now, and was "
                     + "\(display.width)x\(display.height); the stream goes on at that size")
            let canvas = Self.clampedToEncoder(width: moved.width, height: moved.height)
            streamConfig?.width = canvas.width
            streamConfig?.height = canvas.height
            mediaRequest?.width = canvas.width
            mediaRequest?.height = canvas.height
            // Set on the PC, it is what somebody there wants.
            canvasesHad += [CanvasGrowth.size(of: display), CanvasGrowth.size(of: moved)]
        }
        streamDisplay = moved
        appWindows.forEach { $0.displayMoved(to: moved) }
        if place { appWindows.forEach { $0.placeAgain() } }
        return true
    }

    /// The PC says its displays changed. Any of them may have, so the list is
    /// asked for. One that only moved is followed, at once: it costs nothing to
    /// follow it back. The stream is ended when the display it shows is gone, or
    /// too small for its windows: they are held at places that are no longer on
    /// it, and the picture is the bare desktop, where a click would land. At
    /// another size that holds them, it is opened again at that size.
    ///
    /// Asked again two seconds on before ending anything: a monitor waking up
    /// can go and come back in that time, and Windows lays them out in steps.
    private func checkDisplay(host: String, agent: AgentConnection, again: Bool = false) {
        agent.refreshDisplays { [weak self, weak agent] displays in
            DispatchQueue.main.async {
                guard let self, let agent, self.agent === agent, let displays,
                      !self.appWindows.isEmpty, !self.streamEnded, !self.connectionLostShown,
                      !self.followDisplay(in: displays, place: true),
                      let display = self.streamDisplay,
                      Self.hasMoved(display, in: displays) else { return }
                // Nor under a restart, whose new session would put a picture
                // over what is said here.
                guard again, !self.recoveringMedia else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak agent] in
                        guard let self, let agent else { return }
                        self.checkDisplay(host: host, agent: agent, again: true)
                    }
                    return
                }
                if CanvasGrowth.resized(display, in: displays, tiles: self.appWindows.map(\.tile)) != nil {
                    self.mediaRecoveryAttempts = 0
                    self.recoverMedia(host: host, agent: agent,
                                      status: ("Adjusting the picture…",
                                               "\(self.pcLabel(host))'s display is another size now"))
                    return
                }
                Log.info("[app] \(display.name) changed on the PC during the stream; ending it")
                self.stopSession()
                agent.closeMediaSession()
                self.showDisplayChanged(host: host)
            }
        }
    }

    // MARK: - A larger screen

    /// Looks whether the PC's display is to grow, once the windows have come
    /// to rest.
    private var growthCheck: DispatchWorkItem?
    /// What was last asked about, and of which display as it was: one that can
    /// get no larger is not asked about at every move.
    private var growthAsked: (display: RemoteDisplay, size: CGSize)?
    /// The PC has been asked, and is not done.
    private(set) var canvasChange: CanvasChange?
    enum CanvasChange: Equatable {
        /// What its display would become, with the picture up: whatever
        /// happens to the stream meanwhile is dealt with as ever, and the
        /// question, which has a number, is dropped for it.
        case asking(Int)
        /// It is changing its display, with the picture down.
        case making
    }
    private var questionsAsked = 0
    /// A window moved meanwhile.
    private var growthAgain = false
    /// The sizes the display has had in this stream, or was asked to have.
    private var canvasesHad: [CGSize] = []
    /// Those that were asked for, whatever came of it.
    private var canvasesTried: [CGSize] = []
    /// What the screens the windows are on want of the PC's display; the
    /// tests say.
    var canvasesWanted: (RemoteDisplay, [AppWindow]) -> [CGSize] = { display, windows in
        windows.compactMap(\.shownOnScreen).compactMap { AppDelegate.desiredCanvas(for: display, on: $0) }
    }

    /// A stream window is on another screen, or its screen changed. Soon, so
    /// the picture is back before somebody types, and not under a hand that is
    /// still carrying the window.
    func screensChanged(after delay: TimeInterval = 0.5) {
        growthCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            self?.growthCheck = nil
            self?.growCanvas()
        }
        growthCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: check)
    }

    /// The Mac's mouse buttons held right now; the tests say.
    var buttonsPressedNow: () -> Int = { HandsAtMac.buttons }

    /// Whether a change of the display would not be in anybody's way: a window
    /// under a hand, a restart under way.
    private var mayChangeCanvas: Bool {
        !recoveringMedia && pendingRestart == nil && addingLaunch == nil && !isBringingBack
            && buttonsPressedNow() == 0 && !appWindows.contains(where: \.isChanging)
    }

    /// Ask what the PC's display would become for the screen a window has
    /// moved to, and have it made that where it is worth it; see
    /// `CanvasGrowth`. The picture goes on until that is known.
    private func growCanvas() {
        guard canvasChange == nil else {
            growthAgain = true
            return
        }
        guard let agent, agent.isConnected, let display = streamDisplay,
              pictureLive, !streamEnded, !connectionLostShown,
              // Left for when it comes out: a game would be thrown out of its
              // full screen, and a film stopped.
              !appWindows.contains(where: \.followsFullScreenApp),
              let size = CanvasGrowth.size(for: display, screens: canvasesWanted(display, appWindows))
        else { return }
        if let growthAsked, growthAsked == (display, size) { return }
        guard mayChangeCanvas else { return screensChanged() }
        growthAsked = (display, size)
        questionsAsked += 1
        let asking = CanvasChange.asking(questionsAsked)
        canvasChange = asking
        agent.lookAtCanvas(display: display.name, width: Int(size.width),
                           height: Int(size.height)) { [weak self, weak agent] look in
            DispatchQueue.main.async {
                guard let self, let agent, self.agent === agent, self.canvasChange == asking else { return }
                self.canvasChange = nil
                let again = self.growthAgain
                self.growthAgain = false
                defer { if again, self.canvasChange == nil { self.screensChanged() } }
                guard let look else { return }
                guard !look.isFullScreen else {
                    // Asked again when a window next changes screen.
                    self.growthAsked = nil
                    return
                }
                guard self.pictureLive, self.streamDisplay == display else {
                    // Asked again when the picture is back.
                    self.growthAsked = nil
                    return
                }
                guard CanvasGrowth.isWorth(look.size, for: display,
                                           screens: self.canvasesWanted(display, self.appWindows),
                                           had: self.canvasesHad, tiles: self.appWindows.map(\.tile))
                else { return }
                guard self.mayChangeCanvas else {
                    self.growthAsked = nil
                    return self.screensChanged()
                }
                self.changeCanvas(of: display, to: look.size, agent: agent)
            }
        }
    }

    /// Take the picture down, have the display changed, and open the stream
    /// again at its new size under the windows, as after a change of settings.
    /// Not with the picture up: the PC places a click by the size its display
    /// has, and this Mac by the one the picture has, so until the new picture
    /// came every click landed beside what it was meant for.
    private func changeCanvas(of display: RemoteDisplay, to size: CGSize, agent: AgentConnection) {
        Log.info("[app] a window is on a larger screen; having the host render at "
                 + "\(Int(size.width))x\(Int(size.height)) instead of \(display.width)x\(display.height)")
        let status = (title: "Adjusting the picture…",
                      detail: "Restarting it at the new size from \(streamHost.map(pcLabel) ?? "the PC")")
        canvasesHad.append(CanvasGrowth.size(of: display))
        // A PC that loses the connection over it, as one that crashes does,
        // is given one more try, not one after every time it comes back.
        if canvasesTried.contains(size) { canvasesHad.append(size) }
        canvasesTried.append(size)
        canvasChange = .making
        pictureLive = false
        stayAwake.pictureLost()
        stopSession()
        appWindows.forEach { $0.setStatus(status.title, detail: status.detail) }
        agent.closeMediaSession()
        agent.setCanvas(display: display.name, width: Int(size.width),
                        height: Int(size.height)) { [weak self, weak agent] _ in
            // Whatever it answered, or did not: the list says what it is now.
            agent?.refreshDisplays { _ in
                DispatchQueue.main.async {
                    guard let self, let agent, self.agent === agent, self.canvasChange == .making else { return }
                    self.canvasChange = nil
                    // With the connection gone, coming back opens the stream,
                    // and the size may be asked for again.
                    guard agent.isConnected, let host = self.streamHost else { return }
                    self.canvasesHad.append(size)
                    self.mediaRecoveryAttempts = 0
                    self.recoverMedia(host: host, agent: agent, status: status)
                }
            }
        }
    }

    private func showDisplayChanged(host: String) {
        showEnded("Lost the stream",
                  detail: "\(pcLabel(host))'s display changed. "
                      + (streamLink != nil ? "Try Again opens the app again."
                                           : "Try Again goes back to the app list."))
    }

    /// Stop the session and let go of it, hearing no more from it. Handlers off
    /// first: stopping reports `.failed` asynchronously, which would restart it.
    private func stopSession() {
        if let old = session {
            old.onPhase = nil
            old.onLiveness = nil
            old.onHostConditions = nil
            old.onHostLetGo = nil
            old.stop()
        }
        session = nil
    }

    /// Open a new media session for the windows already on screen.
    ///
    /// A `StreamSession` cannot be restarted in place — `stop()` releases the
    /// decoder and `start()` does not build another — so this builds a fresh
    /// one from a fresh `media open` and moves every window onto it. The host's
    /// `Start` stops whatever session it had first, so asking again is always
    /// safe. Bounded: after three tries in a row the windows say so and keep
    /// the Retry button, which goes back to the picker as before.
    /// - Parameter status: what the windows say meanwhile, when it is not a
    ///   reconnect -- a restart to apply new settings, which nothing went wrong
    ///   to cause.
    /// - Parameter countsTowardLimit: a stream that was running and ended --
    ///   lost, or failed -- rather than a retry, a reconnect or a wake: only
    ///   those are what `restartLimit` counts, so a few Wi-Fi blips or lid
    ///   closes never add up to giving up.
    func recoverMedia(host: String, agent: AgentConnection,
                      status: (title: String, detail: String)? = nil,
                      countsTowardLimit: Bool = false) {
        // Every caller is a handler the session or the agent delivers on main.
        dispatchPrecondition(condition: .onQueue(.main))
        // Where the PC is now: a caller may have been waiting since before it
        // moved.
        let host = streamHost ?? host
        // Nor while the PC changes its display: once it has, this is called.
        guard !recoveringMedia, canvasChange != .making, !appWindows.isEmpty else { return }
        // One that has only been asked about it is asked again when the
        // picture is back.
        if canvasChange != nil {
            canvasChange = nil
            growthAsked = nil
            growthAgain = false
        }
        followDisplay(in: agent.displays, place: true, resized: true)
        guard let display = streamDisplay,
              var request = mediaRequest, let config = streamConfig else { return }

        // A host that came back from a restart may have a different display
        // under the same name, or none. The crops and tiles are in the old
        // display's pixels, so streaming the new one would show the wrong part
        // of it: back to the picker instead. Current after a reconnect, because
        // `onReconnected` fires only once the greeting's display list is in.
        if Self.hasMoved(display, in: agent.displays) {
            Log.info("[app] \(display.name) changed while the stream was down; "
                     + "returning to the picker")
            // A stream that was only silent would take the card down again.
            stopSession()
            agent.closeMediaSession()
            showDisplayChanged(host: host)
            return
        }

        // A restart to recover, not one to apply settings: counted, and given
        // up on when the PC keeps ending the stream however often it starts.
        if countsTowardLimit {
            let now = Date()
            if Self.restartsExhausted(&mediaRestarts, now: now) {
                Log.error("[app] \(Self.restartLimit.count) restarts in "
                          + "\(Int(Self.restartLimit.within)) s; not restarting again")
                showEnded("The stream keeps stopping",
                          detail: "The stream from \(pcLabel(host)) stopped \(Self.restartLimit.count) times in "
                              + "two minutes. Check the PC isn't locked or short of memory, and "
                              + "that no other Mac is connecting to it, then choose Try Again.")
                return
            }
        }

        // A Mac that cannot decode what it asked for would only ask for it
        // again, until it gave up.
        if countsTowardLimit, let session,
           Self.fallsBackToH264(codec: session.videoCodec, keyframes: session.keyframesTried,
                                decoded: session.framesDecoded) {
            Log.error("[app] this Mac showed nothing of the \(session.videoCodec.title) picture; "
                      + "asking for H.264")
            request.videoCodecs = [.h264]
            mediaRequest = request
        }

        recoveringMedia = true
        pictureLive = false
        // No session, so no watchdog, until the PC answers: a channel that
        // drops under this leaves "Reconnecting…" up with nothing else to
        // say the picture has gone.
        stayAwake.pictureLost()
        mediaRecoveryAttempts += 1
        let attempt = mediaRecoveryAttempts
        Log.info("[app] restarting the stream from \(host) (attempt \(attempt))")
        // Before the card goes up: a frame of the old stream handed over after
        // it took "Applying settings…" down, over a picture that had stopped.
        stopSession()
        let status = status ?? ("Reconnecting…", "Restarting the stream from \(pcLabel(host))")
        appWindows.forEach {
            $0.setStatus(status.title, detail: status.detail)
        }

        let stream = streamsEnded
        Task { @MainActor [weak self, weak agent] in
            // Ended before this had its turn: not asked for again after the PC
            // was told to stop.
            guard self?.streamsEnded == stream else { return }
            let media = agent?.isConnected == true ? await agent?.openMediaSession(request) : nil
            // Nothing is done for a stream that ended meanwhile: `endStream`
            // has let the next one be restarted, and the PC was told to stop,
            // or its connection closed. Told again here, it would stop the
            // stream opened since.
            guard let self, self.streamsEnded == stream else { return }
            self.recoveringMedia = false
            guard let agent else { return }
            guard !self.appWindows.isEmpty, self.session == nil else { return }
            // Nor is a stream started under "Lost the connection": its first
            // frame or "Waiting for video" would replace the card, and when
            // the PC ends it with the channel the window would be left with
            // neither a picture nor a Try Again.
            guard !self.connectionLostShown else { return }
            guard let media, media.streaming else {
                // The channel dropping under the open is the usual reason it
                // failed, and then `onReconnected` tries again with a fresh
                // count: say so, rather than offer a Try Again that would
                // close these windows first.
                let notice = self.notice(for: .restartFailed(media?.message), agent: agent,
                                         host: host, canRestart: attempt < 3)
                if case .restart = notice {
                    let delay = Double(1 << attempt)
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak agent] in
                        // Nor over the reason it ended for good meanwhile.
                        guard let self, let agent, self.streamsEnded == stream,
                              self.session == nil, !self.connectionLostShown else { return }
                        self.recoverMedia(host: host, agent: agent)
                    }
                } else {
                    self.show(notice)
                }
                return
            }
            // The display changed size as this was being opened, and the
            // connection came back to it: opened again at the size it has.
            guard self.mediaRequest?.width == request.width,
                  self.mediaRequest?.height == request.height else {
                return self.recoverMedia(host: host, agent: agent, status: status)
            }
            let fresh = StreamSession(host: host, config: config, session: media)
            fresh.retryReopensApp = self.streamLink != nil
            fresh.soundMayRest = !self.stayAwake.isHeld
            self.session = fresh
            self.wire(fresh, host: host, agent: agent)
            self.appWindows.forEach { $0.rebind(to: fresh) }
            fresh.start()
            // At the PC's full rate, whatever the last session was asked for.
            self.hiddenRate.sessionStarted()
            self.refreshHiddenRate()
            self.appWindows.forEach { $0.inputBecameLive() }
            Log.info("[app] stream restarted")
        }
    }

    /// Whether a stream that was lost is asked for in H.264 next, which every
    /// Mac decodes: the decoder was given keyframes in another codec -- two,
    /// as a decoder can lose one to its session -- and no picture came out.
    /// Not when none reached it, which is the network's doing.
    static func fallsBackToH264(codec: VideoCodec, keyframes: UInt64, decoded: UInt64) -> Bool {
        codec != .h264 && keyframes >= 2 && decoded == 0
    }

    // MARK: - Settings

    private func observeSettings() {
        let center = NotificationCenter.default
        settingsObservers = [
            // From the popover on a streamed window, which has no business
            // owning a window of its own.
            center.addObserver(forName: StreamSettings.openSettingsRequest, object: nil,
                               queue: .main) { [weak self] _ in
                self?.showSettings()
            },
            center.addObserver(forName: StreamSettings.didChange, object: nil,
                               queue: .main) { [weak self] note in
                let restarts = note.userInfo?[StreamSettings.restartsStreamKey] as? Bool ?? false
                self?.settingsChanged(restartsStream: restarts)
            },
            center.addObserver(forName: Updater.didChange, object: Updater.shared,
                               queue: .main) { [weak self] _ in
                self?.offerQuietNote()
            },
        ]
    }

    /// Say in the stream window what can wait, one note at a time: why the
    /// stream is silent or slow, once per stream; then, once per version, that
    /// an update is there. A launcher or "Reopen the last app" never shows the
    /// connect window that says the last, and is in the stream before the
    /// check at launch has found it.
    ///
    /// In the window with the keyboard, which is the one being looked at, or
    /// as one next takes it. Under every other note, not over any: see
    /// `AppWindow.tellQuietly`. The PC's conditions only while there is a
    /// picture: over a stream that has stopped, why it was slow is not news.
    ///
    /// Once what is going on is over: the keyboard changes windows in the
    /// middle of one opening or closing, before the note that the input is
    /// blocked has gone along, and a note shown just then was covered at once
    /// and counted as told.
    private func offerQuietNote() {
        guard !quietOfferDue else { return }
        quietOfferDue = true
        DispatchQueue.main.async { [weak self] in
            self?.quietOfferDue = false
            self?.offerQuietNoteNow()
        }
    }

    private var quietOfferDue = false

    private func offerQuietNoteNow() {
        // Asked for before a window began to close, it comes before that is
        // over. Each one offers again once it is gone; see `onClose`.
        guard !appWindows.contains(where: { $0.isGoing }) else { return }
        MainActor.assumeIsolated {
            appWindows.filter { !$0.hasKeyboard }.forEach { $0.withdrawWaiting() }
            guard !appWindows.contains(where: { $0.hasQuietNote }),
                  let window = appWindows.first(where: { $0.hasKeyboard }) else { return }
            if pictureLive, let condition = hostNotes.next {
                window.tellQuietly(HostNotes.text(for: condition)) { [weak self] in
                    self?.hostNotes.told(condition)
                }
            } else if let version = Updater.shared.versionToTellInStream {
                window.tellQuietly(Updater.streamNote(version)) {
                    Updater.shared.toldInStream(version)
                }
            }
        }
    }

    /// The PC said something new about its end: a note about what has passed
    /// is taken back, and one about what has begun is offered.
    /// Not private, for the tests.
    func hostConditionsChanged(_ conditions: HostConditions) {
        for past in HostNotes.inOrder
        where hostNotes.conditions.contains(past) && !conditions.contains(past) {
            appWindows.forEach { $0.withdrawQuietly(HostNotes.text(for: past)) }
        }
        hostNotes.conditions = conditions
        offerQuietNote()
    }

    /// One window, made the first time it is asked for and brought forward
    /// every time after.
    @objc private func showSettings() {
        let settings = settingsWindow ?? SettingsWindow()
        settingsWindow = settings
        settings.show()
    }

    /// Settings, where the Updates card shows the check as it runs and what it
    /// found -- rather than an alert, which would have to be dismissed to be
    /// rid of and could not show a download's progress.
    @objc private func checkForUpdates() {
        showSettings()
        // Asked again even with an update in hand: a newer release may have
        // come out since, and the updater keeps a download it already has.
        MainActor.assumeIsolated { Updater.shared.checkNow() }
    }

    /// The app menu's update item, named for what choosing it will show. A
    /// launcher or "Reopen the last app" goes straight to the stream, past the
    /// connect window that says an update is waiting, so the menu says it too,
    /// in the words Settings, which choosing it opens, goes on to use.
    static func updateMenuTitle(for state: Updater.State,
                                session: Updater.Session = .streaming) -> String {
        switch state {
        case .ready(let version): return "Install Update \(version)…"
        case .available(let version), .downloading(let version, _),
             .manualInstall(let version, _):
            return "Update \(version) Available…"
        case .waitingForStream(let version):
            return session == .atPicker ? "Update \(version) Installs When You Leave This PC…"
                                        : "Update \(version) Installs After the Stream…"
        case .installed(let version): return "Update \(version) Installed…"
        default: return "Check for Updates…"
        }
    }

    /// Volume, buffering and the mouse are applied by whoever owns them as they
    /// change. What is left here is the clipboard, and the changes the host can
    /// only take by opening the stream again.
    private func settingsChanged(restartsStream: Bool) {
        applyClipboardSetting()
        if restartsStream, !appWindows.isEmpty {
            scheduleMediaRestart()
        }
    }

    /// Start or stop the running stream's clipboard bridge to match Settings.
    private func applyClipboardSetting() {
        guard let clipboard else { return }
        let wanted = StreamSettings.shared.syncsClipboard
        guard wanted != clipboard.isRunning else { return }
        if wanted {
            // Only ever mid-stream here -- the bridge exists only while one is
            // open -- so this is sync coming on over clipboards that were left
            // alone, whether or not it was on when the stream opened.
            clipboard.start(resuming: true)
        } else {
            clipboard.stop()
            clipboard.forgetHandledCopies()
            Log.info("[clipboard] sync turned off in Settings")
        }
    }

    /// Restart the picture once the settings have stopped moving.
    ///
    /// A quality pop-up stepped through three choices, or 30 and 60 tried back
    /// to back, is one restart rather than a blackout per click: each restart
    /// costs the windows their picture until the host's first keyframe.
    private func scheduleMediaRestart(after delay: TimeInterval = 0.3) {
        pendingRestart?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.pendingRestart = nil
            self?.restartMedia(reason: "settings changed")
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Open the stream again with what Settings now says, keeping the windows.
    ///
    /// Frame rate, bitrate, whether the PC captures its sound and how it
    /// encodes it are fixed on the host when a media session opens, so a new
    /// value needs a new session.
    /// This rebuilds the stored request from the settings and hands it to
    /// `recoverMedia`, which already knows how to swap a session under windows
    /// that stay where they are.
    private func restartMedia(reason: String) {
        // Settings chosen anew: a stream that had kept stopping starts its
        // count again.
        mediaRestarts = []
        guard !appWindows.isEmpty, let host = streamHost, let agent,
              let request = mediaRequest, let config = streamConfig else { return }
        // A recovery in flight is opening a session with the old request, and
        // a second open would race it. Once it settles, this comes round again.
        guard !recoveringMedia, canvasChange != .making else {
            scheduleMediaRestart()
            return
        }
        guard let fresh = Self.applying(StreamSettings.shared, to: request, config: config,
                                        host: route(host),
                                        overrides: QualityPill.commandLineOverrides) else {
            // Balanced at home is the same 20 Mbps as Automatic: nothing to do.
            return
        }
        mediaRequest = fresh.request
        streamConfig = fresh.config
        Log.info("[app] \(reason); restarting the stream at \(Self.describe(fresh.config))")
        // With the agent down, `onReconnected` brings the stream back and
        // reads the request just stored. With it up, this opens the session
        // now -- including when recovery has given up and the windows say
        // "Lost the stream", which is exactly when a lower quality or 30 fps
        // is reached for. A retry still waiting out its backoff is dropped
        // when it fires: by `recoverMedia` while this one is in flight, and by
        // its own check for a session once this one has succeeded.
        guard agent.isConnected else { return }
        mediaRecoveryAttempts = 0
        recoverMedia(host: host, agent: agent,
                     status: ("Applying settings…", "Restarting the picture from \(pcLabel(host))"))
    }

    /// `request` and `config` with the settings' frame rate, bitrate, video
    /// codec, sound, sound quality and sound source, or nil when the stream already has them
    /// all -- in which case there is nothing to restart for.
    ///
    /// The sound's quality and source count only while there is sound: with it off, the
    /// host captures none to encode, and the restart that turns it back on
    /// picks the new quality up with it.
    static func applying(_ settings: StreamSettings, to request: AgentConnection.MediaRequest,
                         config: StreamConfig, host: String,
                         overrides: Set<StreamSettings.Override>)
        -> (request: AgentConnection.MediaRequest, config: StreamConfig)? {
        let fresh = settings.apply(to: config, host: host, overrides: overrides)
        let soundChanged = fresh.audio != config.audio
            || (fresh.audio && (fresh.audioEncoding != config.audioEncoding
                                || fresh.audioSource != config.audioSource))
        guard fresh.frameRate != config.frameRate || fresh.bitrateKbps != config.bitrateKbps
                || fresh.videoCodecs != config.videoCodecs
                || soundChanged else { return nil }
        var updated = request
        updated.fps = fresh.frameRate
        updated.bitrate = fresh.bitrateKbps * 1000
        // Only for a change of that setting: the stream may have gone to H.264
        // because this Mac could not show the other; see `fallsBackToH264`.
        if fresh.videoCodecs != config.videoCodecs { updated.videoCodecs = fresh.videoCodecs }
        updated.audio = fresh.audio
        updated.audioEncoding = fresh.audioEncoding
        updated.audioSource = fresh.audioSource
        return (updated, fresh)
    }

    static func describe(_ config: StreamConfig) -> String {
        "\(config.frameRate) fps, \(config.bitrateKbps) kbit/s, "
            + config.videoCodecs.map(\.title).joined(separator: " or ") + ", "
            + (config.audio ? "sound \(config.audioEncoding.summary)"
                + (config.audioSource == .apps ? " from the streamed apps" : " from the whole PC")
                : "sound off")
    }

    /// Choose which host display to stream.
    ///
    /// A virtual display wins by default. It is the only one that can be sized
    /// to this Mac exactly, and because no user ever drags a window onto it by
    /// accident, nothing can appear inside a crop that is not the streamed app.
    /// The primary display is the fallback, not the preference.
    private static func selectDisplay(from displays: [RemoteDisplay],
                                      preferring query: String?) -> RemoteDisplay? {
        if let query, !query.isEmpty {
            let match = displays.first {
                $0.name.localizedCaseInsensitiveContains(query)
                    || $0.adapter.localizedCaseInsensitiveContains(query)
            }
            if let match {
                // Honour the request — it is explicit — but do not let it be
                // quiet. Windows placed on a display the host is not encoding are
                // cropped out of the wrong pixels, and the result looks like a
                // working stream of something else entirely.
                //
                // `isCaptured` is what the host says it would capture by default.
                // The media session names its own display, so a --display that
                // disagrees is honoured end to end -- but the host's own window
                // rescue and its stranded-dialog logic key off the default, so
                // saying so is still worth a line.
                if !match.isCaptured, let captured = displays.first(where: { $0.isCaptured }) {
                    Log.error("[app] \(match.name) is not the display this host captures"
                              + " by default — that is \(captured.name). Windows opened"
                              + " on \(match.name) are outside what the host rescues"
                              + " stranded dialogs from. Drop --display to use"
                              + " \(captured.name).")
                }
                return match
            }
            Log.error("[app] no display matched \"\(query)\"; falling back. Candidates: "
                      + displays.map { "\($0.name) [\($0.adapter)]" }.joined(separator: ", "))
        }
        // The host's own answer first: it resolves its capture display at startup
        // and reports which one that is, so guessing from "virtual, else primary"
        // could only ever agree with it by luck.
        return displays.first(where: { $0.isCaptured })
            ?? displays.first(where: { $0.isVirtual })
            ?? displays.first(where: { $0.isPrimary })
            ?? displays.first
    }

    /// Compare the capture display against what this Mac can actually show.
    ///
    /// One-to-one crispness needs the host display to have as many pixels as the
    /// macOS window can display — that is points times the backing scale factor.
    /// A fixed-EDID dummy plug cannot offer arbitrary modes, which is the real
    /// argument for a virtual display over a dongle.
    private static func reportIdealCanvas(display: RemoteDisplay) {
        guard let physical = screenPixels(of: display) else { return }
        Log.info("[canvas] host display \(display.width)x\(display.height); this Mac "
                 + "shows \(physical.width)x\(physical.height) of it")
        if display.width < physical.width || display.height < physical.height {
            Log.info("[canvas] a full-screen window would be upscaled. For 1:1, set the "
                     + "capture display to \(physical.width)x\(physical.height).")
        } else {
            Log.info("[canvas] capture display covers this Mac; full-screen is 1:1")
        }
    }

    /// Non-overlapping tiles. Non-overlap is the whole point: the crop shows
    /// whatever is at those coordinates, so two windows sharing pixels would
    /// each show the other.
    static func tileLayout(count: Int, on display: RemoteDisplay) -> [CGRect] {
        guard count > 0 else { return [] }
        let columns = Int(ceil(Double(count).squareRoot()))
        let rows = Int(ceil(Double(count) / Double(columns)))
        // Each edge rounded once, and a tile's size the distance between its
        // own two. Rounding the origin and the size apart let a tile end a
        // pixel inside the next (five across 1280) or past the display (two
        // across 1001).
        let xs = (0...columns).map {
            (CGFloat(display.x) + CGFloat($0) * CGFloat(display.width) / CGFloat(columns)).rounded()
        }
        let ys = (0...rows).map {
            (CGFloat(display.y) + CGFloat($0) * CGFloat(display.height) / CGFloat(rows)).rounded()
        }

        return (0..<count).map { index in
            let column = index % columns
            let row = index / columns
            return CGRect(x: xs[column], y: ys[row],
                          width: xs[column + 1] - xs[column],
                          height: ys[row + 1] - ys[row])
        }
    }

    /// The capture display, in the host's virtual-desktop coordinates: the
    /// tile a window on its own has.
    static func displayRect(_ display: RemoteDisplay) -> CGRect {
        CGRect(x: display.x, y: display.y, width: display.width, height: display.height)
    }

    /// The stream window in front: the one with the keyboard, else the
    /// highest on screen, else any. Where a note for no window in particular
    /// is said, and what a window added to the stream steps away from. None
    /// that is closing: still the key window then, it took the note with it.
    private var frontAppWindow: AppWindow? {
        let open = appWindows.filter { !isGoing($0) }
        if let key = open.first(where: { $0.hasKeyboard }) { return key }
        for window in windowsInOrder() {
            if let match = open.first(where: { $0.window === window }) { return match }
        }
        return open.first
    }

    /// SolStream's windows, the one in front first. Not private, for the tests.
    var windowsInOrder: () -> [NSWindow] = { NSApp.orderedWindows }

    /// It is closing, or the window it belongs to is, which takes it along:
    /// off the screen a moment before it is off the list.
    private func isGoing(_ appWindow: AppWindow) -> Bool {
        var next: AppWindow? = appWindow, seen: Set<UInt64> = []
        // Each once: the PC says what belongs to what.
        while let window = next, seen.insert(window.remoteWindowID).inserted {
            if window.isGoing { return true }
            next = window.ownerID.flatMap { id in appWindows.first { $0.remoteWindowID == id } }
        }
        return false
    }

    // MARK: - Adding to a running stream

    /// What adding a PC window to the stream comes to. See `addition`.
    enum StreamAddition: Equatable {
        /// It is streamed already.
        case alreadyStreamed
        /// The host holds no more windows than this at once.
        case full
        /// Nowhere on the capture display is free, even shrunk.
        case noRoom
        /// Open it here: the client area, in capture-display pixels.
        case add(CGRect)
    }

    /// Where `target` would go on a stream already showing `streamed`, as
    /// `(PC window, what it covers)`. Pure, for the tests.
    ///
    /// Asked for at its own size with its frame on top, wherever nothing
    /// streamed is, and smaller if it has to be; see `TileAllocator`.
    static func addition(of target: RemoteWindow, to streamed: [(id: UInt64, occupied: CGRect)],
                         canvas: CGRect) -> StreamAddition {
        if streamed.contains(where: { $0.id == target.id }) { return .alreadyStreamed }
        guard streamed.count < TileAllocator.maxWindows else { return .full }
        let caption = CGFloat(target.naturalCaptionInset)
        var size = target.naturalSize
        if size.width < 1 || size.height < 1 {
            // A host that says nothing of its size: half the display.
            size = CGSize(width: canvas.width / 2, height: canvas.height / 2)
        }
        let wanted = CGSize(width: size.width, height: size.height + caption)
        guard let frame = TileAllocator.allocate(canvas: canvas, inUse: streamed.map(\.occupied),
                                                 wanted: wanted),
              frame.height > caption + 1 else { return .noRoom }
        return .add(CGRect(x: frame.minX, y: frame.minY + caption,
                           width: frame.width, height: frame.height - caption))
    }

    /// A window was added, closed or placed: every other one holds itself to
    /// its room again. See `AppWindow.room`.
    private func neighboursChanged(except id: UInt64? = nil) {
        for appWindow in appWindows where appWindow.remoteWindowID != id {
            appWindow.neighboursChanged()
        }
    }

    /// Open `target` beside what is already streamed, on a part of the
    /// capture display nobody else is using.
    ///
    /// Nothing happens if it is on screen already but bringing it forward.
    /// With the host's eight windows held, or no room left on its display, it
    /// is said in the window in front and nothing else changes. The windows
    /// already open keep everything they are showing, and may no longer grow
    /// into what the new one takes.
    /// - Parameter quietly: over a live picture, the window is not seen until
    ///   the PC's window is on its tile, rather than with a card over it
    ///   meanwhile: for a window the PC opened, which should just appear. Nor
    ///   is it made key with another Mac app in front, and a full stream or no
    ///   room is only logged, never said in a note.
    /// - Parameter beside: see `AppWindow.show`.
    /// - Returns: the window opened for it, if one was.
    @discardableResult
    func addToStream(_ target: RemoteWindow, quietly: Bool = false,
                     link: AppLink? = nil, beside: Bool = false) -> AppWindow? {
        let gate = currentAddGate
        guard case .open(let hidesCard) = gate, let display = streamDisplay else {
            if case .refuse(let reason) = gate {
                Log.error("[app] not adding \"\(target.title)\": \(reason)")
            }
            return nil
        }
        let canvas = Self.displayRect(display)
        let streamed = appWindows.map { (id: $0.remoteWindowID, occupied: $0.occupied) }
        switch Self.addition(of: target, to: streamed, canvas: canvas) {
        case .alreadyStreamed:
            Log.info("[app] \"\(target.title)\" is streamed already; bringing it forward")
            if let window = appWindows.first(where: { $0.remoteWindowID == target.id })?.window {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }
            return nil
        case .full:
            Log.error("[app] not adding \"\(target.title)\": \(appWindows.count) windows "
                      + "are streamed, the most the PC holds")
            // Not for a window the PC opened by itself: nobody asked for it.
            if !quietly, let text = Self.refusal(.full, adding: target.title) {
                frontAppWindow?.tell(text)
            }
            return nil
        case .noRoom:
            Log.error("[app] not adding \"\(target.title)\": no room left on the capture display")
            if !quietly, let text = Self.refusal(.noRoom, adding: target.title) {
                frontAppWindow?.tell(text)
            }
            return nil
        case .add(let tile):
            guard let appWindow = addAppWindow(target: target, tile: tile, link: link,
                                               whenPlaced: quietly && hidesCard,
                                               quietly: quietly, beside: beside)
            else { return nil }
            // The windows already there may no longer grow into what this
            // one has taken.
            neighboursChanged(except: target.id)
            // `presentApps` does these once for all its windows, after the
            // session has started; this one joins a session already going.
            appWindow.inputBecameLive()
            // Only over a picture that is coming now: a stream that has
            // stalled or is waiting keeps the card, and `.live` takes it down
            // with everyone else's.
            if hidesCard { appWindow.hideStatus() }
            return appWindow
        }
    }

    /// `addGate`, for the stream as it is now.
    private var currentAddGate: AddGate {
        Self.addGate(streaming: session != nil && agent != nil && streamDisplay != nil
                         && !appWindows.isEmpty,
                     recovering: recoveringMedia, connectionLost: connectionLostShown,
                     ended: streamEnded, pictureLive: pictureLive)
    }

    /// Whether a window may be added to the stream now, and whether its card
    /// comes straight down. See `addGate`.
    enum AddGate: Equatable {
        case refuse(String)
        case open(hidesCard: Bool)
    }

    /// Not to a stream that is not there, is being got back, or has been said
    /// to have ended: the new window would show a picture that is not coming.
    /// Pure, for the tests.
    static func addGate(streaming: Bool, recovering: Bool, connectionLost: Bool,
                        ended: Bool, pictureLive: Bool) -> AddGate {
        guard streaming else { return .refuse("nothing is streaming now") }
        guard !connectionLost, !ended else { return .refuse("the stream has ended") }
        guard !recovering else { return .refuse("the stream is being restarted") }
        return .open(hidesCard: pictureLive)
    }

    /// What a window not added says, for `name`; nil when it is added, or is
    /// on screen already and only comes forward.
    static func refusal(_ addition: StreamAddition, adding name: String) -> String? {
        switch addition {
        case .full:
            return "SolStream can show \(TileAllocator.maxWindows) windows from a PC at once. "
                + "Close one to add \(name)."
        case .noRoom:
            return "There's no room left on the PC's display for \(name). "
                + "Close a window or make one smaller, then try again."
        case .add, .alreadyStreamed:
            return nil
        }
    }

    // MARK: - Add App

    /// Whether Add App may be chosen: over a stream windows can be added to,
    /// and not while an app is being started on the PC for it already -- the
    /// PC answers one launch at a time, and a second would wait behind it.
    static func addAppAllowed(gate: AddGate, launching: Bool) -> Bool {
        guard case .open = gate else { return false }
        return !launching
    }

    /// The PC's open windows Add App lists: not the ones streamed already,
    /// nor the dialogs shown over them. Pure, for the tests.
    static func addable(_ windows: [RemoteWindow], streamed: Set<UInt64>) -> [RemoteWindow] {
        windows.filter { !streamed.contains($0.id) }
    }

    /// Every PC window on screen here: the streamed ones and the dialogs
    /// shown over them.
    private var streamedWindowIDs: Set<UInt64> {
        Set(appWindows.flatMap { [$0.remoteWindowID] + $0.ownedWindows.map(\.remoteWindowID) })
    }

    /// The app a window opened by process `pid` belongs to: the link of the
    /// window it goes with (`parent`) when that is the same process's, else of
    /// any streamed window of that process. Nil for another program's window
    /// -- a browser a click opened is not the app streamed. Pure, for the
    /// tests.
    static func inheritedLink(pid: Int, parent: UInt64,
                              among windows: [(id: UInt64, pid: Int, link: AppLink?)]) -> AppLink? {
        let same = windows.filter { $0.pid == pid }
        return same.first(where: { $0.id == parent })?.link ?? same.lazy.compactMap(\.link).first
    }

    /// Whether there is anywhere for a window not seen yet -- the one an app
    /// is about to be started for -- on a stream already covering `streamed`.
    /// Asked before the launch, so no app is started on the PC with no room
    /// for it here. Pure, for the tests.
    static func roomForAnother(streamed: [CGRect], canvas: CGRect) -> StreamAddition {
        guard streamed.count < TileAllocator.maxWindows else { return .full }
        guard let frame = TileAllocator.allocate(canvas: canvas, inUse: streamed,
                                                 wanted: TileAllocator.minimumSize) else {
            return .noRoom
        }
        return .add(frame)
    }

    /// Why nothing can be added now, said for the person who asked; nil when
    /// something can. With `target`, for that window in particular.
    private func addRefusal(for target: RemoteWindow?) -> String? {
        guard case .open = currentAddGate, let display = streamDisplay else {
            return recoveringMedia || canvasChange == .making
                ? "The stream is restarting. Add the app once the picture is back."
                : "The stream has ended, so nothing can be added to it."
        }
        let canvas = Self.displayRect(display)
        guard let target else {
            return Self.refusal(Self.roomForAnother(streamed: appWindows.map(\.occupied),
                                                    canvas: canvas),
                                adding: "another window")
        }
        let streamed = appWindows.map { (id: $0.remoteWindowID, occupied: $0.occupied) }
        return Self.refusal(Self.addition(of: target, to: streamed, canvas: canvas),
                            adding: target.title)
    }

    /// Add App: the picker for the PC being streamed, over the stream, to add
    /// a window beside the rest. Back puts it away and changes nothing.
    @objc private func addApp() {
        if let addPicker {
            addPicker.show()
            return
        }
        guard Self.addAppAllowed(gate: currentAddGate, launching: addingLaunch != nil),
              let host = streamHost, let agent else { return }
        showAddPicker(host: host, agent: agent)
    }

    /// Asks the PC for its lists again, while Add App's picker is up.
    private(set) var refillAddPicker: (() -> Void)?

    /// Not `showPicker`, which takes the connection over for a picker a
    /// stream starts from: its callbacks would replace the stream's, and
    /// what is picked there opens a media session of its own, which ends
    /// this one. This one only lists, and hands what is picked to `add`.
    func showAddPicker(host: String, agent: AgentConnection) {
        let picker = AppPicker(host: host, adding: true, onChoose: { [weak self, weak agent] choice in
            guard let self, let agent, let picker = self.addPicker else { return }
            self.add(choice, host: host, agent: agent,
                     link: AppLink.of(choice, host: host, apps: self.addPickerApps),
                     report: self.report(on: picker))
        }, onCancel: { [weak self] in
            self?.closeAddPicker()
        })
        picker.onCloseButton = { [weak self] in self?.closeAddPicker() }
        picker.agent = agent
        picker.onAddToDock = { [weak self, weak agent, weak picker] choice in
            guard let self, let agent else { return }
            var windowID: UInt64?
            if case .running(let window) = choice { windowID = window.id }
            self.addToDock(AppLink.of(choice, host: host, apps: self.addPickerApps),
                           windowID: windowID, agent: agent, over: picker?.window)
        }
        picker.onQuit = { [weak self, weak agent, weak picker] window, force in
            guard let self, let agent, let picker else { return }
            self.quitFromPicker(window, force: force, agent: agent, picker: picker)
        }
        picker.window.title = pcLabel(host)
        addPicker = picker
        addPickerApps = []
        showList(picker, false)

        // Both lists, as the other picker asks for them: the Start Menu once,
        // and the windows again whenever the PC says one opened or closed.
        var hasWindows = false
        let fill = ListFill { [weak self, weak agent, weak picker] includeApps, answered in
            guard let self, let agent, let picker, self.addPicker === picker else { return }
            // Down, the PC is asked nothing: an empty answer comes back at
            // once, and the list said nothing was open there.
            guard agent.isSessionUp else {
                _ = answered(false)
                self.sayOffline(on: picker, agent: agent)
                return
            }
            // Those it failed to give, or gave none of, are asked for again.
            let asksApps = includeApps || self.addPickerApps.isEmpty
            let show: ([RemoteWindow]?, [RemoteApp]?) -> Void = { [weak self] windows, apps in
                DispatchQueue.main.async {
                    guard let self, self.addPicker === picker else { return }
                    // Kept first: what is asked next goes by it.
                    if let apps, !apps.isEmpty { self.addPickerApps = apps }
                    let asksAgain = answered(apps?.isEmpty == false)
                    // Dropped while it was asked: no answer, not "none".
                    guard agent.isSessionUp else {
                        return self.sayOffline(on: picker, agent: agent)
                    }
                    guard let windows else {
                        Log.error("[app] \(host) gave no list of its windows")
                        if !asksAgain { picker.fetchIconsSoon() }
                        // Over a list from before, nothing: that one stands.
                        if !asksAgain, !hasWindows || picker.isIncomplete {
                            picker.listFailed("\(self.pcLabel(host)) didn't send its list of "
                                + "windows and apps.", wayOut: "Choose Cancel, then Add App again.")
                        }
                        return
                    }
                    let incomplete = asksApps && apps == nil && self.addPickerApps.isEmpty
                    let addable = self.addable(windows)
                    // Nothing to show yet, and more on its way: still asking.
                    if asksAgain, incomplete, addable.isEmpty { return }
                    hasWindows = true
                    picker.present(windows: addable, apps: self.addPickerApps,
                                   complete: !incomplete)
                    if incomplete, !asksAgain {
                        Log.error("[app] \(host) gave no list of its apps")
                        picker.listFailed("\(self.pcLabel(host)) didn't send its list of apps.",
                                          wayOut: "Choose Cancel, then Add App again.")
                    }
                }
            }
            agent.windows { [weak self] windows in
                guard windows != nil, asksApps else { return show(windows, nil) }
                DispatchQueue.main.async {
                    guard let self, self.addPicker === picker else { return }
                    guard agent.isSessionUp else { return show(windows, nil) }
                    agent.apps { show(windows, $0) }
                }
            }
        }
        refillAddPicker = { fill(apps: false) }
        picker.onAskAgain = { fill(apps: true) }
        // The stream asks for no lists of its own (see `presentApps`), so
        // this is the picker's until it is put away.
        agent.onWindowsChanged = { [weak agent] in
            // Not behind a launch: the list would come only once the launch
            // is answered, and the picker holds its list while one is out.
            guard agent?.isLaunching != true else { return }
            fill(apps: false)
        }
        fill(apps: true)
    }

    /// Those of `windows` on no window here yet.
    private func addable(_ windows: [RemoteWindow]) -> [RemoteWindow] {
        Self.addable(windows, streamed: Set(appWindows.flatMap {
            [$0.remoteWindowID] + $0.ownedWindows.map(\.remoteWindowID)
        }))
    }

    /// Add App's list, with the connection to the PC down. `onReconnected`
    /// fills it once the PC is back.
    private func sayOffline(on picker: AppPicker, agent: AgentConnection) {
        // A failure said already, of an app just chosen, is the news; and one
        // of the connection's until there is no connection to wait for.
        guard addPicker === picker, !picker.isOpening,
              Self.maySayOffline(failure: picker.failureShown,
                                 reconnecting: agent.willReconnect) else { return }
        if agent.willReconnect {
            picker.showWaiting("Reconnecting to \(pcLabel(agent.hostName))…")
        } else {
            picker.showFailure(Self.openFailedOffline(host: pcLabel(agent.hostName),
                                                      reconnecting: false,
                                                      lastFailure: agent.lastFailureMessage),
                               isConnection: true)
        }
    }

    /// Whether the connection's news may take the place of the failure on
    /// Add App's list. Pure, for the tests.
    static func maySayOffline(failure: AppPicker.Failure?, reconnecting: Bool) -> Bool {
        switch failure {
        case nil: return true
        case .list: return true
        case .connection: return !reconnecting
        case .open: return false
        }
    }

    /// Put Add App's picker away. The stream goes on as it was; an app being
    /// started from it is still added once it has a window (see `add`).
    private func closeAddPicker() {
        guard let picker = addPicker else { return }
        addPicker = nil
        addPickerApps = []
        refillAddPicker = nil
        picker.onCloseButton = nil
        picker.close()
        agent?.onWindowsChanged = nil
    }

    /// How an add says how it is going.
    struct AddReport {
        let busy: (String) -> Void
        let failed: (String) -> Void
        /// Just before the window opens, so that it, not the picker, ends up
        /// in front.
        let adding: () -> Void
        /// The app's window is known, whether or not there is room for it.
        var found: (RemoteWindow) -> Void = { _ in }
    }

    /// On Add App's picker while it is up; once it has been put away, a
    /// failure is said on the stream window in front.
    private func report(on picker: AppPicker) -> AddReport {
        AddReport(busy: { [weak self, weak picker] text in
            guard let self, let picker, self.addPicker === picker else { return }
            picker.showBusy(text)
        }, failed: { [weak self, weak picker] text in
            guard let self else { return }
            Log.error("[app] not added: \(text)")
            if let picker, self.addPicker === picker {
                picker.clearBusy()
                if let agent = self.agent, !agent.isSessionUp {
                    // As `failOpen` says it: with no connection every request
                    // fails at once, and the app was blamed for it.
                    picker.showFailure(Self.openFailedOffline(host: self.pcLabel(agent.hostName),
                                                              reconnecting: agent.willReconnect,
                                                              lastFailure: agent.lastFailureMessage),
                                       isConnection: true)
                } else {
                    picker.showFailure(text)
                }
                self.refillAddPicker?()
            } else {
                self.frontAppWindow?.tell(text)
            }
        }, adding: { [weak self] in
            self?.closeAddPicker()
        })
    }

    /// Add `choice` to the stream running: an open window as it is; an
    /// installed app once it has been started and has a window, or the
    /// window it has open already. Never a stream of its own.
    ///
    /// One launch at a time. The PC answers it only once the app has a
    /// window, up to half a minute, and answers nothing else on the channel
    /// meanwhile: the stream windows hold what can wait until then (see
    /// `AgentConnection.isLaunching`), and their picture, which goes another
    /// way, carries on. The picker put away meanwhile leaves the launch going,
    /// and the app's window is still added when it comes: it has been started
    /// on the PC either way, and left there it would be on a display nobody
    /// can see.
    private func add(_ choice: AppPicker.Choice, host: String, agent: AgentConnection,
                     link: AppLink, beside: Bool = false, report: AddReport) {
        // Before anything is asked of the PC: an app started with no room for
        // it here would be left running there for nothing.
        if let refusal = addRefusal(for: nil) { return report.failed(refusal) }
        // The stream asked for, not whichever is running when the PC answers:
        // Switch App keeps the connection, and the next stream is another.
        let stream = streamsOpened
        let place: (RemoteWindow) -> Void = { [weak self] target in
            guard let self, self.agent === agent, self.streamsOpened == stream else {
                Log.info("[app] not adding \"\(target.title)\": the stream it was for has ended")
                return
            }
            report.found(target)
            if let refusal = self.addRefusal(for: target) { return report.failed(refusal) }
            report.adding()
            Log.info("[app] adding \"\(target.title)\" (window \(target.id)) to the stream")
            self.addToStream(target, link: link, beside: beside)
        }
        switch choice {
        case .running(let window):
            place(window)
        case .launch(let app):
            guard addingLaunch == nil else {
                // Not `report.failed`: that would take down the progress of
                // the launch going, which is still coming.
                Log.info("[app] not adding \"\(app.name)\": \(addingLaunch ?? "another app") "
                         + "is still starting on \(pcLabel(host))")
                NSSound.alert()
                return
            }
            addingLaunch = app.name
            // The full rate first, if the PC was asked for less: asked behind
            // the launch, it would wait for it. See `HiddenRate`.
            refreshHiddenRate()
            let done: () -> Void = { [weak self] in
                self?.addingLaunch = nil
                self?.refreshHiddenRate()
                // It waited, if this was somebody's own Add App.
                self?.bringBackNext()
            }
            // Open already: that window, as the other picker does.
            report.busy("Opening \(app.name) on \(pcLabel(host))…")
            agent.windows { [weak self] windows in
                DispatchQueue.main.async {
                    guard let self, self.agent === agent else { return done() }
                    guard let windows else {
                        done()
                        return report.failed(Self.noWindowList(host: self.pcLabel(host)))
                    }
                    // Among the windows not streamed yet: one on screen already
                    // is brought forward, not added, and asking for its app
                    // again wants another window of it.
                    let streamed = self.streamedWindowIDs
                    if let existing = LaunchMatch.existing(
                        app.name, path: app.path,
                        in: Self.addable(windows, streamed: streamed),
                        installed: self.addPickerApps) {
                        Log.info("[app] \"\(app.name)\" is already open; adding "
                                 + "\"\(existing.title)\"")
                        done()
                        return place(existing)
                    }
                    self.launch(app: app, host: host, agent: agent,
                                knownPIDs: Set(windows.map(\.pid)), streamed: streamed,
                                busy: report.busy,
                                opened: { done(); place($0) },
                                failed: { done(); report.failed($0) })
                }
            }
        }
    }

    /// A launcher for the PC being streamed, clicked while Add App is up: its
    /// app is added, as though it had been picked there.
    private func addFromLink(_ link: AppLink, host: String, agent: AgentConnection,
                             picker: AppPicker) {
        picker.show()
        guard !picker.isOpening, addingLaunch == nil, !addingFromLink else {
            Log.info("[app] not adding \"\(link.name)\": something else is opening already")
            NSSound.alert()
            return
        }
        addingFromLink = true
        let report = report(on: picker)
        let cached = addPickerApps
        agent.windows { [weak self] windows in
            let found: ([RemoteApp]?) -> Void = { apps in
                DispatchQueue.main.async {
                    self?.addingFromLink = false
                    guard let self, self.addPicker === picker else { return }
                    // No answer is not a PC without the app.
                    guard let windows, let apps else {
                        return report.failed("\(self.pcLabel(host)) didn't send its list of windows "
                                             + "and apps. Try again.")
                    }
                    guard let choice = Self.choice(for: link, windowID: nil, windows: windows,
                                                   apps: apps) else {
                        return report.failed("\(link.name) isn't on \(self.pcLabel(host)) any "
                                             + "more. Choose another app.")
                    }
                    picker.highlight(choice)
                    self.add(choice, host: host, agent: agent, link: link, report: report)
                }
            }
            if cached.isEmpty { agent.apps(completion: found) } else { found(cached) }
        }
    }

    // MARK: - Try Again, with several windows

    /// A window that was streamed when Try Again closed them all.
    struct LeftOpen: Equatable {
        var link: AppLink?
        let windowID: UInt64
        let windowClass: String
        let pid: Int

        /// The same, on a PC found at another address.
        func at(_ address: String) -> LeftOpen {
            var there = self
            there.link?.host = address
            return there
        }
    }

    /// Of the windows that were `open`, those to come back beside the one
    /// Try Again opens first. One with no app to name is a window the PC opened
    /// by itself, a dialog or a browser's, and comes only if it is still
    /// there. Pure, for the tests.
    static func leftOpen(_ open: [LeftOpen], besides windowID: UInt64?,
                         opening link: AppLink?) -> [LeftOpen] {
        // Back to the list: whatever is chosen there is what was wanted.
        guard link != nil else { return [] }
        return open.filter { $0.windowID != windowID }
    }

    private static func leftOpen(_ window: AppWindow) -> LeftOpen {
        LeftOpen(link: window.link, windowID: window.remoteWindowID,
                 windowClass: window.windowClass, pid: window.pid)
    }

    /// Its window, if the PC still has it: the number alone may be another's
    /// by now.
    static func stillThere(_ left: LeftOpen, in windows: [RemoteWindow]) -> RemoteWindow? {
        windows.first {
            $0.id == left.windowID && !AppWindow.isAnotherWindow(
                windowClass: left.windowClass, pid: left.pid, now: $0)
        }
    }

    /// What to open for one of them: its window, while the PC still has it,
    /// or its app -- once, however many windows of it there were, since an app
    /// started again opens its own. Nil when there is nothing to bring back.
    static func choice(for left: LeftOpen, windows: [RemoteWindow], apps: [RemoteApp],
                       streamed: [AppLink]) -> AppPicker.Choice? {
        if let window = stillThere(left, in: windows) { return .running(window) }
        guard let link = left.link, !streamed.contains(where: { $0.likelySameApp(as: link) }) else {
            return nil
        }
        return link.choice(windows: windows, apps: apps)
    }

    /// Whether the stream can take a window now: until every one here has its
    /// place, the first counts as covering the whole display, and there is no
    /// room beside it.
    private var takesWindowsBack: Bool {
        pictureLive && addingLaunch == nil && !recoveringMedia && !retryAsked
            && agent?.isConnected == true && !appWindows.isEmpty
            && appWindows.allSatisfy(\.isPlaced)
    }

    /// Bring back the next window Try Again closed, once the stream can take
    /// one. It stays first in `bringingBack` until it is here or cannot come:
    /// a stream just lost is easily lost again, and what is left goes on when
    /// the picture is back. Asked again, therefore, whenever any of what
    /// `takesWindowsBack` goes by may have changed.
    private func bringBackNext() {
        guard !isBringingBack, let left = bringingBack.first, takesWindowsBack,
              let agent, let host = streamHost else { return }
        isBringingBack = true
        let stream = streamsOpened
        var windowID = left.windowID
        // Here, or not to be had: on to the next.
        let settled: () -> Void = { [weak self] in
            guard let self, self.streamsOpened == stream else { return }
            self.bringingBack.removeAll { $0.windowID == windowID }
            self.bringBackTries = 0
            DispatchQueue.main.async {
                guard self.streamsOpened == stream else { return }
                self.isBringingBack = false
                self.bringBackNext()
            }
        }
        agent.windows { [weak self] windows in
            agent.apps { apps in
                DispatchQueue.main.async {
                    guard let self, self.agent === agent, self.streamsOpened == stream else { return }
                    // Lost again, or the person is adding an app meanwhile.
                    guard self.takesWindowsBack else {
                        self.isBringingBack = false
                        return
                    }
                    // No apps is no answer, not a PC without any; see
                    // `openPending`. Nor is no list of windows one without the
                    // window: it would be started a second time.
                    guard let windows, let apps, !apps.isEmpty else {
                        self.isBringingBack = false
                        self.bringBackTries += 1
                        guard self.bringBackTries < 5 else {
                            Log.error("[app] the PC does not list its apps; not bringing back "
                                      + "\(self.bringingBack.count) window(s)")
                            self.bringingBack = []
                            return
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                            self?.bringBackNext()
                        }
                        return
                    }
                    let choices = Self.addable(windows, streamed: self.streamedWindowIDs)
                    guard let choice = Self.choice(for: left, windows: choices, apps: apps,
                                                   streamed: self.appWindows.compactMap(\.link))
                    else { return settled() }
                    let link = left.link ?? AppLink.of(choice, host: host, apps: apps)
                    Log.info("[app] bringing \"\(link.name)\" back beside the rest")
                    self.add(choice, host: host, agent: agent, link: link, beside: true, report: AddReport(
                        busy: { _ in
                            // Once the launch has gone out: held until it is
                            // answered, and then ahead of all else, since the
                            // app has come forward by then.
                            DispatchQueue.main.async { self.focusWindowInUse() }
                        },
                        failed: { text in
                            // Started or not, it may have come forward there.
                            self.focusWindowInUse()
                            Log.error("[app] \"\(link.name)\" did not come back: \(text)")
                            guard self.takesWindowsBack else {
                                self.isBringingBack = false
                                return
                            }
                            // Nor would another window of it, half a minute
                            // later each time.
                            if case .launch = choice {
                                self.bringingBack.removeAll {
                                    $0.link.map { $0.likelySameApp(as: link) } ?? false
                                }
                            }
                            settled()
                        }, adding: settled, found: { window in
                            // Started, and to be found by its window from here
                            // on: with a title that does not name the app, it
                            // would be started again after a stream restart.
                            guard let at = self.bringingBack.firstIndex(where: {
                                $0.windowID == windowID
                            }) else { return }
                            windowID = window.id
                            self.bringingBack[at] = LeftOpen(
                                link: link, windowID: window.id, windowClass: window.className,
                                pid: window.pid)
                        }))
                }
            }
        }
    }

    // MARK: - Fewer pictures while none are seen

    /// Ask the PC for fewer pictures once every stream window has been out of
    /// sight for a while, and for the full rate the moment one is seen; see
    /// `HiddenRate`. Asked again whenever a window is seen or hidden, opens
    /// or closes, a launch starts or ends, or a new session starts.
    ///
    /// Only of a host that said it takes it, and only with a session to ask
    /// about: during a restart the next session settles it.
    private func refreshHiddenRate() {
        hiddenRateCheck?.cancel()
        hiddenRateCheck = nil
        guard !appWindows.isEmpty else { return }
        let anyShown = appWindows.contains { $0.isShown }
        // Whatever the PC takes, and with or without a session just now.
        stayAwake.seen(anyShown)
        guard let session, session.hostTakesRateCap, let agent else { return }
        let action = hiddenRate.update(anyShown: anyShown,
                                       launching: addingLaunch != nil || agent.isLaunching,
                                       now: ProcessInfo.processInfo.systemUptime)
        // Sent without waiting on the reply: a `rate` that fails means the
        // channel dropped, and the host then ends the session, so nothing stays capped.
        switch action {
        case .none:
            break
        case .check(let after):
            let check = DispatchWorkItem { [weak self] in self?.refreshHiddenRate() }
            hiddenRateCheck = check
            DispatchQueue.main.asyncAfter(deadline: .now() + after, execute: check)
        case .lower:
            Log.info("[stream] no stream window has been seen for "
                     + "\(Int(HiddenRate.delay)) s; asking for \(HiddenRate.hiddenRate) fps")
            agent.setFrameRateCap(HiddenRate.hiddenRate)
        case .restore:
            Log.info("[stream] a stream window is "
                     + (anyShown ? "seen again" : "about to be needed: an app is starting")
                     + "; asking for the full rate")
            agent.setFrameRateCap(0)
        }
    }

    // MARK: - Following the windows a streamed app opens

    /// The host says a streamed application opened `opened`: show it, by
    /// itself, as the app would show it on the PC. A dialog on the capture
    /// display is shown over its window where it is (`Follow.Decision.mirror`);
    /// anything else -- a dialog elsewhere, a browser window a click opened --
    /// is added to the stream on a tile of its own. Every decision is logged,
    /// with the window's title, id and why.
    func follow(_ opened: OpenedWindow, agent: AgentConnection) {
        let what = Follow.describe(opened)
        let gate = Self.addGate(streaming: session != nil && streamDisplay != nil
                                    && !appWindows.isEmpty,
                                recovering: recoveringMedia, connectionLost: connectionLostShown,
                                ended: streamEnded, pictureLive: pictureLive)
        guard case .open = gate, let display = streamDisplay else {
            if case .refuse(let reason) = gate {
                // The PC tells of each window once. A dialog that opened while
                // the stream was away left its app ignoring clicks, unseen.
                let later = !appWindows.isEmpty && !connectionLostShown
                if later { missedOpens.add(opened) }
                Log.info("[follow] \(later ? "not yet" : "not") following \(what): \(reason)")
            }
            return
        }
        let streamed = Set(appWindows.map(\.remoteWindowID))
        let mirrored = Set(appWindows.flatMap {
            $0.ownedWindows.map(\.remoteWindowID) + $0.deferredOwned.map(\.id)
        })
        switch Follow.decide(opened, streamed: streamed, mirrored: mirrored,
                             display: Self.displayRect(display)) {
        case .ignore(let reason):
            Log.info("[follow] not following \(what): \(reason)")
        case .mirror:
            guard let parent = appWindows.first(where: { $0.remoteWindowID == opened.parent }),
                  !parent.isGoing else {
                Log.info("[follow] not following \(what): the window it goes with is closing")
                return
            }
            guard parent.metalView?.isShowingError != true else {
                Log.info("[follow] not following \(what): the window it goes with is showing an error")
                return
            }
            guard parent.mirror(opened) != nil else {
                if parent.deferredOwned.contains(where: { $0.id == opened.id }) {
                    Log.info("[follow] holding \(what) until its window comes back from the Dock")
                } else {
                    Log.info("[follow] not following \(what): its window could not show a dialog")
                }
                return
            }
            Log.info("[follow] showing \(what) over its window: it is a dialog on the capture "
                     + "display, so nothing on the PC moves")
        case .tile(let reason):
            // Where it is now, its title bar, and the size it will be on the
            // capture display, as the picker would have it: the push is a
            // moment old, and a window carried onto a display of another
            // scale grows. A dialog is not in that list, so the host is
            // asked about it alone.
            agent.windows { [weak self, weak agent] listed in
                if let found = listed?.first(where: { $0.id == opened.id }) {
                    DispatchQueue.main.async {
                        self?.followOnATile(opened, as: found, from: agent, answered: true,
                                            reason: reason)
                    }
                    return
                }
                agent?.windowStatus(id: opened.id) { [weak self] status in
                    let shown = status.map { $0.isAlive && $0.isVisible && !$0.isMinimized } ?? false
                    let target = shown ? RemoteWindow.following(opened, status: status) : nil
                    DispatchQueue.main.async {
                        self?.followOnATile(opened, as: target, from: agent,
                                            answered: status != nil, reason: reason)
                    }
                }
            }
        }
    }

    /// A minimized window returned from the Dock with dialogs that opened while
    /// it was away: route them through `missedOpens` and `followMissed()` so
    /// transient disconnects, error cards, and off-display moves all follow
    /// the same rules.
    func followDeferred(_ waiting: [OpenedWindow]) {
        for opened in waiting { missedOpens.add(opened) }
        followMissed()
    }

    /// The picture is back: what opened meanwhile, where it is by now.
    func followMissed() {
        guard let agent else { return }
        for opened in missedOpens.takeAll() {
            agent.windowStatus(id: opened.id) { [weak self, weak agent] status in
                DispatchQueue.main.async {
                    guard let self, let agent, self.agent === agent else { return }
                    // No answer is a connection gone, not a window: asked
                    // about again with the next picture.
                    guard let status else { return self.missedOpens.add(opened) }
                    guard status.isAlive, status.isVisible, !status.isMinimized else {
                        Log.info("[follow] not following \(Follow.describe(opened)): it went "
                                 + "while the stream was away")
                        return
                    }
                    self.follow(status.frame.map(opened.moved(to:)) ?? opened, agent: agent)
                }
            }
        }
    }

    /// - Parameters:
    ///   - target: the window as the host last found it; nil when it has gone,
    ///     or the host did not answer (`answered` false).
    private func followOnATile(_ opened: OpenedWindow, as target: RemoteWindow?,
                               from asked: AgentConnection?, answered: Bool, reason: String) {
        let what = Follow.describe(opened)
        guard let target else {
            // As in `followMissed`: asked about again with the next picture --
            // of this stream, not one opened since.
            if !answered, let asked, asked === agent, !appWindows.isEmpty, !connectionLostShown {
                missedOpens.add(opened)
            }
            Log.info("[follow] not following \(what): "
                     + (answered ? "it has gone again" : "the PC did not answer"))
            return
        }
        // Asked again: the stream may have changed in the wait.
        guard appWindows.contains(where: { $0.remoteWindowID == opened.parent }) else {
            Log.info("[follow] not following \(what): the window it goes with has closed")
            return
        }
        if let display = streamDisplay {
            let streamed = appWindows.map { (id: $0.remoteWindowID, occupied: $0.occupied) }
            switch Self.addition(of: target, to: streamed, canvas: Self.displayRect(display)) {
            case .add:
                break
            case .alreadyStreamed:
                Log.info("[follow] not following \(what): it is shown here already")
                return
            case .full:
                Log.info("[follow] not following \(what): \(appWindows.count) windows are "
                         + "streamed, the most the PC holds")
                return sayNotShown(.full, opened)
            case .noRoom:
                Log.info("[follow] not following \(what): no room left on the capture display")
                return sayNotShown(.noRoom, opened)
            }
        }
        // The app's own, as its other windows are: a launcher for it, Add to
        // Dock and Try Again name it, with its first window closed too.
        let link = Self.inheritedLink(pid: target.pid, parent: opened.parent,
                                      among: appWindows.map { ($0.remoteWindowID, $0.pid, $0.link) })
        guard let appWindow = addToStream(target, quietly: true, link: link) else { return }
        Log.info("[follow] added \(what) to the stream: \(reason)")
        if opened.owned { appWindow.ownerID = opened.parent }
    }

    /// Said in the window it was opened from. These follow the user's own click
    /// or key there: with a large window or one in full screen there is seldom
    /// room for a second, and a message or a new browser window opened from it
    /// seemed to do nothing.
    private func sayNotShown(_ addition: StreamAddition, _ opened: OpenedWindow) {
        guard let window = appWindows.first(where: { $0.remoteWindowID == opened.parent }),
              let text = Self.notShown(addition, title: opened.title,
                                       fullScreen: window.isFullScreen) else { return }
        window.tell(text, for: 10)
    }

    /// What is said of a window that opened on the PC and is not shown here;
    /// nil when it is. Pure, for the tests.
    static func notShown(_ addition: StreamAddition, title: String, fullScreen: Bool) -> String? {
        let own = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = own.isEmpty ? "Another window" : "“\(AppWindow.shortName(own, limit: 40))”"
        switch addition {
        case .noRoom:
            return "\(name) opened on the PC, but there's no room to show it. "
                + (fullScreen ? "Leave full screen, make" : "Make")
                + " this window smaller, then choose PC › Add App…"
        case .full:
            return "\(name) opened on the PC, but SolStream shows \(TileAllocator.maxWindows) "
                + "windows at once. Close one, then choose PC › Add App…"
        case .add, .alreadyStreamed:
            return nil
        }
    }

    // MARK: - Menu

    /// Move a menu item onto ⌃⌘, SolStream's own prefix.
    ///
    /// Bare ⌘ belongs to the streamed application: ⌘ is sent to Windows as
    /// Control, so ⌘W closes a browser tab over there and ⌘F opens Find. Leaving
    /// this application's own shortcuts on bare ⌘ would mean a Mac user reaching
    /// for "close this tab" got their whole session torn down instead.
    ///
    /// ⌘Q is the one exception and stays where macOS puts it: quitting has to
    /// work from anywhere, and a Windows application that wanted Ctrl+Q can be
    /// quit from its own menus.
    @discardableResult
    private static func reserve(_ item: NSMenuItem) -> NSMenuItem {
        item.keyEquivalentModifierMask = [.control, .command]
        return item
    }

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About SolStream",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(withTitle: "Check for Updates…",
                        action: #selector(checkForUpdates), keyEquivalent: "")
        appMenu.addItem(.separator())
        // ⌘, as in every Mac application, and not moved onto ⌃⌘: it is not
        // reserved the way ⌘Q is, so while a streamed window has the keyboard
        // it reaches the PC as Ctrl+, -- many Windows applications' own
        // settings -- and the menu bar, or the stream's popover, is the way in
        // from there.
        appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Reveal Log in Finder",
                        action: #selector(revealLog), keyEquivalent: "")
        appMenu.addItem(.separator())
        // Every Mac application's three, with their usual keys. ⌘H is not
        // reserved: from a streamed window it reaches the PC as Ctrl+H, as
        // every other ⌘ letter does, and from the picker or Settings it hides.
        appMenu.addItem(withTitle: "Hide SolStream",
                        action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Hide Others",
                        action: #selector(NSApplication.hideOtherApplications(_:)),
                        keyEquivalent: "h").keyEquivalentModifierMask = [.option, .command]
        appMenu.addItem(withTitle: "Show All",
                        action: #selector(NSApplication.unhideAllApplications(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit SolStream",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit exists so that ⌘V works.
        //
        // macOS routes cut/copy/paste/select-all through menu key equivalents:
        // with no Edit menu they are not merely missing from a menu bar nobody
        // looks at, they DO NOTHING. The token prompt says "Paste the line it
        // prints below" and pasting was impossible — a first connection to a new
        // host meant typing 32 hex characters by hand, or giving up.
        //
        // It does not collide with the streamed application. InputCapture's
        // local monitor runs ahead of menu key-equivalent matching and consumes
        // every ⌘ combination it forwards, so ⌘V in a streamed window still
        // reaches Windows as Ctrl+V; and while the picker or a prompt is
        // focused, no stream window is key, so the monitor is not even
        // installed and the menu handles it. Chosen with the mouse, an item
        // reaches the streamed application through `MetalView`'s actions.
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All",
                         action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Host carries everything that acts on the connection rather than on a
        // window, so "which PC am I on" never has to be inferred from a title bar.
        let hostMenuItem = NSMenuItem()
        let hostMenu = NSMenu(title: "PC")
        Self.reserve(hostMenu.addItem(withTitle: "Switch App…",
                                      action: #selector(switchApp), keyEquivalent: "o"))
        // ⌃⌘N, not ⇧⌘N: bare ⌘ goes to the PC, where Ctrl+Shift+N is a
        // browser's private window.
        Self.reserve(hostMenu.addItem(withTitle: "Add App…",
                                      action: #selector(addApp), keyEquivalent: "n"))
        Self.reserve(hostMenu.addItem(withTitle: "Disconnect",
                                      action: #selector(disconnectHost), keyEquivalent: "d"))
        hostMenu.addItem(withTitle: "Add App to Dock", action: #selector(addStreamToDock),
                         keyEquivalent: "")
        // A large send could be stopped only by closing its window: ⌃⌘.,
        // the Mac's own "stop" with SolStream's ⌃.
        // For files from the PC too, which only quitting stopped.
        Self.reserve(hostMenu.addItem(withTitle: Self.stopFilesTitle(sending: true, receiving: false),
                                      action: #selector(stopSendingFiles), keyEquivalent: "."))
        hostMenu.addItem(withTitle: "Reveal Received Files in Finder",
                         action: #selector(revealReceivedFiles), keyEquivalent: "")
        hostMenu.addItem(.separator())
        // The stream's two quick switches, also in the quality pill's popover.
        // Here as well, on ⌃⌘ keys a stream never takes: the pill hides with
        // the title bar in full screen, and with the mouse held for a game it
        // is out of reach until ⌃⌥ lets go.
        Self.reserve(hostMenu.addItem(withTitle: "Mute Sound",
                                      action: #selector(toggleMuteFromMenu), keyEquivalent: "k"))
        Self.reserve(hostMenu.addItem(withTitle: "Gaming Mouse",
                                      action: #selector(togglePointerModeFromMenu),
                                      keyEquivalent: "g"))
        hostMenu.addItem(.separator())
        // Closing the window only stops streaming it; these end it on the PC.
        // Force Quit is the ⌥ alternate, as in the Dock.
        for item in Self.quitItems(for: nil) {
            hostMenu.addItem(item)
        }
        hostMenu.addItem(.separator())
        hostMenu.addItem(withTitle: "Forget Paired PCs…",
                         action: #selector(forgetHosts), keyEquivalent: "")
        hostMenuItem.submenu = hostMenu
        mainMenu.addItem(hostMenuItem)

        // One NSWindow per streamed application, so the standard Window menu is
        // already the list of what is open — AppKit maintains it for us.
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        // Minimize on ⌃⌘M, as Close is on ⌃⌘W: ⌘M alone is the PC's Ctrl+M.
        Self.reserve(windowMenu.addItem(withTitle: "Minimize",
                                        action: #selector(NSWindow.performMiniaturize(_:)),
                                        keyEquivalent: "m"))
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)),
                           keyEquivalent: "")
        // ⌃⌘F is the system's own full-screen shortcut, so this is where it
        // should have been all along.
        Self.reserve(windowMenu.addItem(withTitle: "Enter Full Screen",
                                        action: #selector(NSWindow.toggleFullScreen(_:)),
                                        keyEquivalent: "f"))
        Self.reserve(windowMenu.addItem(withTitle: "Close",
                                        action: #selector(NSWindow.performClose(_:)),
                                        keyEquivalent: "w"))
        windowMenu.addItem(.separator())
        // ⌃⌘` rather than ⌘`: a stream keeps every plain ⌘ key for the PC, so
        // ⌘` reached Windows as Ctrl+` and the stream windows of one PC could
        // be gone between only with the mouse or this menu. ⇧ goes backwards,
        // as the Mac's own does.
        Self.reserve(windowMenu.addItem(withTitle: "Cycle Through Windows",
                                        action: #selector(cycleWindows(_:)), keyEquivalent: "`"))
        let backwards = windowMenu.addItem(withTitle: "Cycle Backwards Through Windows",
                                           action: #selector(cycleWindows(_:)),
                                           keyEquivalent: "`")
        backwards.keyEquivalentModifierMask = [.control, .shift, .command]
        backwards.isAlternate = true
        backwards.tag = 1
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front",
                           action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)
        NSApp.windowsMenu = windowMenu

        let helpMenuItem = NSMenuItem()
        let helpMenu = HelpMenu.make(target: self, action: #selector(openHelpLink(_:)))
        helpMenuItem.submenu = helpMenu
        mainMenu.addItem(helpMenuItem)
        // Named to AppKit, which puts the menu bar's search field at its head.
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    /// Back to the picker without dropping the host connection. Closing the last
    /// application window already routes there, so this is that path taken
    /// deliberately rather than a second one.
    @objc private func switchApp() {
        guard !appWindows.isEmpty, mayDropSends("Switch App") else { return }
        closeForSwitch()
    }

    @MainActor
    private func withdrawTokenPrompt(over windows: [NSWindow]) {
        for parent in windows {
            let withdrew = TokenPrompt.withdraw(over: parent)
            if tokenPromptParent === parent || (withdrew && tokenPromptParent == nil) {
                tokenPromptOpen = false
                tokenPromptParent = nil
            }
        }
    }

    private func closeForSwitch() {
        let parents = ([addPicker?.window] + appWindows.map(\.window)).compactMap { $0 }
        MainActor.assumeIsolated { withdrawTokenPrompt(over: parents) }
        closeAddPicker()
        appWindows.forEach { $0.close() }
    }

    @objc private func disconnectHost() {
        guard mayDropSends("Disconnect") else { return }
        leaveHost()
        showConnectWindow()
    }

    /// Off this PC, from whatever was showing, with nothing put up instead.
    func leaveHost() {
        let parents = ([addPicker?.window, picker?.window, connectWindow?.window]
                       + appWindows.map(\.window)).compactMap { $0 }
        MainActor.assumeIsolated { withdrawTokenPrompt(over: parents) }
        // Detach the close callbacks first. A window's onClose is delivered on the
        // NEXT main-loop turn — deliberately, so it cannot deallocate the window
        // inside its own delegate method — and it routes back to the picker. Left
        // attached, disconnecting would show the connect window and then have a
        // picker appear over it, reconnecting to the host just left.
        closeAddPicker()
        let windows = appWindows
        appWindows.removeAll()
        windows.forEach {
            $0.onClose = nil
            $0.close()
        }
        // With the callbacks goes the picker a Try Again was closing them for.
        retryAsked = false

        endStream()
        agent?.disconnect()
        agent = nil
        picker?.close()
        forgetPicker()
        if let connectWindow, connectWindow.isOpen { connectWindow.close() }
    }

    /// Also what the picker was asked to open: leaving it, by Back or for
    /// another PC, is not wanting that any more.
    func forgetPicker() {
        movedPC?.stop()
        movedPC = nil
        streamPCSearch?.stop()
        streamPCSearch = nil
        pendingOpen = nil
        launchWake?.stop()
        launchWake = nil
        handedWake = nil
        picker = nil
        pickerHost = nil
        pickerApps = []
        refillPicker = nil
    }

    /// Stop the stream and its clipboard sync, and forget what it was opened
    /// with. `closing` runs just before an update the person asked for during
    /// the stream is let go -- unless `keepsSession` holds it until the picker
    /// that follows is left -- which installs it and may relaunch the app.
    /// - Parameter keepsSession: the picker follows on the same connection, so
    ///   an update waiting for the stream to close goes on waiting until it is
    ///   left (`showPicker`'s cancel, `leaveHost`). One not downloaded yet is
    ///   downloaded meanwhile.
    private func endStream(keepsSession: Bool = false, closing: () -> Void = {}) {
        stopSession()
        streamsEnded += 1
        recoveringMedia = false
        mediaRequest = nil
        streamLink = nil
        linkedWindowID = nil
        streamConfig = nil
        streamDisplay = nil
        streamHost = nil
        streamPCSearch?.stop()
        streamPCSearch = nil
        preferredOldAddress = false
        bringingBack = []
        pendingRestart?.cancel()
        pendingRestart = nil
        hiddenRateCheck?.cancel()
        hiddenRateCheck = nil
        hiddenRate = HiddenRate()
        growthCheck?.cancel()
        growthCheck = nil
        growthAsked = nil
        growthAgain = false
        canvasChange = nil
        canvasesTried = []
        canvasesHad = []
        hostNotes = HostNotes()
        missedOpens.removeAll()
        clipboard?.stop()
        clipboard = nil
        stayAwake.release()
        closing()
        MainActor.assumeIsolated { Updater.shared.session = keepsSession ? .atPicker : .none }
    }

    /// Mute Sound's and Gaming Mouse's tick, from the settings they switch;
    /// nil for any other item.
    static func streamSwitchState(_ action: Selector?, muted: Bool,
                                  mode: InputCapture.PointerMode) -> NSControl.StateValue? {
        switch action {
        case #selector(toggleMuteFromMenu): return muted ? .on : .off
        case #selector(togglePointerModeFromMenu): return mode == .gaming ? .on : .off
        default: return nil
        }
    }

    /// What a switch from the menu did, said to VoiceOver: from the keyboard
    /// nothing else on screen may say it.
    static func streamSwitchAnnouncement(muted: Bool) -> String {
        muted ? "Sound muted" : "Sound on"
    }

    static func streamSwitchAnnouncement(mode: InputCapture.PointerMode) -> String {
        mode == .gaming ? "Gaming mouse" : "Desktop mouse"
    }

    /// Files on their way to the PC first, then those coming from it.
    @objc func stopSendingFiles() {
        if let window = appWindows.first(where: { $0.isSendingHere }) {
            window.stopSendingFiles()
        } else {
            fileReceiver?.stop()
        }
    }

    /// Those that came since this was last chosen, or the same again: the note
    /// that one arrived is gone in seconds, and said only where to look for it.
    @objc func revealReceivedFiles() {
        let files = receivedFiles, folder = FileReceiver.folder
        receivedFilesShown = true
        // Whether they are still there is for the disk to say, not waited for.
        FileReceiver.disk.async { [showInFinder] in
            func isThere(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
            var there = files.filter(isThere)
            // Finder does nothing about a folder that is gone.
            if there.isEmpty { there = [isThere(folder) ? folder : folder.deletingLastPathComponent()] }
            DispatchQueue.main.async { showInFinder(there) }
        }
    }

    /// Why the app list is back. A web page's title can be a paragraph, and
    /// left the list no room.
    static func closedOnPCNote(_ name: String) -> String {
        let start = name.prefix(39).trimmingCharacters(in: .whitespaces)
        return "\(name.count > 40 ? start + "…" : name) is no longer open on the PC."
    }

    /// The menu's words for what `stopSendingFiles` would stop now.
    static func stopFilesTitle(sending: Bool, receiving: Bool) -> String {
        receiving && !sending ? "Stop Receiving Files" : "Stop Sending Files"
    }

    /// The progress of a file from the PC, with the key that stops it, when
    /// `stops`: while files are being sent the key is theirs, and one that has
    /// all come is only being saved.
    static func receivingNote(_ progress: String, stops: Bool) -> String {
        guard stops else { return progress }
        return (progress.hasSuffix(".") ? String(progress.dropLast()) : progress) + " · ⌃⌘. stops"
    }

    /// Say it, or say it anew: files began to be sent, or no longer are.
    private func showReceiving() {
        guard let receivingProgress else { return }
        // One window for a download's progress, so none is left holding a
        // percent when the keyboard moves to another. With none open, the app
        // list: a large file said nothing there until it had all come.
        let window = windowForReceiving
        receivingWindow = window
        let stops = fileReceiver?.canStop == true && !appWindows.contains { $0.isSendingHere }
        let note = Self.receivingNote(receivingProgress, stops: stops)
        window?.holdNote(note, as: .receiving)
        picker?.receiving = window == nil ? note : nil
    }

    /// The window the progress is in, until it closes, or the one in front.
    private var windowForReceiving: AppWindow? {
        appWindows.first { $0 === receivingWindow && !isGoing($0) } ?? frontAppWindow
    }

    @objc func toggleMuteFromMenu() {
        let settings = StreamSettings.shared
        settings.toggleMute()
        MainActor.assumeIsolated { DS.announce(Self.streamSwitchAnnouncement(muted: settings.isMuted)) }
    }

    @objc func togglePointerModeFromMenu() {
        let settings = StreamSettings.shared
        settings.pointerMode = settings.pointerMode == .gaming ? .desktop : .gaming
        MainActor.assumeIsolated {
            DS.announce(Self.streamSwitchAnnouncement(mode: settings.pointerMode))
        }
    }

    /// What to call the PC at `host` in what the stream windows and the
    /// picker say: its own name, as it gave it when paired, over an address -- "Connecting to
    /// 100.101.7.42" said nothing a person knows the PC by.
    static func pcLabel(_ host: String, name: String?) -> String {
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? host : name
    }

    private func pcLabel(_ host: String) -> String {
        Self.pcLabel(host, name: TokenStore.name(for: host))
    }

    /// The PC menu's Disconnect, named for the PC it leaves.
    static func disconnectTitle(pc: String?) -> String {
        pc.map { "Disconnect from \u{201C}\($0)\u{201D}" } ?? "Disconnect"
    }

    /// The window to bring forward in a cycle through `count` windows from
    /// the one at `current` (nil: none of them is in front), or nil when
    /// there is nowhere to go.
    static func nextWindowIndex(current: Int?, count: Int, backwards: Bool) -> Int? {
        guard count > 0 else { return nil }
        guard let current else { return backwards ? count - 1 : 0 }
        guard count > 1 else { return nil }
        return (current + (backwards ? count - 1 : 1)) % count
    }

    /// SolStream's windows a cycle goes through: those the Window menu lists,
    /// on screen, in a fixed order, so going round comes back where it began.
    private var cyclableWindows: [NSWindow] {
        NSApp.windows
            .filter { $0.isVisible && !$0.isExcludedFromWindowsMenu && $0.canBecomeKey
                && $0.sheetParent == nil && $0.parent == nil }
            .sorted { $0.windowNumber < $1.windowNumber }
    }

    /// The cyclable window in front: the key window, or the one a key sheet,
    /// popover or dropdown list hangs from.
    private func currentCycleIndex(in windows: [NSWindow]) -> Int? {
        var key = NSApp.keyWindow
        while let owner = key?.sheetParent ?? key?.parent { key = owner }
        guard let key else { return nil }
        return windows.firstIndex { $0 === key }
    }

    @objc func cycleWindows(_ sender: NSMenuItem) {
        let windows = cyclableWindows
        let current = currentCycleIndex(in: windows)
        guard let next = Self.nextWindowIndex(current: current, count: windows.count,
                                              backwards: sender.tag == 1) else { return }
        windows[next].makeKeyAndOrderFront(nil)
    }

    /// Whether a PC menu item has anything to act on. Disconnect was on with
    /// nothing connected, and choosing it built a second connect window.
    static func hostMenuAllows(_ action: Selector?, connected: Bool, streaming: Bool) -> Bool {
        switch action {
        case #selector(disconnectHost): return connected || streaming
        case #selector(switchApp): return streaming
        default: return true
        }
    }


    @objc func openHelpLink(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    /// Flush before revealing: the point of the menu item is that someone is
    /// about to open the file, and the last few lines are usually the ones that
    /// matter.
    @objc private func revealLog() {
        Log.flush()
        guard let url = Log.fileURL else {
            let alert = NSAlert()
            alert.messageText = "No log file"
            alert.informativeText = "SolStream couldn't make its folder in Library › Logs. Check the disk isn't full."
            alert.letsTheMacShutDown()
            alert.runModal()
            return
        }
        NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: "")
    }

    // MARK: - Quitting an app on the PC

    /// Quit and its ⌥ alternate, Force Quit, for `appWindow`, or for the
    /// stream in front when nil.
    private static func quitItems(for appWindow: AppWindow?) -> [NSMenuItem] {
        let name = appWindow?.appTitle
        let quit = NSMenuItem(title: name.map { "Quit \u{201C}\($0)\u{201D} on PC" } ?? "Quit App on PC",
                              action: #selector(quitStreamedApp(_:)), keyEquivalent: "")
        let force = NSMenuItem(title: name.map { "Force Quit \u{201C}\($0)\u{201D} on PC…" }
                                   ?? "Force Quit App on PC…",
                               action: #selector(forceQuitStreamedApp(_:)), keyEquivalent: "")
        force.keyEquivalentModifierMask = .option
        force.isAlternate = true
        quit.representedObject = appWindow
        force.representedObject = appWindow
        return [quit, force]
    }

    /// The stream a Quit item acts on: the one it names, else the one in front.
    private func quitTarget(_ sender: NSMenuItem) -> AppWindow? {
        if let named = sender.representedObject as? AppWindow {
            return appWindows.contains { $0 === named } ? named : nil
        }
        return frontAppWindow
    }

    @objc private func quitStreamedApp(_ sender: NSMenuItem) {
        guard let target = quitTarget(sender) else { return }
        quit(target, force: false)
    }

    @objc private func forceQuitStreamedApp(_ sender: NSMenuItem) {
        guard let target = quitTarget(sender) else { return }
        let name = target.appTitle
        guard Self.forceQuitAlert(name: name).runModal() == .alertFirstButtonReturn else { return }
        quit(target, force: true)
    }

    /// Asked before anything is force quit, from a stream or the picker.
    static func forceQuitAlert(name: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Force quit \u{201C}\(name)\u{201D} on the PC?"
        alert.informativeText = "Anything not saved in it will be lost. Use this only "
            + "when the app has stopped responding."
        alert.addDestructiveButton(withTitle: "Force Quit")
        alert.addButton(withTitle: "Cancel")
        alert.letsTheMacShutDown()
        return alert
    }

    /// Quit from the picker's row. As the stream's Quit does, except that it
    /// all happens on the picker: the row says it is quitting, Force Quit
    /// asks first in a sheet, and a refusal goes on the status line. No
    /// Force Quit is offered after one: the PC refuses that in the same
    /// cases. The row goes when the PC's next list leaves the window out.
    private func quitFromPicker(_ window: RemoteWindow, force: Bool, agent: AgentConnection,
                                picker: AppPicker) {
        guard force else {
            sendQuit(window, force: false, agent: agent, picker: picker)
            return
        }
        // One sheet at a time: a token sheet already up comes first.
        guard picker.window.attachedSheet == nil else { return }
        Self.forceQuitAlert(name: window.title)
            .beginSheetModal(for: picker.window) { [weak self, weak agent, weak picker] response in
                guard response == .alertFirstButtonReturn, let agent, let picker else { return }
                self?.sendQuit(window, force: true, agent: agent, picker: picker)
            }
    }

    private func sendQuit(_ window: RemoteWindow, force: Bool, agent: AgentConnection,
                          picker: AppPicker) {
        Log.info("[quit] \(force ? "force quitting" : "quitting") \"\(window.title)\""
                 + " on the PC from the picker")
        picker.setQuitting(window, true)
        agent.quit(windowID: window.id, force: force) { [weak self, weak agent, weak picker] reason in
            picker?.setQuitting(window, false)
            guard let reason else {
                // Its stream, if one is open, closes the way the stream's own
                // Quit closes it.
                self?.appWindows.filter { $0.remoteWindowID == window.id }
                    .forEach { $0.quitRequested = true }
                return
            }
            Log.info("[quit] the PC refused: \(reason)")
            // A lost connection's failure goes when it comes back; see
            // `connectionIsBack`.
            picker?.showFailure(reason, isConnection: agent?.isConnected != true)
        }
    }

    /// Ask the PC to quit it. Its window closes on the Mac by itself once the
    /// app's window is gone there, or hidden, for an app that goes to the
    /// notification area instead; only a refusal needs saying.
    private func quit(_ target: AppWindow, force: Bool) {
        guard let agent else { return }
        let name = target.appTitle
        Log.info("[quit] \(force ? "force quitting" : "quitting") \"\(name)\" on the PC")
        agent.quit(windowID: target.remoteWindowID, force: force) { reason in
            guard let reason else {
                target.quitRequested = true
                return
            }
            Log.info("[quit] the PC refused: \(reason)")
            Self.inform("Couldn't quit \u{201C}\(name)\u{201D}", reason, over: target.window)
        }
    }

    /// SolStream's own Dock menu. With nothing streaming it used to offer
    /// nothing at all: the apps added to the Dock, and the last one opened,
    /// could not be reached from SolStream's icon. Now it lists them to open,
    /// and while streaming also Switch App and Disconnect, above each app's
    /// Quit and Force Quit.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let entries = Self.dockOpenEntries(launchers: Self.dockLaunchers(),
                                           last: lastStreamed ?? AppLink.last(),
                                           streaming: appsOnScreen)
        for entry in entries {
            let item = NSMenuItem(title: entry.title, action: #selector(dockOpen(_:)),
                                  keyEquivalent: "")
            item.representedObject = entry.link
            item.target = self
            menu.addItem(item)
        }
        if !appWindows.isEmpty {
            if !entries.isEmpty { menu.addItem(.separator()) }
            for (title, action) in [("Switch App…", #selector(switchApp)),
                                    ("Add App…", #selector(addApp)),
                                    ("Disconnect", #selector(disconnectHost))] {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            }
            menu.addItem(.separator())
            for appWindow in appWindows {
                for item in Self.quitItems(for: appWindow) {
                    item.target = self
                    menu.addItem(item)
                }
            }
        }
        return menu.items.isEmpty ? nil : menu
    }

    /// The apps the Dock menu offers to open: the last one opened first, as
    /// Reopen, unless it is among the launchers; then every launcher by name.
    /// Not the apps on screen now, which are there already. Named with its PC
    /// where two PCs have an app of the same name.
    static func dockOpenEntries(launchers: [AppLink], last: AppLink?,
                                streaming: [AppLink]) -> [(title: String, link: AppLink)] {
        let onScreen = { (link: AppLink) in streaming.contains { $0.likelySameAppAnywhere(as: link) } }
        // Each app once, whatever repeats the folder holds.
        var unique: [AppLink] = []
        for link in launchers where !onScreen(link) && !unique.contains(where: { $0.likelySameAppAnywhere(as: link) }) {
            unique.append(link)
        }
        let sorted = unique.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let reopen = last.flatMap { last in
            onScreen(last) || unique.contains(where: { $0.likelySameAppAnywhere(as: last) }) ? nil : last
        }
        let listed = sorted + (reopen.map { [$0] } ?? [])
        func title(_ link: AppLink, _ verb: String) -> String {
            let twins = listed.filter {
                $0.name.caseInsensitiveCompare(link.name) == .orderedSame
                    && !AppLink.sameHost($0.host, link.host)
            }
            return twins.isEmpty ? "\(verb) \(link.name)" : "\(verb) \(link.name) on \(link.host)"
        }
        var entries = sorted.map { (title: title($0, "Open"), link: $0) }
        if let reopen {
            entries.insert((title: title(reopen, "Reopen"), link: reopen), at: 0)
        }
        return entries
    }

    /// The apps added to the Dock: every launcher in their folder that reads.
    private static func dockLaunchers() -> [AppLink] {
        AppLauncher.all()
    }

    @objc private func dockOpen(_ sender: NSMenuItem) {
        guard !testMode, let link = sender.representedObject as? AppLink else { return }
        open(link: link)
    }

    /// A file sent from the PC: saved in Downloads › SolStream, and said in the
    /// stream window in front -- or, with none, by bouncing the Dock icon.
    /// Not private, for the tests.
    func receiveFile(_ offer: FileReceiver.Offer, from agent: AgentConnection) {
        fileReceiver(for: agent).receive(offer)
    }

    /// `agent` has greeted. Files still to come over a connection that was
    /// closed for good -- Back, Disconnect, another PC's launcher -- waited
    /// on it for the 25 minutes a dropped one is given, then were said to be
    /// lost, though the host keeps an offer by number and this connection
    /// can fetch it. They moved only if the PC happened to send another
    /// file. Now they go with the next connection to greet: fetched over it
    /// when it is to the same PC, said to be lost at once when it is not.
    /// One that will come back by itself keeps its files.
    /// `canStop` for a file that a receiver before the last still has: left
    /// out, it was handed to the last one, over a connection closed for good.
    /// Not private, for the tests.
    func takeOverFiles(with agent: AgentConnection) {
        guard let waiting = fileReceiver, waiting.agent !== agent,
              waiting.hasFilesToCome || waiting.canStop, !waiting.agent.willReconnect else { return }
        _ = fileReceiver(for: agent)
    }

    /// The receiver for files over `agent`: a new one when the last was
    /// another connection's, which it replaces.
    private func fileReceiver(for agent: AgentConnection) -> FileReceiver {
        if let fileReceiver, fileReceiver.agent === agent { return fileReceiver }
        do {
            let receiver = FileReceiver(agent: agent)
            receiver.onReport = { [weak self] text in
                Log.info("[files] \(text)")
                guard let self else { return }
                self.picker?.receiving = nil
                // In the window the progress was in, which takes it away.
                if let window = self.windowForReceiving {
                    window.holdNote(nil, as: .receiving)
                    window.tell(text)
                } else {
                    // The app list is what is in front: a file saved, or not,
                    // was said to nobody.
                    self.picker?.tell(text)
                }
                self.receivingWindow = nil
                self.receivingProgress = nil
                if !NSApp.isActive {
                    NSApp.requestUserAttention(.informationalRequest)
                }
            }
            receiver.onSaved = { [weak self] file in
                guard let self else { return }
                if self.receivedFilesShown { self.receivedFiles = [] }
                self.receivedFilesShown = false
                // Once each: a name is free again when its file was moved away.
                // And no more than anyone would pick through.
                self.receivedFiles = (self.receivedFiles.filter { $0 != file } + [file]).suffix(500)
            }
            // Held in the window in front, until the report replaces it.
            receiver.onProgress = { [weak self] text in
                self?.receivingProgress = text
                self?.showReceiving()
            }
            // The old connection's queue: taken over, or said to be lost.
            fileReceiver?.replaced(by: receiver)
            fileReceiver = receiver
            return receiver
        }
    }

    /// A link clicked on the PC, with SolStream chosen as its browser there:
    /// opened in this Mac's own browser or mail app, if it is one it may open.
    /// At most ten a minute: the host already holds a burst to eight a
    /// second, and this keeps a program on the PC from opening tab after tab
    /// here. The first held back is said in the stream window.
    private var linkLimit = LinkRateLimit()
    /// The same for the notes about links that don't open.
    private var refusedLinkLimit = LinkRateLimit()

    /// The app on the PC that gets what is typed here instead of the streamed
    /// one, kept for a window opened while it lasts. Each window shows it while
    /// it is the one being typed in.
    private var keyboardElsewhereNow: String?

    func keyboardElsewhere(_ app: String?) {
        keyboardElsewhereNow = app
        appWindows.forEach { $0.setKeyboardElsewhere(app) }
    }

    /// What the PC last said blocks its input, kept so a stream window opened
    /// while it lasts says it too. Nil when nothing is in the way.
    var inputBlockedNow: String?
    /// Its few words for the stream windows' subtitles.
    var inputBlockedShort: String?
    /// PCs already told this run that their SolStream is older than this Mac's.
    var toldOutdatedHosts: Set<String> = []
    /// Whether a blocked note was shown, so "can control again" is said only
    /// after one.
    var inputBlockedShown = false

    /// What the stream window says when the PC says its input is blocked,
    /// and when it is not any more. Said in the window in front, or the
    /// first: input that goes nowhere looks like SolStream broken, and the
    /// fix is always on the PC.
    func inputBlocked(_ reason: String?, app: String?) {
        guard let note = Self.inputBlockedNote(reason, app: app) else { return }
        Log.info("[input] \(reason ?? "unblocked")\(app.map { " (\($0))" } ?? "")")
        inputBlockedNow = reason == nil ? nil : note
        inputBlockedShort = Self.inputBlockedShort(reason, app: app)
        appWindows.forEach { $0.setInputBlocked(inputBlockedShort) }
        let window = reason == nil && !inputBlockedShown ? nil : frontAppWindow
        let wasShown = inputBlockedShown
        if reason == nil {
            // Told before the one held goes: with none for a moment, a quiet
            // one counted as shown.
            window?.tell(note, spoken: false)
            appWindows.forEach { $0.withdrawHeld() }
            blockedWindow = nil
            inputBlockedShown = false
            if !wasShown { return }
        } else {
            // Held while it lasts: in full screen the subtitle is out of sight,
            // and the note is all there is to say why clicks go nowhere.
            holdBlockedNote(note, in: window)
            // Blocked again seconds after: not under word that it is over.
            if let over = Self.inputBlockedNote(nil, app: nil) { appWindows.forEach { $0.takeBack(over) } }
        }
        MainActor.assumeIsolated { DS.announce(note) }
    }

    /// The window the note is held in.
    private weak var blockedWindow: AppWindow?

    /// That window closed. With the input still blocked, the one in front now
    /// holds the note. Not spoken, as it is no news.
    private func keepBlockedNote() {
        guard let note = inputBlockedNow, let window = frontAppWindow else { return }
        holdBlockedNote(note, in: window)
    }

    /// In that window and no other. What waited under it in the one it leaves
    /// is not let out there: it is offered again where the keyboard goes.
    private func holdBlockedNote(_ note: String, in window: AppWindow?) {
        window?.tell(note, for: nil, spoken: false)
        appWindows.filter { $0 !== window }.forEach { $0.withdrawWaiting(); $0.withdrawHeld() }
        offerQuietNote()
        blockedWindow = window
        inputBlockedShown = window != nil
    }

    /// The subtitle's few words for it: the app by name when it is an
    /// administrator's app in front, since clicking another one clears it.
    static func inputBlockedShort(_ reason: String?, app: String?) -> String? {
        guard let reason else { return nil }
        if reason == "elevated", let app, !app.isEmpty { return "\(app) runs as administrator" }
        return "Input blocked on the PC"
    }

    /// The socket came back: what the PC said blocked its input may have
    /// cleared while the Mac was away, and it says only what is true now.
    func inputBlockedReset() {
        guard inputBlockedNow != nil else { return }
        Log.info("[input] reconnected; forgetting the block the PC reported before")
        inputBlockedNow = nil
        inputBlockedShown = false
        inputBlockedShort = nil
        blockedWindow = nil
        appWindows.forEach { $0.setInputBlocked(nil); $0.withdrawHeld() }
    }

    /// Reconnect cleared whatever the old socket had pushed.
    private func resetPushes() {
        inputBlockedReset()
        keyboardElsewhere(nil)
        appWindows.forEach { $0.forgetOcclusion() }
        missedOpens.reconnected()
    }

    static func inputBlockedNote(_ reason: String?, app: String?) -> String? {
        switch reason {
        case "screenSaver":
            return "The PC's screen saver is on, and SolStream can't control it. Wake the PC at "
                + "its own mouse or keyboard."
        case "secureDesktop":
            return "SolStream can't control the secure screen Windows is showing: a permission "
                + "prompt, Ctrl+Alt+Del or the lock screen. Answer it at the PC."
        case "elevated":
            let name = (app?.isEmpty == false ? app! : "The app in front")
            return "\(name) runs as administrator on the PC, so SolStream can't control it. "
                + "Use it at the PC, or click another app."
        case nil:
            return "SolStream can control the PC again."
        default:
            return nil
        }
    }

    func openLinkFromPC(_ text: String) {
        let url: URL
        switch AgentConnection.linkFromHost(text) {
        case .open(let link): url = link
        case .hostItself: return refuseLink(Self.linkToThePCNote)
        case .refused: return refuseLink(Self.linkRefusedNote)
        }
        switch linkLimit.take() {
        case .open:
            Log.info("[links] opening a \(url.scheme ?? "") link from the PC")
            openLink(url)
        case .firstHeldBack:
            Log.info("[links] more than ten links from the PC in a minute; holding the rest back")
            // Not only a key window: the links that did open took the focus.
            frontAppWindow?
                .tell(LinkRateLimit.note)
        case .heldBack:
            Log.info("[links] held back a link from the PC")
        }
    }

    /// Said, as the click did nothing: the PC handed the link over and opens
    /// it nowhere else. Ten times a minute at most, like the links that open.
    private func refuseLink(_ note: String) {
        Log.info("[links] the PC sent a link this Mac won't open; ignored")
        if refusedLinkLimit.take() == .open { frontAppWindow?.tell(note) }
    }

    static let linkToThePCNote = "SolStream didn't open a link from the PC: it points to the PC "
        + "itself. Paste it into a browser there."
    static let linkRefusedNote = "SolStream didn't open a link from the PC: only ordinary web and "
        + "mail links open on this Mac."

    static func forgetAllAlert() -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Forget paired PCs?"
        alert.informativeText = """
            SolStream will forget the pairing token of each PC, and the list of PCs used before. \
            To connect again, enter the token shown in SolStream's window on that PC.
            """
        alert.addDestructiveButton(withTitle: "Forget")
        alert.addButton(withTitle: "Cancel")
        alert.letsTheMacShutDown()
        return alert
    }

    @objc private func forgetHosts() {
        let alert = Self.forgetAllAlert()
        // The Dock launchers too, when asked: each would only ask for a token
        // now. Asked rather than done, since they are icons someone placed.
        let launchers = NSButton(checkboxWithTitle: "Also remove the Dock launchers for their apps",
                                 target: nil, action: nil)
        launchers.state = .off
        alert.accessoryView = launchers
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if launchers.state == .on {
            let removed = AppLauncher.removeAll()
            Log.info("[launcher] removed \(removed.count) launcher(s) with the pairings")
            AppLauncher.removeFromDock(removed)
        }
        TokenStore.removeAll()
        // And how to wake each one: a PC's hardware address is about that PC.
        WakeOnLAN.forgetAll()
        // And what to reopen: kept, the next launch connected to a PC just
        // forgotten, by itself, and asked for its token at once. A stream
        // open now is not saved at quit either, for the same reason.
        AppLink.setLast(nil)
        NotificationCenter.default.post(name: AppLauncher.didChange, object: nil)
        // And the list of PCs used before, which otherwise still offered the
        // ones just forgotten, the window opening on the last of them.
        ConnectWindow.forgetRecents()
        StreamPlaces.forget()
        forgotPairings = true
        Log.info("[agent] every stored pairing token forgotten")
    }

    // MARK: - Test support

    private func captureTestScreenshot() {
        // Prefer a stream window; fall back to whatever window is on screen so
        // the connect window can be captured too.
        guard let window = dropdownWindow
                ?? appWindows.first?.window
                ?? NSApp.windows.first(where: { $0.isVisible }) else {
            Log.error("No window to capture")
            NSApp.terminate(nil)
            return
        }

        window.orderFrontRegardless()
        guard let image = CGWindowListCreateImage(
            .infinite, .optionIncludingWindow, CGWindowID(window.windowNumber),
            [.boundsIgnoreFraming, .nominalResolution]
        ) else {
            Log.error("CGWindowListCreateImage failed")
            NSApp.terminate(nil)
            return
        }

        let rep = NSBitmapImageRep(cgImage: image)
        if let data = rep.representation(using: .png, properties: [:]) {
            let path = screenshotPath
            try? data.write(to: URL(fileURLWithPath: path))
            Log.info("Test screenshot saved to \(path) (\(data.count) bytes)")
        }
        NSApp.terminate(nil)
    }
}

extension AppDelegate: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(stopSendingFiles) {
            let sending = appWindows.contains { $0.isSendingHere }
            let receiving = fileReceiver?.canStop == true
            menuItem.title = Self.stopFilesTitle(sending: sending, receiving: receiving)
            return sending || receiving
        }
        if menuItem.action == #selector(revealReceivedFiles) { return !receivedFiles.isEmpty }
        if menuItem.action == #selector(cycleWindows(_:)) {
            let windows = cyclableWindows
            return Self.nextWindowIndex(current: currentCycleIndex(in: windows),
                                        count: windows.count, backwards: false) != nil
        }
        if menuItem.action == #selector(disconnectHost), menuItem.representedObject == nil {
            let connected = agent != nil || picker != nil || session != nil
            menuItem.title = Self.disconnectTitle(
                pc: connected ? (streamHost ?? pickerHost).map(pcLabel) : nil)
        }
        if let state = Self.streamSwitchState(menuItem.action,
                                              muted: StreamSettings.shared.isMuted,
                                              mode: StreamSettings.shared.pointerMode) {
            menuItem.state = state
            // Nothing to mute while no sound is asked of the PC.
            return menuItem.action != #selector(toggleMuteFromMenu) || !QualityPill.sendsNoSound
        }
        if menuItem.action == #selector(checkForUpdates) {
            menuItem.title = MainActor.assumeIsolated {
                Self.updateMenuTitle(for: Updater.shared.state, session: Updater.shared.session)
            }
            return true
        }
        if menuItem.action == #selector(addStreamToDock) {
            // Named, so it says what it will add.
            let link = dockTarget?.link
            menuItem.title = link.map { "Add \($0.name) to Dock" } ?? "Add App to Dock"
            return !appWindows.isEmpty && link?.path != nil
        }
        if menuItem.action == #selector(addApp) {
            return Self.addAppAllowed(gate: currentAddGate, launching: addingLaunch != nil)
        }
        if menuItem.action == #selector(quitStreamedApp(_:))
            || menuItem.action == #selector(forceQuitStreamedApp(_:)) {
            let target = quitTarget(menuItem)
            // The PC menu's pair names the app in front; the Dock's were
            // named when they were made.
            if menuItem.representedObject == nil {
                let force = menuItem.action == #selector(forceQuitStreamedApp(_:))
                let name = target?.appTitle
                menuItem.title = (force ? "Force Quit " : "Quit ")
                    + (name.map { "\u{201C}\($0)\u{201D}" } ?? "App")
                    + (force ? " on PC…" : " on PC")
            }
            return target != nil && agent != nil
        }
        return Self.hostMenuAllows(menuItem.action,
                            connected: agent != nil || picker != nil || session != nil,
                            streaming: !appWindows.isEmpty)
    }
}
