import AppKit
import CryptoKit
import ImageIO
import SolStreamLogging
import MediaSession
import AgentChannel

/// Keeps the Mac's clipboard and the host's in step, in both directions.
///
/// Polled rather than pushed, because neither side offers a usable change
/// notification across a network: macOS exposes a change counter and Windows a
/// sequence number, and comparing two integers costs nothing. Only a change
/// transfers anything.
///
/// When it polls is what decides whether a paste gets the right text. ⌘V
/// reaches the PC over the media channel the moment it is pressed, and the
/// clipboard used to follow on the next one-second tick, so copying in Safari,
/// switching to the stream and pasting often pasted what the PC had before —
/// and the same the other way round. So a stream window taking the keyboard
/// sends a Mac copy that was held back at once, and one losing it brings the
/// PC's latest copy over at once, before the paste in the other application.
/// While a stream window has the keyboard, and for a moment after, the host is
/// asked four times a second; otherwise once.
///
/// The hard part is not copying text, it is not fighting yourself. Writing a value
/// to a clipboard bumps that clipboard's counter, which on the next tick looks
/// exactly like the user having copied something — so a naive version ping-pongs
/// the same string between the two machines forever. Every write records what was
/// written, and an observed change matching the last thing we wrote is ignored.
/// That record means "what both clipboards hold" and nothing else: the moment
/// either side holds something that did not cross, it is forgotten, so that
/// copying the old text again is a change worth sending. A host that keeps
/// `clipboardMark` says outright whether what it holds is this Mac's, and then
/// the same words in other formatting are known for a copy made there.
///
/// Pictures cross too, as PNG, when there is no text: a copy with both -- a
/// web page's selection -- is its text, unless the text is only the
/// picture's address, which Safari's Copy Image puts beside it. They go in chunks after the poll
/// says there is one (`hasImage`), so the poll itself stays a few bytes. A
/// copied file in Finder carries its icon as a picture, and that icon is not
/// what was copied, so a copy of files sends nothing.
///
/// One thing it deliberately does not carry, in either direction: a clipboard
/// that has become empty. A host that predates pictures reports one as text
/// that is empty, the same as nothing at all, and copying that emptiness
/// across would wipe the Mac's clipboard every time somebody copied a picture
/// on the PC. So an empty value is left alone at both ends, and clearing one
/// clipboard does not clear the other.
///
/// Nothing a password manager copies crosses, in either direction. On the Mac
/// that is anything marked concealed, transient or auto-generated (the
/// nspasteboard.org convention, and the older names it lists); on the PC it is
/// the formats Windows defines for the same purpose, which the host checks and
/// answers as private. Mac to PC is narrower still: a Mac copy is sent only
/// once one of SolStream's windows has the keyboard — copying in another
/// application is not a request to put it on the PC, but switching to the
/// stream and pasting is. Nor is it sent the moment it is seen. A password
/// manager writes in steps, the text and then the marker that says it is a
/// password, and the change counter moves only at the first; read between
/// the two, a password looks like any other copy. So a copy waits out
/// `settleTime` from when it is first seen, and its types are read again
/// before it goes.
///
/// Each machine gets its own line endings: CRLF on the PC, where a bare LF is
/// no line break at all to a classic edit control, and LF here, where a CR
/// left over from Windows shows up in a terminal or an editor. Converted at
/// both ends, because either end may be a version that does not: the
/// conversions change nothing when applied twice.
final class ClipboardBridge {
    /// The two things the bridge asks of the host. Closures rather than the
    /// connection itself, so that the tests can answer for it.
    struct Host {
        var read: (_ since: Int?,
                   _ completion: @escaping (AgentConnection.RemoteClipboard?) -> Void) -> Void
        var write: (_ text: String, _ completion: @escaping (Int?) -> Void) -> Void
        /// The text with its formatting. Without it, the formatting stays here.
        var writeRich: ((_ text: String, _ rich: AgentConnection.RichText,
                         _ completion: @escaping (Int?) -> Void) -> Void)?
        /// The host's picture for a clipboard sequence, as PNG.
        var readImage: (_ sequence: Int, _ completion: @escaping (Data?) -> Void) -> Void
        /// What tells that picture from another, without fetching it whole;
        /// `AgentConnection.pictureMark` of it.
        var imageMark: (_ sequence: Int, _ completion: @escaping (String?) -> Void) -> Void
        /// A PNG onto the host's clipboard; the sequence that made.
        var writeImage: (_ png: Data, _ completion: @escaping (Int?) -> Void) -> Void
        /// Which PC this is: the address it is reached at. What a bridge
        /// learned of a PC's clipboard is passed to the next bridge only for
        /// the same PC; with none, nothing is passed on.
        var name: String?

        init(read: @escaping (Int?, @escaping (AgentConnection.RemoteClipboard?) -> Void) -> Void,
             write: @escaping (String, @escaping (Int?) -> Void) -> Void,
             readImage: @escaping (Int, @escaping (Data?) -> Void) -> Void = { $1(nil) },
             writeImage: @escaping (Data, @escaping (Int?) -> Void) -> Void = { $1(nil) },
             writeRich: ((String, AgentConnection.RichText,
                          @escaping (Int?) -> Void) -> Void)? = nil,
             imageMark: @escaping (Int, @escaping (String?) -> Void) -> Void = { $1(nil) },
             name: String? = nil) {
            self.name = name
            self.read = read
            self.write = write
            self.writeRich = writeRich
            self.readImage = readImage
            self.imageMark = imageMark
            self.writeImage = writeImage
        }

        init(agent: AgentConnection) {
            self.init(read: { agent.clipboard(since: $0, completion: $1) },
                      write: { agent.setClipboard($0, completion: $1) },
                      readImage: { agent.clipboardImage(sequence: $0, completion: $1) },
                      writeImage: { agent.setClipboardImage($0, completion: $1) },
                      writeRich: { agent.setClipboard($0, rich: $1, completion: $2) },
                      imageMark: { agent.clipboardImageMark(sequence: $0, completion: $1) },
                      name: agent.hostName)
        }
    }

    private let host: Host
    private let pasteboard: NSPasteboard

    private var timer: Timer?
    private var lastLocalChangeCount: Int {
        didSet {
            Self.handledChangeCounts[pasteboard.name] = lastLocalChangeCount
            remember()
        }
    }
    /// The Mac copy the last bridge on each pasteboard had dealt with. A
    /// bridge is built for every stream, every Switch App and every Retry;
    /// see `init`.
    private static var handledChangeCounts: [NSPasteboard.Name: Int] = [:]
    /// The Mac copy a stopped bridge's PC had not taken, or not yet answered
    /// for, and which PC that was: the next bridge's to send, if it is to the
    /// same one. Meant for the PC at work, it is not sent to the one at home.
    private static var untakenCopies: [NSPasteboard.Name: (changeCount: Int, host: String?)] = [:]
    private var lastRemoteSequence: Int? { didSet { remember() } }
    /// The last value this bridge put on either clipboard, while both still
    /// hold it. An echo of it is ours, not the user's. Kept in the Mac's line
    /// endings, so the PC's copy of the same text is recognised as the same.
    ///
    /// Forgotten once either side holds something that did not cross — a
    /// password, an image, a copy made while sync was off. Kept, it would turn
    /// away the same text copied again, and the paste would get what the
    /// other machine has instead.
    private var lastSyncedText: String? {
        didSet {
            broughtRich = nil
            remember()
        }
    }
    /// The formatting that goes with it, as it was on the pasteboard: the same
    /// words copied again from under another link, or as plain text, are
    /// another copy. Nil when the PC's may be another by now.
    private var lastSyncedRich: AgentConnection.RichText? = .init() { didSet { remember() } }
    /// The PC's formatting of that text as the host gave it, when it is the
    /// PC's copy that crossed. What went onto the pasteboard is not it: AppKit
    /// and `declaringUTF8` both touch it.
    private var broughtRich: AgentConnection.RichText? { didSet { remember() } }
    /// The same for a picture, by its PNG's digest. At most one of the two is
    /// set: each is what both clipboards hold.
    private var lastSyncedImage: String? { didSet { remember() } }
    /// The picture this bridge has just put on the PC's clipboard, until the
    /// host next answers a read: the Mac copy it was, and the sequence the
    /// host gave for it. See `isEchoOfPushedPicture`.
    private var pushedPicture: (changeCount: Int, sequence: Int)? { didSet { remember() } }
    /// The same for text, on a host that does not say whose its copy is.
    private var pushedText: String? { didSet { remember() } }
    /// Words this bridge sent as the connection went: the PC may have them,
    /// though it never said so. Until it takes something.
    private var triedTexts: Set<String> = [] { didSet { remember() } }
    /// The host sequence whose picture failed to come once and was asked for
    /// again; see `pullImage`.
    private var retriedImageSequence: Int?
    /// A picture the host named is on its way here; see `remember`.
    private var fetchingPicture = false { didSet { remember() } }
    /// The Mac copy that the host failed to take once and is sent again; see
    /// `sendAgainOnce`.
    private var retriedChangeCount: Int?
    /// The Mac copy whose picture could not go, so that its address does.
    private var addressInstead: Int?
    /// The Mac copy the host last failed to take, until one crosses; see
    /// `hostCameBack`.
    private var untakenChangeCount: Int?
    /// The Mac copy that files put on the PC's clipboard have replaced there;
    /// it does not go over them however its own sending ended. See `adopt`.
    private var supersededChangeCount: Int?
    /// The Mac copy on its way to the PC.
    private var sendingChangeCount: Int?
    private var inFlight = false
    /// How often sync was turned on: an answer to something asked before that
    /// says nothing any more.
    private var starts = 0
    /// A sync asked for while a request was on the wire, run as soon as it is
    /// answered rather than left to the next tick.
    private var syncAgain = false
    /// The next answer from the host is a baseline to remember, not a change
    /// to copy over.
    private var adoptsRemoteBaseline = false { didSet { remember() } }
    /// What was on the PC's clipboard when it was last looked at, or given
    /// any. The number of a clipboard can move with nothing copied, and it
    /// is no newer for it than a copy kept here that a PC did not take; see
    /// `isWhatItHad`.
    private var held: Held? { didSet { remember() } }
    private enum Held: Equatable {
        /// As the PC gave them: brought over, or its baseline, which was not.
        case its(text: String, rich: AgentConnection.RichText)
        /// This Mac's, in the Mac's line endings.
        case ours(String)
        /// A picture, by its mark once that is known; see `learnItsPicture`.
        case picture(mark: String?)
        /// Something that does not cross, as files.
        case other
        init?(_ remote: AgentConnection.RemoteClipboard) {
            guard !remote.isPrivate else { return nil }
            guard !remote.text.isEmpty else {
                guard !remote.hasImage else {
                    self = .picture(mark: nil)
                    return
                }
                guard remote.isEmpty != true else { return nil }
                self = .other
                return
            }
            self = .its(text: remote.text, rich: remote.rich)
        }
    }
    /// The PC's clipboard number whose picture was asked for its mark in vain,
    /// how often, and when it may be asked for again.
    private var markless: (sequence: Int, tries: Int, until: Date)?
    /// The PC's clipboard number whose picture was there before this bridge
    /// looked, and is not brought over.
    private var pictureAtBaseline: Int?
    /// What was on the Mac's clipboard as the picture in `held` was copied
    /// over there, and so is older than it. Of a picture that was there before
    /// there is none.
    private var pictureIsOver: Int? { didSet { remember() } }
    /// `held` is a picture of this Mac's that the PC took, and has not said
    /// is the Mac's.
    private var heldWasSent = false { didSet { remember() } }
    /// How long a picture is not asked for its mark after `tries` in vain:
    /// something has the PC's clipboard open, or the host cannot read it.
    static func markPause(_ tries: Int) -> TimeInterval { min(30, pow(2, Double(min(tries, 5)) - 1)) }
    /// Replaced in the tests.
    var markPause: (Int) -> TimeInterval = ClipboardBridge.markPause
    /// How often a picture under a new number is asked for its mark before it
    /// is taken for a new one.
    private static let markTries = 5
    /// The Mac copy this PC refused, or missed: whether anything was copied
    /// there since is looked at before it goes.
    private var looksBeforeSending: Int?
    /// What the last bridge brought over as its stream opened, which nobody
    /// had copied just then and may be older than what was here.
    private static var pulledOnOpening: [NSPasteboard.Name: Int] = [:]

    /// What a running bridge knows of the PC's clipboard, for the next bridge
    /// on the same pasteboard and the same PC; see `init`.
    private struct Carried {
        let host: String
        /// The Mac copy it goes with.
        let changeCount: Int
        let sequence: Int
        let text: String?
        let rich: AgentConnection.RichText?
        let broughtRich: AgentConnection.RichText?
        let image: String?
        let pushedPicture: (changeCount: Int, sequence: Int)?
        let pushedText: String?
        let triedTexts: Set<String>
        let held: Held?
        let heldWasSent: Bool
        let pictureIsOver: Int?
    }
    /// One for each PC, the last of them the latest: another PC's stream in
    /// between, or a copy refused there, changes nothing of what was seen on
    /// this one. In memory only, as `handledChangeCounts` is.
    private static var carried: [NSPasteboard.Name: [Carried]] = [:]

    /// Keep what this bridge knows for the next one. Only while running: one
    /// that is stopped has sync off or is being replaced, and an answer that
    /// reaches it then is not what the next bridge starts from. And only a
    /// sequence that has been looked at: one still to be adopted as a
    /// baseline says nothing of what the Mac holds, and neither does one
    /// whose picture is still being fetched -- a bridge replaced before it
    /// came would have the next one told "unchanged", and the picture would
    /// never come.
    private func remember() {
        guard isRunning, let name = host.name else { return }
        // Of a copy still to be sent, `lastLocalChangeCount` is one short.
        let changeCount = untakenChangeCount == pasteboard.changeCount
            ? pasteboard.changeCount : lastLocalChangeCount
        // The Mac's own number only goes up: one it has passed is no use.
        var kept = (Self.carried[pasteboard.name] ?? []).filter {
            $0.host != name && $0.changeCount >= lastLocalChangeCount
        }
        if let sequence = lastRemoteSequence, !adoptsRemoteBaseline, !fetchingPicture {
            kept.append(Carried(
                host: name, changeCount: changeCount, sequence: sequence,
                text: lastSyncedText, rich: lastSyncedRich, broughtRich: broughtRich, image: lastSyncedImage,
                pushedPicture: pushedPicture, pushedText: pushedText, triedTexts: triedTexts, held: held,
                heldWasSent: heldWasSent, pictureIsOver: pictureIsOver))
        }
        Self.carried[pasteboard.name] = kept
    }
    /// Whether a Mac copy may go to the PC right now: one of the stream's
    /// windows has the keyboard.
    private let mayPush: () -> Bool

    /// Until when the host is asked every `briskInterval` rather than every
    /// `idleInterval`.
    private var briskUntil = Date.distantPast
    /// Until when the host is not asked at all, after it could not answer.
    /// Most often that is another program holding the PC's clipboard open,
    /// and the host spends up to a fifth of a second retrying before it says
    /// so, with its other commands -- focus, placement -- waiting behind it.
    /// Asked again at the brisk pace, that would be most of every second.
    private var quietUntil = Date.distantPast
    static let briskInterval: TimeInterval = 0.25
    static let idleInterval: TimeInterval = 1.0
    /// How long the brisk pace outlasts the stream having the keyboard. ⌘C
    /// pressed just before ⌘Tab can reach the PC's clipboard after the sync the
    /// switch itself asked for, and this is what still brings it over in time.
    private static let briskSpell: TimeInterval = 2.0

    /// How long a Mac copy keeps the same change count, from when the bridge
    /// first sees it, before it may be sent. A password manager's steps are
    /// moments apart; a ⌘V after a ⌘Tab is not that quick.
    static let settleTime: TimeInterval = 0.1
    private let settleTime: TimeInterval
    /// Whether it looks by itself, every so often. Not in a test that takes
    /// each step itself: on a slow Mac the timer took one in between.
    private let polls: Bool
    /// The Mac copy waiting out `settleTime`: its change count, and when the
    /// bridge first saw it.
    private var unsettledCopy: (changeCount: Int, seenAt: Date)?
    /// Looks at that copy again the moment it has settled, rather than at the
    /// next tick, while the stream has the keyboard: a paste may be waiting.
    private var settleTimer: Timer?

    private static let privateTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
        // The older names, from before the convention, which some
        // applications still set on their own: 1Password's, the one
        // TextExpander and Butler share, TypeIt4Me's and Typinator's.
        NSPasteboard.PasteboardType("com.agilebits.onepassword"),
        NSPasteboard.PasteboardType("de.petermaurer.TransientPasteboardType"),
        NSPasteboard.PasteboardType("com.typeit4me.clipping"),
        NSPasteboard.PasteboardType("Pasteboard generator type"),
    ]

    /// Whether a pasteboard holding these types is to stay on this Mac.
    ///
    /// `NSPasteboard.types` is the union over every item, so a marker on any
    /// one of them keeps the whole copy here.
    static func isPrivate(types: [NSPasteboard.PasteboardType]?) -> Bool {
        !privateTypes.isDisjoint(with: types ?? [])
    }

    // Both walk Unicode scalars rather than Characters: Swift treats CRLF as a
    // single Character, so a Character-wise search for "\n" never finds the
    // one inside it.

    /// Text as Windows keeps it: every LF preceded by a CR. One already
    /// preceded by a CR is left alone.
    static func windowsLineEndings(_ text: String) -> String {
        guard text.unicodeScalars.contains("\n") else { return text }
        var out = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            if scalar == "\n" && previous != "\r" { out.append("\r") }
            out.append(scalar)
            previous = scalar
        }
        return String(out)
    }

    /// Text as the Mac keeps it: CRLF folded to LF, and with it any run of CRs
    /// before an LF — what an edit control's soft line break, or a CRLF
    /// converted twice, leaves. So what comes out holds no CRLF, and folding
    /// it again changes nothing. A CR not followed by an LF is left alone.
    static func macLineEndings(_ text: String) -> String {
        guard text.unicodeScalars.contains("\r") else { return text }
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            // The CRs at the end of what is out so far are the ones right
            // before this LF.
            if scalar == "\n" {
                while out.last == "\r" { out.removeLast() }
            }
            out.append(scalar)
        }
        return String(out)
    }

    convenience init(agent: AgentConnection, mayPush: @escaping () -> Bool) {
        self.init(host: Host(agent: agent), pasteboard: .general, mayPush: mayPush)
    }

    /// - Parameter settleTime: `ClipboardBridge.settleTime`, other than in
    ///   the tests that are not about it.
    init(host: Host, pasteboard: NSPasteboard, settleTime: TimeInterval = ClipboardBridge.settleTime,
         polls: Bool = true,
         mayPush: @escaping () -> Bool) {
        self.host = host
        self.pasteboard = pasteboard
        self.settleTime = settleTime
        self.polls = polls
        self.mayPush = mayPush
        // Something copied on the Mac since the last bridge dealt with the
        // clipboard is a copy waiting to cross, not a baseline. Taken as the
        // baseline, the first read brought the PC's clipboard over it: copy a
        // link, open the stream or Switch App, and the link was gone from both
        // machines. So it goes to the PC once the stream has the keyboard, and
        // the PC's is only adopted. With no bridge before it there is nothing
        // to tell an old copy from a new one, and the PC's comes over as it
        // always has.
        //
        // One meant for another PC neither goes to this one nor is lost to
        // it: kept here, and for that PC, until something newer is copied.
        var isForAnotherPC = false
        if let left = Self.untakenCopies[pasteboard.name], left.changeCount == pasteboard.changeCount {
            isForAnotherPC = !Self.isSamePC(left.host, host.name)
            // For `stop`, should this bridge never send it either.
            if !isForAnotherPC { self.untakenChangeCount = left.changeCount }
            Self.handledChangeCounts[pasteboard.name] = left.changeCount - (isForAnotherPC ? 0 : 1)
        }
        if !isForAnotherPC { Self.untakenCopies[pasteboard.name] = nil }
        let changeCount = pasteboard.changeCount
        let carried = host.name.flatMap { name in
            Self.carried[pasteboard.name]?.last {
                $0.changeCount == changeCount && Self.isSamePC($0.host, name)
            }
        }
        if let handled = Self.handledChangeCounts[pasteboard.name],
           handled != pasteboard.changeCount {
            self.lastLocalChangeCount = handled
            if let carried, untakenChangeCount == changeCount {
                // Refused there before: something copied on that PC since is
                // the newer of the two, and was lost under it.
                self.adoptsRemoteBaseline = false
                self.lastRemoteSequence = carried.sequence
                self.pushedPicture = carried.pushedPicture
                self.pushedText = carried.pushedText
                self.triedTexts = carried.triedTexts
                self.held = carried.held
                self.heldWasSent = carried.heldWasSent
                self.pictureIsOver = carried.pictureIsOver
                self.looksBeforeSending = changeCount
            } else {
                self.adoptsRemoteBaseline = true
            }
        } else {
            self.lastLocalChangeCount = pasteboard.changeCount
            self.adoptsRemoteBaseline = isForAnotherPC
            // Nothing copied here since the last bridge, and the same PC:
            // this one goes on from where that one was. Starting from
            // nothing, its first read was answered in full whether or not
            // the PC had copied anything, and written over the Mac's
            // clipboard: files, a password or a picture too big to send, all
            // rightly kept here, became the text the PC had held all along
            // at every Switch App and Retry; a copy that had crossed was
            // replaced by its own round trip, plain text and little else;
            // and a picture from the PC was fetched whole again. Asked from
            // the sequence the last bridge saw, the PC answers "unchanged"
            // unless something was copied there since.
            if let carried {
                // Its clipboard was looked at then: what it has now that it
                // did not is a copy made there since.
                self.adoptsRemoteBaseline = false
                self.lastRemoteSequence = carried.sequence
                self.lastSyncedText = carried.text
                self.lastSyncedRich = carried.rich
                self.broughtRich = carried.broughtRich
                self.lastSyncedImage = carried.image
                self.pushedPicture = carried.pushedPicture
                self.pushedText = carried.pushedText
                self.triedTexts = carried.triedTexts
                self.held = carried.held
                self.heldWasSent = carried.heldWasSent
                self.pictureIsOver = carried.pictureIsOver
            }
            noteFilesAtBaseline()
        }
        Self.handledChangeCounts[pasteboard.name] = self.lastLocalChangeCount
    }

    /// Whether two names bridges had for their PC are of the same one: its
    /// address, which changes as it is found at another, or is written another
    /// way.
    private static func isSamePC(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return a == b }
        return TokenStore.isSamePC(a, b)
    }

    /// Files already on the clipboard when this bridge takes it as its
    /// baseline -- copied in Finder before the stream opened -- are not a
    /// copy to cross, but ⌘V on the PC still won't paste them: said when
    /// the stream first takes the keyboard.
    private func noteFilesAtBaseline() {
        if pasteboard.types?.contains(.fileURL) == true, !Self.isPrivate(types: pasteboard.types) {
            filesNoteAtBaseline = pasteboard.changeCount
        }
    }

    deinit {
        stop()
    }

    var isRunning: Bool { timer != nil }

    /// How often the host is being asked right now; nil while stopped.
    var pollInterval: TimeInterval? { timer?.timeInterval }

    /// - Parameter resuming: sync is being turned on in Settings with a stream
    ///   already open, rather than the stream opening with it on.
    ///
    /// Said by the caller rather than worked out here, because a bridge that
    /// has never run is not proof of a stream that is just opening: one that
    /// opened with sync off is built and left stopped, and turning sync on
    /// later is its first start.
    func start(resuming: Bool) {
        guard timer == nil else { return }
        // Turned on mid-stream: whatever either side copied while sync was
        // off stays where it was copied, and the next copy is the first to
        // cross. Picking up either one would overwrite the other machine's
        // clipboard with something copied there when it was not being synced
        // -- the very thing having it off asked for. A stream opening with
        // sync on pulls the PC's clipboard over, as it always has.
        if resuming {
            lastLocalChangeCount = pasteboard.changeCount
            untakenChangeCount = nil
            noteFilesAtBaseline()
            adoptsRemoteBaseline = true
            // Asked for in full: what the PC has had all along is to be known
            // when its number moves with nothing copied.
            lastRemoteSequence = nil
            lastSyncedText = nil
            lastSyncedImage = nil
            pushedPicture = nil
            pushedText = nil
            triedTexts = []
            held = nil
            heldWasSent = false
            looksBeforeSending = nil
            pictureIsOver = nil
            starts += 1
            // Nor does the next bridge go on from before sync was off.
            Self.carried[pasteboard.name] = nil
        }
        schedule(every: Self.idleInterval)
        Log.info("[clipboard] syncing with the host")
    }

    /// Sync is off: whatever is copied on the Mac from now until a bridge
    /// next starts is not a copy waiting to cross, so the next bridge must not
    /// treat it as one. Called when sync is turned off, and for a bridge built
    /// with it off.
    func forgetHandledCopies() {
        Self.handledChangeCounts[pasteboard.name] = nil
        Self.untakenCopies[pasteboard.name] = nil
        Self.carried[pasteboard.name] = nil
    }

    func stop() {
        // A copy the PC did not take, or has yet to answer for, is left to the
        // next bridge. Counted as dealt with, one made while the connection
        // was down never crossed once the app was opened again, and the PC's
        // clipboard was then brought over it.
        if isRunning, let untaken = sendingChangeCount ?? untakenChangeCount,
           untaken == pasteboard.changeCount, untaken != supersededChangeCount {
            Self.untakenCopies[pasteboard.name] = (untaken, host.name)
        }
        timer?.invalidate()
        timer = nil
        settleTimer?.invalidate()
        settleTimer = nil
        syncAgain = false
        // Not said yet, it is asked again when sync is turned back on.
        forgetFilesToTell()
    }

    /// Sync now rather than at the next tick: one of the stream's windows has
    /// just taken the keyboard or given it up, which is when a paste on the
    /// other machine is about to follow. See the note on the class.
    func syncNow() {
        guard isRunning else { return }
        briskUntil = Date().addingTimeInterval(Self.briskSpell)
        // Worth one more try even straight after a failure: a paste is about
        // to depend on it.
        quietUntil = .distantPast
        tickWhenFree()
    }

    /// A tick now, or as soon as the request on the wire is answered.
    private func tickWhenFree() {
        if inFlight {
            syncAgain = true
        } else {
            tick()
        }
    }

    /// A tick at `date`, when the copy waiting out `settleTime` has done so.
    private func lookAgain(at date: Date) {
        guard settleTimer == nil else { return }
        let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.settleTimer = nil
            self.tickWhenFree()
        }
        RunLoop.main.add(timer, forMode: .common)
        settleTimer = timer
    }

    /// The timer at `interval`, replaced only when the interval changes.
    private func schedule(every interval: TimeInterval) {
        if let timer, timer.timeInterval == interval { return }
        timer?.invalidate()
        let first = polls ? Date().addingTimeInterval(interval) : .distantFuture
        let timer = Timer(fire: first, interval: interval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// The request on the wire has its answer; a sync asked for meanwhile
    /// goes now.
    private func settle() {
        inFlight = false
        if syncAgain {
            syncAgain = false
            tick()
        }
    }

    /// A picture that did not come is asked for again, but not once there is
    /// something newer here, `changeCount`: that kept its number from the host,
    /// which then could not say that it was the same, and from the next stream.
    private func giveUpOlderPicture(_ changeCount: Int) {
        if lastRemoteSequence == nil, !adoptsRemoteBaseline, let over = pictureIsOver, over != changeCount {
            lastRemoteSequence = retriedImageSequence
        }
    }

    private func tick() {
        // Reached from an answer as well as from the timer, and an answer can
        // arrive after a stop.
        guard isRunning else { return }
        let now = Date()
        let streamHasKeyboard = mayPush()
        if streamHasKeyboard { briskUntil = now.addingTimeInterval(Self.briskSpell) }
        schedule(every: now < briskUntil ? Self.briskInterval : Self.idleInterval)
        guard !inFlight else { return }

        // Local change wins when both moved: what was just copied on this
        // machine is the more recent intent.
        let changeCount = pasteboard.changeCount
        if filesToTell.map({ $0.changeCount != changeCount }) == true { forgetFilesToTell() }
        sayFilesCopied()
        if streamHasKeyboard, filesNoteAtBaseline == changeCount, changeCount == lastLocalChangeCount {
            filesNoteAtBaseline = nil
            tellFilesCopied(changeCount)
        }
        giveUpOlderPicture(changeCount)
        if changeCount != lastLocalChangeCount {
            if Self.isPrivate(types: pasteboard.types) {
                lastLocalChangeCount = changeCount
                lastSyncedText = nil
                lastSyncedImage = nil
                Log.info("[clipboard] a private item was copied; not sending it to the host")
                return
            }
            // Not trusted the moment it is seen: its marker may be on its way.
            // See the note on the class.
            let seenAt = unsettledCopy.flatMap { $0.changeCount == changeCount ? $0.seenAt : nil }
                ?? now
            unsettledCopy = (changeCount, seenAt)
            let settlesAt = seenAt.addingTimeInterval(settleTime)
            if now < settlesAt {
                if streamHasKeyboard { lookAgain(at: settlesAt) }
                return
            }
            // Held until a SolStream window has the keyboard, and the PC's
            // clipboard is not pulled over it meanwhile — that would overwrite
            // what was just copied here.
            guard streamHasKeyboard else { return }
            if looksBeforeSending == changeCount {
                if now >= quietUntil { lookBeforeSending(changeCount) }
                return
            }
            // Cut to the host's budget while the lines are still the Mac's.
            // Windows' are a byte longer each, and cut after converting, a copy
            // that fits would lose its tail.
            //
            // A copy of files is not text, though Finder puts their names on
            // the clipboard as a string too: sent, the PC's clipboard became
            // "report.pdf" in place of whatever it held.
            let isFiles = pasteboard.types?.contains(.fileURL) ?? false
            let isPicture = addressInstead != changeCount && Self.isPictureWithItsAddress(pasteboard)
            let local = isFiles || isPicture ? nil
                : pasteboard.string(forType: .string).map(Self.payload)
            // Looked at once more, after the text: sent only while it is still
            // the copy that settled, and still not private. Otherwise the next
            // tick sees what it has become.
            guard pasteboard.changeCount == changeCount,
                  !Self.isPrivate(types: pasteboard.types) else { return }
            // A picture offered only as TIFF has to be made a PNG first, and
            // not here: see `encodeThenPush`.
            if local == nil, !isFiles, pasteboard.types?.contains(.png) != true,
               let tiff = pasteboard.data(forType: .tiff) {
                encodeThenPush(tiff, changeCount: changeCount)
                return
            }
            lastLocalChangeCount = changeCount
            // Nothing to send is not the same as nothing to say, and neither is
            // sent: a Mac clipboard holding an image has no string on it at all
            // and `local` is nil, while one the user has emptied has a string of
            // no length. Sending the second would clear the host's clipboard, and
            // the host cannot tell that apart from the first — see the note on
            // the class, and the matching guard on the remote side below.
            let rich = local.map { $0.truncated || $0.text.isEmpty } ?? true
                ? AgentConnection.RichText() : Self.richText(on: pasteboard)
            if let local, !local.text.isEmpty,
               local.text != lastSyncedText || rich != lastSyncedRich {
                if local.truncated {
                    Log.info("[clipboard] trimmed to \(local.text.utf8.count) bytes for the host")
                    onTextCut?(Self.cutForPCNote)
                }
                let sent = local.text
                lastSyncedText = sent
                lastSyncedRich = rich
                lastSyncedImage = nil
                inFlight = true
                sendingChangeCount = changeCount
                let done: (Int?) -> Void = { [weak self, starts, name = pasteboard.name] answer in
                    let lost = answer == AgentConnection.answerLost
                    let sequence = lost ? nil : answer
                    DispatchQueue.main.async {
                        if sequence != nil { Self.taken(changeCount, from: name) }
                        guard let self else { return }
                        self.sendingChangeCount = nil
                        guard starts == self.starts else { return self.settle() }
                        if let sequence {
                            self.untakenChangeCount = nil
                            // Adopt the sequence our own write produced, so it is
                            // not read back as a remote change on the next tick.
                            self.lastRemoteSequence = sequence
                            // A sequence of our own is a baseline already; the next read is a
                            // real answer, and a copy made on the PC since must come over.
                            self.adoptsRemoteBaseline = false
                            self.held = .ours(sent)
                            self.pushedText = sent
                            self.pushedPicture = nil
                            self.triedTexts = []
                        } else if self.lastSyncedText == sent {
                            if lost {
                                self.triedTexts.insert(sent)
                                self.pushedText = sent
                                // Files there now would be others.
                                if self.held == .other { self.held = nil }
                            }
                            // Not taken — most often another program holding
                            // the PC's clipboard open — so the PC does not hold
                            // it, and the same text copied again goes again.
                            self.lastSyncedText = nil
                            self.sendAgainOnce(changeCount)
                        }
                        self.settle()
                    }
                }
                let text = Self.windowsLineEndings(sent)
                if let writeRich = host.writeRich, !rich.isEmpty {
                    writeRich(text, rich, done)
                } else {
                    host.write(text, done)
                }
                return
            }
            if local.map({ $0.text.isEmpty }) ?? true {
                // An image, or nothing: either way the Mac no longer holds
                // what crossed last.
                lastSyncedText = nil
            }
            var tooLarge = false
            if local == nil, let png = Self.png(on: pasteboard, tooLarge: &tooLarge) {
                let digest = Self.digest(png)
                if digest != lastSyncedImage {
                    pushImage(png, digest: digest, changeCount: changeCount)
                    return
                }
            } else {
                // Text, files, a picture too big to send, or nothing: the Mac
                // no longer holds the picture that crossed last.
                lastSyncedImage = nil
                if tooLarge, toldTooLarge != changeCount {
                    toldTooLarge = changeCount
                    onPictureTooLarge?()
                }
                if isFiles { tellFilesCopied(changeCount) }
                if isPicture, sendsAddressInstead(changeCount) { return tick() }
            }
        }

        guard now >= quietUntil else { return }
        inFlight = true
        // A copy made here while the answer is on its way is newer than
        // anything the answer can say.
        let changeCountAsked = pasteboard.changeCount
        giveUpOlderPicture(changeCountAsked)
        let isFirst = lastRemoteSequence == nil
        askHost { [weak self, starts] remote, hadPicture in
            DispatchQueue.main.async {
                guard let self else { return }
                // After the answer is applied, so a sync waiting on it starts
                // from what it said -- or after the picture it named, which
                // settles for itself.
                var handedOff = false
                defer { if !handedOff { self.settle() } }
                // Not with a sync waiting on this answer: that was asked for
                // because a paste is about to depend on it.
                if remote == nil && !self.syncAgain {
                    self.quietUntil = Date().addingTimeInterval(Self.idleInterval)
                }
                // Asked for before a stop and answered after it: sync is off
                // now, so the answer is not applied. Nor once it is on again.
                guard let remote, self.isRunning, starts == self.starts else { return }
                // Only the first answer after a picture went can be its echo.
                let pushed = self.pushedPicture, pushedText = self.pushedText
                self.pushedPicture = nil
                self.pushedText = nil
                let before = self.lastRemoteSequence
                self.lastRemoteSequence = remote.sequence
                // As a baseline too when this Mac has sent something already,
                // which the PC refused before it said what it holds: that is
                // what it held all along.
                if self.adoptsRemoteBaseline
                    || (isFirst && self.untakenChangeCount == self.pasteboard.changeCount) {
                    self.adoptsRemoteBaseline = false
                    guard !remote.isUnchanged else { return }
                    self.held = Held(remote)
                    if self.held == .picture(mark: nil), remote.isOurs != true {
                        self.pictureAtBaseline = remote.sequence
                        handedOff = self.learnItsPicture(sequence: remote.sequence)
                    }
                    return
                }
                guard !remote.isUnchanged else {
                    handedOff = self.learnItsPicture(sequence: remote.sequence)
                    return
                }
                // What this Mac put there, whose number has moved with nothing
                // copied: the Mac has it, or something newer. Its own copy
                // came back over a password copied here since. Unless what the
                // Mac has is only what another PC held as its stream opened:
                // this PC's comes over as its own opens, like any other.
                self.noteOurs(remote)
                guard remote.isOurs != true
                    || (isFirst && Self.pulledOnOpening[self.pasteboard.name] == changeCountAsked)
                else { return }
                // Nor is what the PC held before, under another number.
                if self.isWhatItHad(remote, hadPicture: hadPicture, pushed: pushed,
                                    pushedText: pushedText) { return }
                // Nor is nothing at all, as after the PC was restarted.
                if self.keepsUntaken, self.holdsNothing(remote, since: before) { return }
                self.held = Held(remote)
                self.heldWasSent = false
                self.pictureIsOver = remote.hasImage ? changeCountAsked : nil
                // The PC's copy is newer than one it refused, which no later
                // stream is to put over it.
                self.untakenChangeCount = nil
                // Said once per copy: the next poll passes this sequence back,
                // and the host answers "unchanged" without looking again.
                if remote.isPrivate {
                    self.lastSyncedText = nil
                    self.lastSyncedImage = nil
                    Log.info("[clipboard] a private item was copied on the host; "
                             + "not bringing it to the Mac")
                    return
                }
                // Empty text is not an empty clipboard — it is also how an image
                // on the host arrives. See the note on the class: this is why the
                // Mac's clipboard is left alone rather than cleared.
                let text = Self.macLineEndings(remote.text)
                guard !text.isEmpty else {
                    self.lastSyncedText = nil
                    // With a host that says whose it is, there is no guessing.
                    if remote.hasImage, remote.isOurs == nil, let pushed,
                       self.isEchoOfPushedPicture(pushed, changeCountAsked: changeCountAsked) {
                        self.heldWasSent = true
                        Log.info("[clipboard] the PC's picture is the one just sent; "
                                 + "not bringing it back")
                    } else if remote.hasImage {
                        // The answer is settled when the picture has come.
                        handedOff = true
                        self.pullImage(sequence: remote.sequence, changeCountAsked: changeCountAsked,
                                       onOpening: isFirst)
                    } else {
                        self.lastSyncedImage = nil
                    }
                    return
                }
                guard text != self.lastSyncedText || self.isNewFormatting(remote) else {
                    // The echo of a copy sent, or the same words copied there
                    // with other formatting, which an older host leaves no way
                    // to tell apart: either way the Mac's, copied again, may
                    // go.
                    if remote.rich != .init() || self.lastSyncedRich != .init() {
                        self.lastSyncedRich = nil
                    }
                    return
                }
                // Local change wins when both moved, here too: the Mac's copy
                // goes to the PC in its turn.
                guard self.pasteboard.changeCount == changeCountAsked else {
                    self.lastSyncedText = nil
                    return
                }

                self.lastSyncedText = text
                self.lastSyncedImage = nil
                self.pasteboard.clearContents()
                self.pasteboard.setString(text, forType: .string)
                // Its formatting beside it, for an app that pastes formatted.
                Self.put(remote.rich, on: self.pasteboard)
                self.lastSyncedRich = Self.richText(on: self.pasteboard)
                self.broughtRich = remote.rich
                // Writing bumps the local counter; record it now so this write is
                // not mistaken for the user copying something next tick.
                self.lastLocalChangeCount = self.pasteboard.changeCount
                Self.pulledOnOpening[self.pasteboard.name] = isFirst ? self.lastLocalChangeCount : nil
                if remote.wasTruncated {
                    Log.info("[clipboard] the host truncated its clipboard text to fit "
                             + "its transfer limit")
                    self.onTextCut?(Self.cutFromPCNote)
                }
            }
        }
    }

    /// The PC says that what it has is this Mac's, perhaps a copy whose answer
    /// was lost: what it had before may be copied there anew.
    private func noteOurs(_ remote: AgentConnection.RemoteClipboard) {
        guard remote.isOurs == true else { return }
        heldWasSent = false
        held = remote.text.isEmpty ? .picture(mark: nil) : .ours(Self.macLineEndings(remote.text))
    }

    /// Whether what is here is a copy a PC did not take, this one or another,
    /// and so is to be given up only for one that is newer.
    private var keepsUntaken: Bool {
        let changeCount = pasteboard.changeCount
        return untakenChangeCount == changeCount
            || Self.untakenCopies[pasteboard.name]?.changeCount == changeCount
    }

    /// Whether the PC's clipboard has what it had when it was last looked at,
    /// and that is older than what is here. Only while a copy is kept, or when
    /// the host says that whoever copied it is gone: at any other time the same
    /// words copied again there are to come, and cannot be told from a number
    /// that moved by itself.
    /// - Parameter hadPicture: what `askHost` said of it.
    /// - Parameter pushed: `pushedPicture`, if this is the first answer since;
    ///   `pushedText` likewise.
    private func isWhatItHad(_ remote: AgentConnection.RemoteClipboard, hadPicture: Bool,
                             pushed: (changeCount: Int, sequence: Int)?, pushedText: String?) -> Bool {
        // What was just sent, whose number moves once more as the PC lets go
        // of its clipboard, when something newer that does not cross, as a
        // password, was copied here since.
        if remote.isOurs == nil, !remote.isPrivate {
            if let pushedText, lastSyncedText != pushedText,
               Self.macLineEndings(remote.text) == pushedText {
                held = .ours(pushedText)
                return true
            }
            if let pushed, remote.hasImage, remote.text.isEmpty,
               pushed.changeCount != pasteboard.changeCount {
                if !hadPicture { held = .picture(mark: nil) }
                return true
            }
        }
        // Also with something newer copied here while it was asked.
        if hadPicture { return true }
        guard keepsUntaken || remote.isLeft else { return false }
        guard let now = Held(remote) else { return false }
        if case .picture = now {
            guard remote.isOurs == nil, pushed != nil else { return false }
            // The one just sent, whatever was there before it.
            held = now
            return true
        }
        if now == held { return true }
        // A host that does not say whose they are: words of this Mac's that it
        // took, or the kept copy itself, taken with the answer lost.
        guard remote.isOurs == nil, !remote.text.isEmpty else { return false }
        let text = Self.macLineEndings(remote.text)
        guard held == .ours(text) || triedTexts.contains(text)
            || pasteboard.string(forType: .string).map({ Self.payload($0).text }) == text else { return false }
        held = .ours(text)
        return true
    }

    /// Read the PC's clipboard, and say with it whether a picture there is the
    /// one there before, under another number. Only as in `isWhatItHad`, and
    /// only of a picture whose mark is known: any other is taken for a new one,
    /// unless the host says it is not. No answer when its mark cannot be had just
    /// now: taken for new, it would go over the kept copy for good.
    private func askHost(_ done: @escaping (AgentConnection.RemoteClipboard?, _ hadPicture: Bool) -> Void) {
        var hadOne = false, mark: String?
        if case .picture(let known) = held { (hadOne, mark) = (true, known) }
        let keepsUntaken = keepsUntaken
        // Not read below, which runs on the connection's queue.
        let markless = markless
        // The host says of any picture that a program has just left that it is
        // the same. Taken for that where the Mac has something newer than the
        // one before, and asked for where it does not.
        let isOlder = pictureIsOver != pasteboard.changeCount
        host.read(lastRemoteSequence) { [weak self, host] remote in
            guard hadOne, let remote, keepsUntaken || remote.isLeft, !remote.isUnchanged, remote.hasImage,
                  remote.text.isEmpty, remote.isOurs != true else { return done(remote, false) }
            guard let mark else { return done(remote, remote.isLeft && (keepsUntaken || isOlder)) }
            if let markless, markless.sequence == remote.sequence, Date() < markless.until {
                return done(nil, false)
            }
            host.imageMark(remote.sequence) { found in
                DispatchQueue.main.async {
                    guard let self, found == nil else { return done(remote, found == mark) }
                    self.failedToMark(remote.sequence)
                    done(self.markless!.tries < Self.markTries ? nil : remote, false)
                }
            }
        }
    }

    private func failedToMark(_ sequence: Int) {
        let tries = (markless?.sequence == sequence ? markless!.tries : 0) + 1
        markless = (sequence, tries, Date().addingTimeInterval(markPause(tries)))
    }

    /// The PC's clipboard has not moved, and what it holds is a picture this
    /// bridge has not seen: its mark is learned now, while a copy is kept that
    /// the picture is older than. Or one it sent, to a host that does not say
    /// whose it is, or one that was there before the bridge: those at once, as
    /// the next copy may be made with the connection gone, or be refused by a
    /// clipboard that cannot be read then either. Fetched at any other time it
    /// would be for nothing. True when that is under way, and settles by itself.
    private func learnItsPicture(sequence: Int) -> Bool {
        let wasThere = pictureAtBaseline == sequence
            && (markless?.sequence == sequence ? markless!.tries : 0) < Self.markTries
        guard keepsUntaken || heldWasSent || wasThere, !syncAgain, held == .picture(mark: nil),
              markless?.sequence != sequence || Date() >= markless!.until else { return false }
        host.imageMark(sequence) { [weak self] mark in
            DispatchQueue.main.async {
                guard let self else { return }
                defer { self.settle() }
                guard self.lastRemoteSequence == sequence, self.held == .picture(mark: nil) else { return }
                if let mark {
                    self.held = .picture(mark: mark)
                } else {
                    self.failedToMark(sequence)
                }
            }
        }
        return true
    }

    /// Whether there is nothing on the PC's clipboard, and that is not because
    /// somebody copied something there that does not cross. A host that does
    /// not say is taken to have been restarted when its number has gone down.
    private func holdsNothing(_ remote: AgentConnection.RemoteClipboard, since before: Int?) -> Bool {
        remote.text.isEmpty && !remote.hasImage && !remote.isPrivate
            && remote.isEmpty ?? (before.map { remote.sequence < $0 } ?? true)
    }

    /// Text on the Mac's clipboard as it goes to the PC. Text on Windows ends
    /// at the first NUL, and what is left of it there came back over the
    /// Mac's copy.
    private static func payload(_ text: String) -> (text: String, truncated: Bool) {
        AgentConnection.clipboardPayload(macLineEndings(
            text.replacingOccurrences(of: "\0", with: "", options: .literal)))
    }

    /// Ask whether anything was copied on the PC since this bridge, or the last
    /// one there, looked. If so that is newer, and comes over; if not, the
    /// Mac's copy goes.
    private func lookBeforeSending(_ changeCount: Int) {
        inFlight = true
        askHost { [weak self] remote, hadPicture in
            DispatchQueue.main.async {
                guard let self else { return }
                defer { self.settle() }
                guard let remote, self.isRunning, self.looksBeforeSending == changeCount else {
                    // Not one that can take a copy either.
                    self.quietUntil = Date().addingTimeInterval(Self.idleInterval)
                    return
                }
                self.looksBeforeSending = nil
                self.syncAgain = true
                let pushed = self.pushedPicture, pushedText = self.pushedText
                self.pushedPicture = nil
                self.pushedText = nil
                self.noteOurs(remote)
                // A PC that was restarted has another number, and nothing.
                let holdsNothing = self.holdsNothing(remote, since: self.lastRemoteSequence)
                let isNewer = !remote.isUnchanged && remote.isOurs != true && !holdsNothing
                    && !self.isWhatItHad(remote, hadPicture: hadPicture, pushed: pushed,
                                         pushedText: pushedText)
                guard isNewer else {
                    self.lastRemoteSequence = remote.sequence
                    return
                }
                // Read again in the ordinary way, as nothing here is waiting
                // to go any more.
                guard self.pasteboard.changeCount == changeCount else { return }
                Log.info("[clipboard] something newer was copied on the PC than what it missed")
                self.untakenChangeCount = nil
                self.lastLocalChangeCount = changeCount
            }
        }
    }

    /// Whether the words both sides hold were copied again on the PC in other
    /// formatting, or none. Only when the host says the copy is not this
    /// Mac's: Windows rewords the HTML it is given, so the Mac's own comes
    /// back looking like another.
    private func isNewFormatting(_ remote: AgentConnection.RemoteClipboard) -> Bool {
        guard remote.isOurs == false else { return false }
        if let broughtRich { return remote.rich != broughtRich }
        return !(remote.rich.isEmpty && lastSyncedRich?.isEmpty == true)
    }

    /// The formatting on the pasteboard beside its text: HTML and RTF, as
    /// browsers, Mail, Notes and TextEdit put them. `travelling()` leaves out
    /// what would not fit.
    static func richText(on pasteboard: NSPasteboard) -> AgentConnection.RichText {
        let html = pasteboard.string(forType: .html)
        let rtf = pasteboard.data(forType: .rtf).flatMap { String(data: $0, encoding: .ascii) }
        return AgentConnection.RichText(html: html, rtf: rtf).travelling()
    }

    /// HTML that says it is UTF-8, as it is. Windows' HTML Format is UTF-8 by
    /// definition and Chrome's and Edge's say nothing more, while AppKit reads
    /// undeclared HTML as Latin-1: "café" pasted as "cafÃ©". Chrome on the Mac
    /// puts the same declaration in front of its own copies.
    static func declaringUTF8(_ html: String) -> String {
        let head = html.prefix(1024).lowercased()
        return head.contains("charset") ? html : "<meta charset=\"utf-8\">" + html
    }

    /// The PC's formatting onto the pasteboard, after its text.
    static func put(_ rich: AgentConnection.RichText, on pasteboard: NSPasteboard) {
        if let html = rich.html {
            pasteboard.setString(declaringUTF8(html), forType: .html)
        }
        if let rtf = rich.rtf, let data = rtf.data(using: .ascii) {
            pasteboard.setData(data, forType: .rtf)
        }
    }

    /// Something other than the bridge put `sequence` on the host's
    /// clipboard: files dropped on a window. What the Mac holds now, sent or
    /// waiting to be, does not go over them -- a URL copied in Safari before
    /// the drop would otherwise replace the files the moment the window took
    /// the keyboard, and ⌘V would paste the URL.
    func adopt(remoteSequence sequence: Int) {
        lastRemoteSequence = sequence
        adoptsRemoteBaseline = false
        held = nil
        looksBeforeSending = nil
        lastLocalChangeCount = pasteboard.changeCount
        // Files dropped since have a note of their own, which this one was not
        // to go over.
        if let files = filesToTell?.changeCount ?? filesNoteAtBaseline { toldFiles = files }
        forgetFilesToTell()
        filesNoteAtBaseline = nil
        // A write of the Mac's copy that fails after this must not send it
        // over what was just put on the PC's clipboard.
        retriedChangeCount = pasteboard.changeCount
        supersededChangeCount = pasteboard.changeCount
        untakenChangeCount = nil
        unsettledCopy = nil
        lastSyncedText = nil
        lastSyncedImage = nil
        pushedPicture = nil
        pushedText = nil
        triedTexts = []
    }

    // MARK: - Pictures

    /// Pixels past which a picture is not sent: 7680x4320, the most the host
    /// reads (kMaxClipboardImagePixels). A screenshot of a 6K display at its
    /// largest scaled size is 7520x4230 and fits. Past it, a picture whose PNG
    /// fit in 32 MB went over in full, sixty-odd round trips, to be refused.
    static let maxPicturePixels = 7680 * 4320

    /// Positive `width * height`, or nil when non-positive or overflowing `Int`.
    static func pixelCount(width: Int, height: Int) -> Int? {
        guard width > 0, height > 0 else { return nil }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return overflow ? nil : pixels
    }

    /// Its pixel count, from the header alone: nothing is decoded.
    static func pixelCount(of data: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return pixelCount(width: width, height: height)
    }

    /// Whether bytes from the PC are a PNG small enough to put on this Mac's
    /// clipboard without letting a crafted header exhaust memory when pasted.
    static func isSafeIncomingPNG(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= AgentConnection.maxClipboardImageBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              (CGImageSourceGetType(source) as String?) == "public.png",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              let pixels = pixelCount(width: width, height: height),
              pixels <= maxPicturePixels else { return false }
        return true
    }

    /// A picture copied on the Mac was too big to send, said once per copy:
    /// otherwise ⌘V on the PC pastes what was there before, and nothing says why.
    var onPictureTooLarge: (() -> Void)?
    private var toldTooLarge: Int?

    /// Files copied in Finder, said once per copy when the stream takes the
    /// keyboard: they are not sent -- the PC's clipboard would get their
    /// names -- so ⌘V there pasted what it had before, and nothing said why,
    /// or that dropping them on the window sends them.
    var onFilesCopied: ((String) -> Void)?
    private var toldFiles: Int?
    /// The baseline's change count while its files are still to be said.
    private var filesNoteAtBaseline: Int?
    static let filesCopiedNote =
        "Copied files don't paste on the PC. Drag them onto this window to send them."
    /// Folders, apps and packages are refused by a drop too: they go zipped.
    static let foldersCopiedNote =
        "Copied folders don't paste on the PC. Compress one, then drag the .zip onto this window."

    /// Whether one of them is a folder. Replaced in the tests.
    var isFolder: (URL) -> Bool = {
        (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }
    /// How long that is waited for. Not known by then, they are called files,
    /// as they are when only some are folders. Replaced in the tests.
    var folderPatience: TimeInterval = 0.5
    /// Where it is asked: off the main thread, as this comes when the stream
    /// takes the keyboard, and a disk that was asleep, or a server that had
    /// gone, held up the picture and the first keys with it. One at a time,
    /// for every bridge: a server that has gone holds one thread, not one for
    /// each stream opened meanwhile. Not private, for the tests.
    static let folders = DispatchQueue(label: "com.solstream.copied-files",
                                               qos: .userInitiated)
    /// The copy of files still to be said, its note once that is known, and
    /// what ends the asking.
    private var filesToTell: (changeCount: Int, note: String?,
                              asking: AgentConnection.UploadCancellation,
                              patience: DispatchWorkItem)?

    private func tellFilesCopied(_ changeCount: Int) {
        guard toldFiles != changeCount, filesToTell?.changeCount != changeCount else { return }
        forgetFilesToTell()
        let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                          options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let asking = AgentConnection.UploadCancellation()
        // The first answer ends the asking; a second finds it ended.
        let answered: (String) -> Void = { [weak self] note in
            guard !asking.isCancelled else { return }
            asking.cancel()
            self?.filesToTell?.patience.cancel()
            self?.filesToTell?.note = note
            self?.sayFilesCopied()
        }
        Self.folders.async { [isFolder] in
            let allFolders = !urls.isEmpty && urls.allSatisfy { !asking.isCancelled && isFolder($0) }
            DispatchQueue.main.async {
                answered(allFolders ? Self.foldersCopiedNote : Self.filesCopiedNote)
            }
        }
        let patience = DispatchWorkItem { answered(Self.filesCopiedNote) }
        filesToTell = (changeCount, nil, asking, patience)
        DispatchQueue.main.asyncAfter(deadline: .now() + folderPatience, execute: patience)
    }

    /// Said, and counted as said, only with a stream window there to say it
    /// in: left before the note was known, the stream says it once it has the
    /// keyboard again.
    private func sayFilesCopied() {
        guard let files = filesToTell, let note = files.note, isRunning,
              files.changeCount == pasteboard.changeCount, mayPush() else { return }
        filesToTell = nil
        toldFiles = files.changeCount
        onFilesCopied?(note)
    }

    private func forgetFilesToTell() {
        filesToTell?.asking.cancel()
        filesToTell?.patience.cancel()
        filesToTell = nil
    }

    /// Text too long to carry whole was cut to fit, with the note to show:
    /// otherwise a paste of a long log silently loses its end.
    var onTextCut: ((String) -> Void)?
    static let cutForPCNote =
        "The text you copied was too long to send whole. The PC has its first 256 KB."
    static let cutFromPCNote =
        "The text copied on the PC was too long to send whole. This Mac has its first 256 KB."

    /// What the stream window says when that happens.
    static let pictureTooLargeNote =
        "That picture is too big to paste on the PC (the most is 7680 × 4320 and 32 MB). "
        + "Save it as a file and drop it on the window instead."

    static func png(on pasteboard: NSPasteboard) -> Data? {
        var tooLarge = false
        return png(on: pasteboard, tooLarge: &tooLarge)
    }

    /// Whether the copy is a picture whose only words are an address. Safari's
    /// Copy Image writes the picture and, as a link and as text, where it came
    /// from or what it links to; taken for text, the PC pasted that address,
    /// and where only a picture can go, nothing. An address with anything
    /// beside it is text somebody selected, and so is one that is no link, or
    /// that comes with its looks or as a table: a spreadsheet's cell, which
    /// can bring a picture of itself.
    static func isPictureWithItsAddress(_ pasteboard: NSPasteboard) -> Bool {
        let types = pasteboard.types ?? []
        guard types.contains(.png) || types.contains(.tiff),
              types.contains(.URL) || types.contains(.init("Apple URL pasteboard type")),
              !types.contains(.rtf), !types.contains(.tabularText),
              let words = pasteboard.string(forType: .string)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !words.isEmpty else { return false }
        if words == pasteboard.string(forType: .URL) { return true }
        // The text is the address as a person reads it, so its escapes can
        // differ from the link's.
        guard words.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let colon = words.firstIndex(of: ":") else { return false }
        return ["http", "https", "data", "blob", "file"].contains(words[..<colon].lowercased())
    }

    /// The picture on `pasteboard` as PNG, if it holds one and is not a copy
    /// of files -- whose icons Finder puts beside them -- and it is not too
    /// big to send; `tooLarge` says when that is why there is none.
    static func png(on pasteboard: NSPasteboard, tooLarge: inout Bool) -> Data? {
        let types = pasteboard.types ?? []
        guard !types.contains(.fileURL) else { return nil }
        let direct = pasteboard.data(forType: .png)
        if let direct, let pixels = pixelCount(of: direct), pixels > maxPicturePixels {
            Log.info("[clipboard] a picture of \(pixels) pixels is too large to send to the host")
            tooLarge = true
            return nil
        }
        if let direct { return sendable(direct, tooLarge: &tooLarge) }
        return pasteboard.data(forType: .tiff).flatMap { png(fromTIFF: $0, tooLarge: &tooLarge) }
    }

    /// A TIFF as a PNG the host takes; `tooLarge` says when it is too big to
    /// be one. This is the slow part: a third of a second for a photo, more
    /// for a larger one.
    static func png(fromTIFF tiff: Data, tooLarge: inout Bool) -> Data? {
        guard let picture = NSBitmapImageRep(data: tiff) else { return nil }
        // A photo of tens of megapixels took seconds to encode, only for
        // the PNG to come out over the limit and be dropped. Its size is
        // read from the header first, which costs nothing.
        guard let pixels = pixelCount(width: picture.pixelsWide, height: picture.pixelsHigh) else {
            if picture.pixelsWide > 0 && picture.pixelsHigh > 0 { tooLarge = true }
            return nil
        }
        guard pixels <= maxPicturePixels else {
            Log.info("[clipboard] a \(picture.pixelsWide)x\(picture.pixelsHigh) picture "
                     + "is too large to send to the host")
            tooLarge = true
            return nil
        }
        return picture.representation(using: .png, properties: [:])
            .flatMap { sendable($0, tooLarge: &tooLarge) }
    }

    /// `png` if it is one the host takes: not empty, and within its limit.
    private static func sendable(_ png: Data, tooLarge: inout Bool) -> Data? {
        guard !png.isEmpty else { return nil }
        guard png.count <= AgentConnection.maxClipboardImageBytes else {
            // Said, not skipped in silence: otherwise ⌘V on the PC pastes
            // what was there before, and nothing anywhere says why.
            Log.info("[clipboard] a picture of \(png.count / 1_048_576) MB is over the "
                     + "\(AgentConnection.maxClipboardImageBytes / 1_048_576) MB the host takes; "
                     + "not sending it")
            tooLarge = true
            return nil
        }
        return png
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Makes the PNG of a picture copied as TIFF; replaced in the tests.
    var encodesTIFF: (_ tiff: Data, _ tooLarge: inout Bool) -> Data? = {
        ClipboardBridge.png(fromTIFF: $0, tooLarge: &$1)
    }

    /// A Mac picture copied as TIFF -- what Safari's Copy Image, Preview and
    /// anything that writes an NSImage give -- to the PC, once it is a PNG.
    ///
    /// Encoded off the main thread. Done in `tick`, as the stream took the
    /// keyboard, it held the whole app for a third of a second for a photo
    /// and for seconds for a large one, just as the person clicked in to
    /// paste. The copy counts as dealt with only when the PNG is back: a
    /// bridge stopped meanwhile leaves it for the next one, and a newer copy
    /// made meanwhile is seen at the next tick in its place.
    private func encodeThenPush(_ tiff: Data, changeCount: Int) {
        inFlight = true
        let encode = encodesTIFF
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var tooLarge = false
            let png = encode(tiff, &tooLarge)
            let digest = png.map(Self.digest)
            DispatchQueue.main.async {
                guard let self else { return }
                // Still the copy that was read, still not private, and not
                // one `adopt` has said is not to go.
                guard self.isRunning, self.pasteboard.changeCount == changeCount,
                      self.lastLocalChangeCount != changeCount,
                      !Self.isPrivate(types: self.pasteboard.types) else {
                    return self.settle()
                }
                self.lastLocalChangeCount = changeCount
                // The Mac no longer holds the text that crossed last.
                self.lastSyncedText = nil
                if let png, let digest {
                    if digest != self.lastSyncedImage {
                        return self.pushImage(png, digest: digest, changeCount: changeCount)
                    }
                } else {
                    self.lastSyncedImage = nil
                    if tooLarge, self.toldTooLarge != changeCount {
                        self.toldTooLarge = changeCount
                        self.onPictureTooLarge?()
                    }
                    // For the tick below, if there is one to send.
                    _ = self.sendsAddressInstead(changeCount)
                }
                // Nothing to send: on to asking the host, as the tick would
                // have gone had there been nothing to encode.
                self.inFlight = false
                self.syncAgain = false
                self.tick()
            }
        }
    }

    /// The Mac's picture to the PC.
    private func pushImage(_ png: Data, digest: String, changeCount: Int) {
        lastSyncedImage = digest
        lastSyncedText = nil
        inFlight = true
        sendingChangeCount = changeCount
        Log.info("[clipboard] sending a picture to the host (\(png.count) bytes)")
        host.writeImage(png) { [weak self, starts, name = pasteboard.name] answer in
            let lost = answer == AgentConnection.answerLost
            let sequence = lost ? nil : answer
            DispatchQueue.main.async {
                if sequence != nil { Self.taken(changeCount, from: name) }
                guard let self else { return }
                self.sendingChangeCount = nil
                guard starts == self.starts else { return self.settle() }
                if let sequence {
                    self.untakenChangeCount = nil
                    self.lastRemoteSequence = sequence
                    // A sequence of our own is a baseline already; the next read is a
                    // real answer, and a copy made on the PC since must come over.
                    self.adoptsRemoteBaseline = false
                    self.held = sequence == Self.supersededThere ? nil : .picture(mark: nil)
                    self.heldWasSent = true
                    self.pushedText = nil
                    self.triedTexts = []
                    if sequence == Self.supersededThere {
                        self.lastSyncedImage = nil
                    } else if self.lastSyncedImage == digest {
                        self.pushedPicture = (changeCount, sequence)
                    }
                } else if self.lastSyncedImage == digest {
                    self.lastSyncedImage = nil
                    // It may have got there.
                    if lost {
                        self.pushedPicture = (changeCount, 0)
                        if self.held == .other { self.held = nil }
                    }
                    // Refused twice, by a host from before pictures perhaps.
                    if self.retriedChangeCount != changeCount || !self.sendsAddressInstead(changeCount) {
                        self.sendAgainOnce(changeCount)
                    }
                }
                self.settle()
            }
        }
    }

    /// The PC took a copy, perhaps after its bridge was stopped and gone: it
    /// is not the next one's to send.
    private static func taken(_ changeCount: Int, from name: NSPasteboard.Name) {
        if untakenCopies[name]?.changeCount == changeCount { untakenCopies[name] = nil }
    }

    /// What the host answers for a picture it left off its clipboard, over
    /// something newer copied there: no sequence number of Windows'. What it
    /// next says it has is that, not this bridge's picture coming back.
    private static let supersededThere = 0

    /// Whether a picture the host reports is the one this bridge has just put
    /// there, at the first read answered after it went.
    ///
    /// The host answers a write with its clipboard's number read while it
    /// still holds the clipboard open, and the number moves again as it
    /// closes. So the read after every picture sent was answered in full, the
    /// picture was fetched back, megabytes of it, and because the host had
    /// encoded it again its digest was not the one sent: the Mac's clipboard
    /// was cleared and given that PNG alone, without whatever else the copy
    /// held beside the picture. Text is spared by comparing equal; a picture
    /// can only be told by when it is reported. So: the Mac still holds the
    /// very copy that was sent, and this is the first answer since. A picture
    /// copied on the PC in that quarter of a second is missed, until the next
    /// copy there.
    private func isEchoOfPushedPicture(_ pushed: (changeCount: Int, sequence: Int),
                                       changeCountAsked: Int) -> Bool {
        lastSyncedImage != nil && pushed.changeCount == changeCountAsked
            && pasteboard.changeCount == pushed.changeCount
            && lastLocalChangeCount == pushed.changeCount
    }

    /// A copy the host did not take -- most often another program holding the
    /// PC's clipboard open for longer than the host waits -- goes once more at
    /// the next tick. It was counted as handled when it went, so without this
    /// it never went again, and a paste on the PC got what was there before.
    /// Once: one the host cannot take at all is not sent every second.
    private func sendAgainOnce(_ changeCount: Int) {
        if changeCount != supersededChangeCount { untakenChangeCount = changeCount }
        guard isRunning, pasteboard.changeCount == changeCount,
              lastLocalChangeCount == changeCount, retriedChangeCount != changeCount
        else { return }
        retriedChangeCount = changeCount
        Log.info("[clipboard] the PC did not take the copy; sending it once more")
        // Anything but this count: the next tick sees it as unhandled.
        lastLocalChangeCount = changeCount - 1
        // Not at once: whatever held the PC's clipboard most likely still does.
        // The copy settles again first, as a new one would.
        unsettledCopy = (changeCount, Date())
        looksFirst(changeCount)
    }

    /// The picture of a copy that is one with its address cannot go: too big,
    /// unreadable, or not taken by the PC. The address goes in its place, at
    /// the next tick; true when there is one to send. Not one that is the
    /// picture itself, written out as text.
    private func sendsAddressInstead(_ changeCount: Int) -> Bool {
        guard isRunning, pasteboard.changeCount == changeCount,
              lastLocalChangeCount == changeCount, supersededChangeCount != changeCount,
              addressInstead != changeCount, Self.isPictureWithItsAddress(pasteboard),
              pasteboard.string(forType: .string)?.lowercased().hasPrefix("http") == true
        else { return false }
        addressInstead = changeCount
        lastLocalChangeCount = changeCount - 1
        return true
    }

    /// The PC is back after its connection dropped. A copy made meanwhile was
    /// sent, failed, was sent once more and failed again, all while there was
    /// nobody to take it -- and then never again, so a paste on the PC got what
    /// was there before the drop. It goes now, unless the Mac has copied
    /// something else since or files have gone over it.
    func hostCameBack() {
        guard isRunning, let changeCount = untakenChangeCount,
              pasteboard.changeCount == changeCount else { return }
        // Not taken yet: `untakenChangeCount` stays, for `stop` to say whose
        // copy it is.
        retriedChangeCount = nil
        addressInstead = nil
        // On its way already. Taken, it is not to go twice, and refused, it
        // is sent again as it would have been.
        guard sendingChangeCount != changeCount else { return }
        Log.info("[clipboard] the PC is back; sending it the copy it missed")
        // Seen when it was copied, long settled: only counted as unhandled.
        lastLocalChangeCount = changeCount - 1
        looksFirst(changeCount)
    }

    /// Before the copy the PC did not take goes again: what kept it from being
    /// taken can have been somebody copying there. With nothing known of what
    /// the PC held, there is nothing to look for.
    private func looksFirst(_ changeCount: Int) {
        if lastRemoteSequence != nil, !adoptsRemoteBaseline, untakenChangeCount == changeCount {
            looksBeforeSending = changeCount
        }
    }

    /// The PC's picture to the Mac, unless the Mac copied something since the
    /// poll that named it.
    private func pullImage(sequence: Int, changeCountAsked: Int, onOpening: Bool) {
        fetchingPicture = true
        host.readImage(sequence) { [weak self, starts] png in
            DispatchQueue.main.async {
                guard let self else { return }
                defer {
                    self.fetchingPicture = false
                    self.settle()
                }
                guard starts == self.starts else { return }
                guard let png else {
                    // The PC has it all the same, and no picture of this Mac's.
                    self.lastSyncedImage = nil
                    // Asked again at the next poll, once: most often another
                    // program had the PC's clipboard open. A picture the host
                    // cannot send at all is not asked for every second.
                    if self.lastRemoteSequence == sequence, self.retriedImageSequence != sequence {
                        self.retriedImageSequence = sequence
                        self.lastRemoteSequence = nil
                    }
                    return
                }
                guard self.isRunning else { return }
                if self.lastRemoteSequence == sequence, case .picture = self.held {
                    self.held = .picture(mark: AgentConnection.pictureMark(of: png))
                }
                guard Self.isSafeIncomingPNG(png) else {
                    self.lastSyncedImage = nil
                    Log.info("[clipboard] refused a picture from the host (\(png.count) bytes): "
                             + "not a PNG within the size limit")
                    return
                }
                let digest = Self.digest(png)
                guard digest != self.lastSyncedImage else { return }
                guard self.pasteboard.changeCount == changeCountAsked else {
                    self.lastSyncedImage = nil
                    return
                }
                self.lastSyncedImage = digest
                self.lastSyncedText = nil
                self.pasteboard.clearContents()
                // PNG alone. macOS offers it as TIFF to whatever reads only
                // that, converting in the reader's process. A TIFF made here,
                // on the main thread, was a hundred-odd megabytes for a
                // picture near the host's limit and held the stream as long.
                self.pasteboard.setData(png, forType: .png)
                self.lastLocalChangeCount = self.pasteboard.changeCount
                Self.pulledOnOpening[self.pasteboard.name] = onOpening ? self.lastLocalChangeCount : nil
                Log.info("[clipboard] brought a picture from the host (\(png.count) bytes)")
            }
        }
    }
}
