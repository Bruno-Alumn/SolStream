import AppKit
import AgentChannel
import SolStreamLogging

/// Files sent from the PC with Send to Mac, saved in ~/Downloads/SolStream.
///
/// One at a time, in the order offered: a dozen files sent at once would
/// otherwise interleave their chunks on the one connection the windows also
/// use. Each is written beside its final name and moved there only once every
/// byte has come, so a half-sent file never looks whole; a name already taken
/// gets a number, so nothing on the Mac is ever overwritten.
/// Used on the main queue only, where every answer from `download` arrives;
/// what it does in Downloads is done on `disk`.
final class FileReceiver {
    struct Offer {
        let id: UInt64
        let name: String
        let size: Int64
        /// What has come of it so far, when the connection went in the middle:
        /// it goes on from there.
        var part: URL? = nil
    }

    /// What to tell the person: a file arrived, or why it didn't.
    var onReport: ((String) -> Void)?
    /// How far the file being fetched has come, said each whole percent: a
    /// large file sent from the PC said nothing for minutes, and Send to Mac
    /// looked as if it had not worked. Held until the report replaces it.
    var onProgress: ((String) -> Void)?
    /// A file has been saved, and where.
    var onSaved: ((URL) -> Void)?
    private var lastPercent = -1

    let agent: AgentConnection
    private var queue: [Offer] = []
    /// The file being fetched now, by its saved name.
    private var current: String? {
        didSet { TransferHold.shared.set(current != nil, for: ObjectIdentifier(self)) }
    }
    /// Where it is being written, or is about to be.
    private var currentParts: [URL] = []
    /// The part file being opened for `current`. Nothing of it is asked for
    /// yet, so until it is open the file can still go with the queue.
    private var opening: Opening?
    /// The file whose bytes are coming, and what stops them. Nil once they
    /// have all come: it is only being saved then.
    private var fetching: (offer: Offer, part: URL,
                           stop: AgentConnection.UploadCancellation)?
    /// The receivers before this one, whose last files may still be coming, or
    /// be on their way here. Each lives as long as its download.
    private let before = NSHashTable<FileReceiver>.weakObjects()
    /// Waiting for the connection to come back, with the rest still queued.
    private var paused = false
    /// The next look at whether it is back.
    private var wait: DispatchWorkItem?
    /// Replaced by a new connection's receiver: nothing more is fetched here.
    private var abandoned = false
    /// The receiver that took this one's queue over, for a file that was
    /// still being fetched here when it was replaced.
    private weak var successor: FileReceiver?

    /// How long a dropped connection is waited for before the files queued
    /// over it are given up on: the host keeps an offer for half an hour.
    static let reconnectPatience: TimeInterval = 25 * 60

    /// Part files are swept once a run, by the first receiver: one left by a
    /// download cut short by a crash or a power cut is hidden and can be 8 GB.
    private static var swept = false

    /// Everything done in Downloads, in order, and none of it on the main
    /// queue: a disk that was asleep, or a server's, keeps a file waiting for
    /// seconds, and macOS keeps the first one waiting until the person has
    /// said whether SolStream may use the folder. The streams stood still
    /// meanwhile. One for every receiver: a part one lets go of is opened by
    /// the next.
    static let disk = DispatchQueue(label: "com.solstream.downloads")

    /// One part file being opened on `disk`, which may take as long as the
    /// person takes to answer macOS. It can be called off meanwhile, which
    /// waits for nothing.
    final class Opening: @unchecked Sendable {
        let offer: Offer
        private let lock = NSLock()
        private var calledOff = false
        private var made: URL?

        init(_ offer: Offer) { self.offer = offer }

        var isCalledOff: Bool { lock.withLock { calledOff } }

        /// The file it had made, if it had: with none, there is nothing in
        /// Downloads to see to, and no reason to wait for it.
        @discardableResult
        func callOff() -> URL? {
            lock.withLock {
                calledOff = true
                return made
            }
        }

        /// On `disk`. False when it could not be made, or is not wanted.
        func create(_ url: URL) -> Bool {
            guard !isCalledOff,
                  FileManager.default.createFile(atPath: url.path, contents: nil) else { return false }
            let wanted = lock.withLock { () -> Bool in
                if !calledOff { made = url }
                return !calledOff
            }
            if !wanted { try? FileManager.default.removeItem(at: url) }
            return wanted
        }
    }

    private static func onDisk<T>(_ work: @escaping () -> T, then: @escaping (T) -> Void) {
        disk.async {
            let result = work()
            DispatchQueue.main.async { then(result) }
        }
    }

    init(agent: AgentConnection) {
        self.agent = agent
        if !Self.swept {
            Self.swept = true
            let folder = Self.folder
            Self.disk.async { Self.removeLeftoverParts(in: folder) }
        }
    }

    /// For the tests: a folder in place of the person's Downloads.
    static var folderOverride: URL?

    static var folder: URL {
        folderOverride ?? (TestRun.home
            ?? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("SolStream", isDirectory: true)
    }

    /// Whether a file is being fetched here or waiting to be: something for
    /// the next connection to the same PC to take over.
    var hasFilesToCome: Bool { !abandoned && (current != nil || !queue.isEmpty) }

    func receive(_ offer: Offer) {
        guard !abandoned else { return }
        // In the order offered, for one handed on by the receiver before: the
        // host lets an offer run out once later ones are being fetched.
        queue.insert(offer, at: queue.firstIndex { $0.id > offer.id } ?? queue.endIndex)
        next()
    }

    /// Replaced by `receiver`, a new connection's. To the same PC, the queued
    /// files go with it: the host keeps an offer by number, not by connection,
    /// so any connection to it can fetch them. To another PC they can't be,
    /// so that is said once, and the old host is told to let go if it can
    /// still hear. The file being fetched here ends on its own, and if its
    /// connection went it is handed on too.
    func replaced(by receiver: FileReceiver) {
        guard !abandoned else { return }
        abandoned = true
        // One still being fetched by a receiver before this one goes on to the
        // new one too, not to this: nothing is fetched here any more, and the
        // file was lost without a word.
        for earlier in before.allObjects + [self] {
            receiver.before.add(earlier)
            earlier.successor = TokenStore.isSamePC(receiver.agent.hostName, earlier.agent.hostName)
                ? receiver : nil
        }
        before.removeAllObjects()
        var waiting = queue
        queue.removeAll()
        // One still being opened is as good as queued.
        if let opening {
            waiting.insert(opening.offer, at: 0)
            if let made = stopOpening() { Self.remove(made) }
        }
        if successor != nil {
            for offer in waiting { receiver.receive(offer) }
            return
        }
        for offer in waiting {
            agent.cancelDownload(id: offer.id)
            Self.removePart(of: offer)
        }
        let lost = waiting.map { Self.safeName($0.name) }
        guard !lost.isEmpty else { return }
        onReport?(lost.count == 1
            ? "\(lost[0]) didn't arrive: SolStream connected to another PC. Send it again from "
              + "the first one."
            : "\(lost.count) files didn't arrive: SolStream connected to another PC. Send them "
              + "again from the first one.")
    }

    /// Whether anything is still to come that `stop` would stop.
    var canStop: Bool {
        fetching != nil || opening != nil || !queue.isEmpty
            || before.allObjects.contains { $0.canStop }
    }

    /// Stop the file coming from the PC and those waiting after it: nothing of
    /// them is kept, and the PC lets go of them. Files already saved stay. At
    /// once, not when the PC next answers, which it may be slow to do.
    func stop() {
        let stopped = letGoOfAll().sorted { $0.id < $1.id }
        guard !stopped.isEmpty else { return }
        onReport?(Self.stoppedText(stopped.map { Self.safeName($0.name) }))
    }

    private func letGoOfAll() -> [Offer] {
        var stopped = before.allObjects.flatMap { $0.letGoOfAll() }
        if let fetching {
            // The download lets go of the offer itself, once what it last
            // asked for has come: that goes to a file nobody sees any more.
            fetching.stop.cancel()
            self.fetching = nil
            current = nil
            currentParts = []
            Self.remove(fetching.part)
            stopped.append(fetching.offer)
        }
        var waiting = queue
        queue.removeAll()
        if let opening {
            waiting.insert(opening.offer, at: 0)
            if let made = stopOpening() { Self.remove(made) }
        }
        // Nothing waits for the connection any more. Left to run, the wait
        // held up the next file, or gave up on it with these ones' patience.
        wait?.cancel()
        wait = nil
        paused = false
        for offer in waiting {
            agent.cancelDownload(id: offer.id)
            Self.removePart(of: offer)
        }
        return stopped + waiting
    }

    /// SolStream is quitting: no part of a file that will not be finished stays
    /// in Downloads, hidden and as large as what had come of it. Here and now:
    /// there is no later.
    func removeParts() {
        abandoned = true
        let parts = currentParts + [stopOpening()].compactMap { $0 }
        for part in queue.compactMap(\.part) + parts + Self.going {
            try? FileManager.default.removeItem(at: part)
        }
        before.allObjects.forEach { $0.removeParts() }
    }

    /// The file being opened is not this receiver's to fetch any more: see
    /// `next`, which tidies up after one that was opened all the same. The
    /// part file made for it, if there is one yet.
    private func stopOpening() -> URL? {
        guard let opening else { return nil }
        self.opening = nil
        current = nil
        currentParts = []
        return opening.callOff()
    }

    private func next() {
        guard !abandoned, !paused, current == nil, !queue.isEmpty else { return }
        let offer = queue.removeFirst()
        let name = Self.safeName(offer.name)
        current = name
        let folder = Self.folder
        let new = folder.appendingPathComponent(".\(UUID().uuidString)\(Self.partSuffix)")
        currentParts = [offer.part].compactMap { $0 }
        let opening = Opening(offer)
        self.opening = opening
        Self.onDisk({ Self.open(opening, named: name, orNew: new, in: folder) }) { opened in
            guard self.opening === opening else {
                // Handed on, or SolStream is quitting. The part the offer came
                // with went with it.
                if case .success(let file) = opened {
                    Self.disk.async {
                        try? file.handle.close()
                        if file.url == new { try? FileManager.default.removeItem(at: new) }
                    }
                }
                return
            }
            self.opening = nil
            switch opened {
            case .success(let file):
                self.fetch(offer, named: name, into: file, in: folder)
            case .failure(let refusal):
                // Lets go of the offer: otherwise it holds one of the host's
                // sixteen slots for half an hour, and the next Send to Mac is
                // told to wait for files that are not on their way.
                self.agent.cancelDownload(id: offer.id)
                Self.removePart(of: offer)
                self.done(refusal.report)
            }
        }
    }

    /// A part file open for the rest of its file, which starts at `start`.
    private struct OpenPart {
        let url: URL
        let handle: FileHandle
        let start: Int64
    }

    /// Why there is no part file to write to, for the person.
    private struct Refusal: Error { let report: String }

    /// On `disk`: the part file the offer is written to, `new` when it has
    /// none to go on in.
    private static func open(_ opening: Opening, named name: String, orNew new: URL,
                             in folder: URL) -> Result<OpenPart, Refusal> {
        let offer = opening.offer
        func refuse(_ report: String) -> Result<OpenPart, Refusal> {
            .failure(Refusal(report: report))
        }
        // Called off while it waited its turn: Downloads is left alone, and
        // nobody hears of it.
        guard !opening.isCalledOff else { return refuse("") }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return refuse("Couldn't save \(name): the Downloads folder can't be written to.")
        }
        let room = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                        .volumeAvailableCapacityKey])
        if let free = free(purging: room?.volumeAvailableCapacityForImportantUsage,
                           plain: room?.volumeAvailableCapacity),
           !hasRoom(for: offer.size - bytes(in: offer.part), free: free) {
            return refuse("Couldn't save \(name): there isn't enough room on this Mac. Free up "
                          + "some space and send it again.")
        }
        let partial = partToGoOn(with: offer) ?? new
        guard FileManager.default.fileExists(atPath: partial.path)
                || opening.create(partial) else {
            return refuse("Couldn't save \(name) in Downloads › SolStream.")
        }
        guard let handle = try? FileHandle(forWritingTo: partial),
              let start = try? handle.seekToEnd() else {
            // The one just made is nobody's: here, as the offer may be handed
            // on before the main queue hears of this.
            if partial == new { try? FileManager.default.removeItem(at: new) }
            return refuse("Couldn't save \(name) in Downloads › SolStream.")
        }
        return .success(OpenPart(url: partial, handle: handle, start: Int64(start)))
    }

    private func fetch(_ offer: Offer, named name: String, into file: OpenPart, in folder: URL) {
        let partial = file.url, handle = file.handle, start = file.start
        Log.info("[files] receiving \(offer.size) bytes from the PC"
                 + (start > 0 ? ", going on at \(start)" : ""))
        currentParts = [partial]
        let stop = AgentConnection.UploadCancellation()
        fetching = (offer, partial, stop)
        lastPercent = Self.percent(received: start, of: offer.size)
        if offer.size == 0 { lastPercent = 0 }
        onProgress?(Self.receivingText(name: name, percent: lastPercent, queued: queue.count))
        // Held strongly until the download ends, replaced or not: the part file
        // is this closure's to move or delete either way.
        agent.download(id: offer.id, size: offer.size, from: start, into: handle,
                       cancellation: stop, progress: { received in
            // Told on the connection's queue; said on the main one, once a percent.
            DispatchQueue.main.async {
                // Still this receiver's, replaced or not, until it ends.
                guard self.current == name, !stop.isCancelled else { return }
                // All of it is here: only to be saved now.
                if received >= offer.size { self.fetching = nil }
                let percent = Self.percent(received: received, of: offer.size)
                guard percent != self.lastPercent else { return }
                self.lastPercent = percent
                self.onProgress?(Self.receivingText(name: name, percent: percent,
                                                    queued: self.queue.count))
            }
        }) { outcome in
            // However it ended: it has been said, and its part is gone.
            guard !stop.isCancelled else {
                Self.disk.async { try? handle.close() }
                return
            }
            self.fetching = nil
            // The part file is done with, for good.
            func giveUp(_ report: String) {
                Self.onDisk({
                    try? handle.close()
                    try? FileManager.default.removeItem(at: partial)
                }) { self.done(report) }
            }
            switch outcome {
            case .done:
                break
            case .stopped:
                return  // Only ever cancelled by `stop`; see above.
            case .lost:
                Self.disk.async { try? handle.close() }
                // From here on once there is a connection: the host still has
                // the offer. From the start each time, a large file over a
                // link that drops never came to its end.
                var rest = offer
                rest.part = partial
                self.current = nil
                self.currentParts = []
                if self.abandoned {
                    if let successor = self.successor {
                        successor.receive(rest)
                    } else {
                        Self.removePart(of: rest)
                        self.onReport?("\(name) didn't arrive: the connection to the PC was "
                                       + "lost. Send it again.")
                    }
                    return
                }
                self.queue.insert(rest, at: 0)
                // Not a percent left standing over a connection that went.
                self.onProgress?(Self.waitingText(name: name))
                return self.waitForConnection(since: Date())
            case .refused(let why):
                return giveUp(why.map { "\(name) didn't arrive. \($0)" }
                    ?? "\(name) didn't arrive from the PC. Send it again.")
            case .unwritable:
                return giveUp("Couldn't save \(name) in Downloads › SolStream. Check there's "
                              + "room on this Mac, then send it again.")
            }
            Self.onDisk({ () -> URL? in
                try? handle.close()
                // Before it has its name: SolStream may quit in between.
                Self.markDownloaded(partial)
                guard let saved = Self.move(partial, toName: name, in: folder) else {
                    try? FileManager.default.removeItem(at: partial)
                    return nil
                }
                return saved
            }) { saved in
                guard let saved else {
                    return self.done("Couldn't save \(name) in Downloads › SolStream.")
                }
                // The Downloads stack in the Dock bounces, as for any download.
                if TestRun.mayUseTheMac {
                    DistributedNotificationCenter.default().post(
                        name: Notification.Name("com.apple.DownloadFileFinished"),
                        object: saved.path)
                }
                Log.info("[files] saved a file from the PC")
                self.onSaved?(saved)
                self.done("\(saved.lastPathComponent) arrived from the PC. It's in "
                          + "Downloads › SolStream.")
            }
        }
    }

    /// The connection dropped: nothing is fetched until it is back, rather
    /// than every queued file failing at once over a connection that isn't
    /// there, each with a message of its own. Given up on together, in one
    /// message, if it doesn't come back while the host still has them.
    private func waitForConnection(since: Date) {
        paused = true
        guard !abandoned else { return }
        if agent.isSessionUp {
            paused = false
            return next()
        }
        if Date().timeIntervalSince(since) > Self.reconnectPatience {
            paused = false
            let lost = queue.map { Self.safeName($0.name) }
            queue.forEach(Self.removePart)
            queue.removeAll()
            guard !lost.isEmpty else { return }
            onReport?(lost.count == 1
                ? "\(lost[0]) didn't arrive: the connection to the PC was lost. Send it again."
                : "\(lost.count) files didn't arrive: the connection to the PC was lost. Send "
                  + "them again.")
            return
        }
        let look = DispatchWorkItem { [weak self] in self?.waitForConnection(since: since) }
        wait = look
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: look)
    }

    /// Part files on their way out: main thread only. Quitting does not leave
    /// them to a disk that has not got to them yet.
    private static var going: Set<URL> = []

    private static func remove(_ part: URL) {
        going.insert(part)
        onDisk({ try? FileManager.default.removeItem(at: part) }) { _ in going.remove(part) }
    }

    private static func removePart(of offer: Offer) {
        if let part = offer.part { remove(part) }
    }

    private static func bytes(in part: URL?) -> Int64 {
        guard let part, let size = try? FileManager.default
            .attributesOfItem(atPath: part.path)[.size] as? NSNumber else { return 0 }
        return size.int64Value
    }

    /// A host up to 2.9.0 numbers its offers from 1 each time it starts, so
    /// after a restart a number may be another file's; later ones never give
    /// a number twice, and start far above this.
    private static let firstLastingNumber: UInt64 = 1 << 32

    /// The part file `offer` goes on in: nil when there is none, or it is not
    /// a beginning of it -- another copy of SolStream sweeps old ones away.
    private static func partToGoOn(with offer: Offer) -> URL? {
        guard let part = offer.part else { return nil }
        let come = bytes(in: part)
        if come > 0, come < offer.size, offer.id >= firstLastingNumber { return part }
        try? FileManager.default.removeItem(at: part)
        return nil
    }

    private func done(_ report: String) {
        current = nil
        currentParts = []
        onReport?(report)
        next()
    }

    /// The progress line for a file coming from the PC.
    static func receivingText(name: String, percent: Int, queued: Int) -> String {
        "Receiving \(AppWindow.shortName(name)) from the PC… \(min(max(percent, 0), 100))%"
            + (queued == 0 ? "" : " · \(queued) more to come")
    }

    /// What is said of files stopped here.
    static func stoppedText(_ names: [String]) -> String {
        names.count == 1
            ? "Stopped receiving \(AppWindow.shortName(names[0])). To get it after all, send it "
              + "again from the PC."
            : "Stopped receiving \(names.count) files. To get them after all, send them again "
              + "from the PC."
    }

    /// What the progress line says while the connection is away.
    static func waitingText(name: String) -> String {
        "The connection to the PC dropped. \(AppWindow.shortName(name)) goes on once it's back."
    }

    /// How far `received` bytes are into a file of `size`, in whole percent;
    /// an empty file is all there at once.
    static func percent(received: Int64, of size: Int64) -> Int {
        guard size > 0 else { return 100 }
        return Int(min(max(received, 0), size) * 100 / size)
    }

    static let partSuffix = ".solstream-part"

    /// Delete the hidden part files in `folder` that nothing is writing: one
    /// written to in the last ten minutes may be another copy of SolStream's
    /// download in progress -- one is written to at least once a minute.
    static func removeLeftoverParts(in folder: URL, now: Date = Date()) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            return
        }
        for name in names where name.hasPrefix(".") && name.hasSuffix(partSuffix) {
            let url = folder.appendingPathComponent(name)
            if let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate, now.timeIntervalSince(modified) < 10 * 60 {
                continue
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Move `partial` to `name` in `folder`, numbered if taken -- and numbered
    /// again if another download took that name between the check and the
    /// move. Nil when it couldn't be moved at all.
    static func move(_ partial: URL, toName name: String, in folder: URL) -> URL? {
        for _ in 0..<5 {
            let destination = uniqueURL(for: name, in: folder) {
                FileManager.default.fileExists(atPath: $0.path)
            }
            do {
                try FileManager.default.moveItem(at: partial, to: destination)
                return destination
            } catch CocoaError.fileWriteFileExists {
                continue
            } catch {
                Log.error("[files] could not move a file from the PC into place: \(error)")
                return nil
            }
        }
        Log.error("[files] could not move a file from the PC into place: every name was taken")
        return nil
    }

    /// Quarantined as a download, as a browser marks one: Gatekeeper checks it
    /// before it runs, which a script or an app from the PC must not skip --
    /// all it takes to offer one is a program running on the PC.
    static func markDownloaded(_ url: URL) {
        // The mark alone. Set as below, macOS also enters the file in this
        // account's record of downloads, and keeps it there.
        guard TestRun.mayUseTheMac else {
            let mark = "0081;0;SolStream;"
            setxattr(url.path, "com.apple.quarantine", mark, mark.utf8.count, 0, 0)
            return
        }
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "SolStream",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
        var marked = url
        do {
            try marked.setResourceValues(values)
        } catch {
            Log.error("[files] could not mark a file from the PC as downloaded: \(error)")
        }
    }

    /// The bytes free on the volume files go to: with what macOS would clear
    /// away for them, or as they are where it keeps no such count. It answers
    /// 0 then, for any volume but the one it starts from, and every file sent
    /// to a Downloads on another disk was refused for lack of room.
    static func free(purging: Int64?, plain: Int?) -> Int64? {
        if let purging, purging > 0 { return purging }
        return plain.map(Int64.init) ?? purging
    }

    /// Room for `size` bytes with 1 GB left over.
    static func hasRoom(for size: Int64, free: Int64) -> Bool {
        free - size >= 1 << 30
    }

    /// The name a file from the PC is saved under: its last component only,
    /// with nothing that is a path or hides it -- no slashes or colons, no
    /// control characters, no leading dot -- and never empty.
    static func safeName(_ name: String) -> String {
        // By scalars, as the file system reads it: a slash with a combining
        // mark after it is another character, and was left in the name.
        let last = name.unicodeScalars.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last
            .map { String($0) } ?? ""
        var cleaned = String(last.unicodeScalars.map { scalar -> Character in
            if scalar == ":" || CharacterSet.controlCharacters.contains(scalar)
                || scalar.properties.generalCategory == .format {
                return "_"
            }
            return Character(scalar)
        })
        // Dots and spaces from the front together: stripped one after the
        // other, a space before a dot shielded it, and " .env" was saved
        // hidden as ".env" -- or ". ." as ".", the folder itself.
        cleaned = withoutLeadingDots(cleaned).trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty { cleaned = "File from PC" }
        if units(cleaned) > maxNameUnits {
            // APFS counts a name in UTF-16 units of its decomposed form, at
            // most 255: 251 kanji fit, 128 emoji don't, and 100 Ǖ -- 200
            // bytes -- don't either. Cut to leave room for " 9999".
            let ext = prefix((cleaned as NSString).pathExtension, units: 20)
                .trimmingCharacters(in: .whitespaces)
            let room = ext.isEmpty ? maxNameUnits : maxNameUnits - units(ext) - 1
            var stem = prefix((cleaned as NSString).deletingPathExtension, units: room)
            stem = withoutLeadingDots(stem)
            if stem.isEmpty { stem = "File from PC" }
            cleaned = ext.isEmpty ? stem : "\(stem).\(ext)"
        }
        return cleaned
    }

    /// `text` from its first scalar that is neither a dot nor a space of any
    /// kind: what is left cannot be hidden by how it starts.
    static func withoutLeadingDots(_ text: String) -> String {
        var scalars = Substring(text).unicodeScalars
        while let first = scalars.first, first == "." || CharacterSet.whitespaces.contains(first) {
            scalars.removeFirst()
        }
        return String(scalars)
    }

    /// Room in a name for what `uniqueURL` may add, " 9999", under 255.
    static let maxNameUnits = 240

    /// The length APFS holds a name to: UTF-16 units, decomposed.
    static func units(_ text: String) -> Int {
        text.decomposedStringWithCanonicalMapping.utf16.count
    }

    /// The longest start of `text` that is at most `units` long as APFS
    /// counts, cut between characters.
    static func prefix(_ text: String, units limit: Int) -> String {
        var result = ""
        var used = 0
        for character in text {
            let size = units(String(character))
            if used + size > limit { break }
            result.append(character)
            used += size
        }
        return result
    }

    /// `name` in `folder`, or "name 2.ext", "name 3.ext"… when it is taken.
    static func uniqueURL(for name: String, in folder: URL,
                                      exists: (URL) -> Bool) -> URL {
        let first = folder.appendingPathComponent(name)
        guard exists(first) else { return first }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        for number in 2...9999 {
            let candidate = folder.appendingPathComponent(
                ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)")
            if !exists(candidate) { return candidate }
        }
        let tag = UUID().uuidString
        let limit = 255 - tag.utf16.count - 1
        let tail: String
        if units(name) <= limit {
            tail = name
        } else {
            let shortExt = prefix(ext, units: 20).trimmingCharacters(in: .whitespaces)
            let room = shortExt.isEmpty ? limit : limit - units(shortExt) - 1
            let cut = prefix(stem, units: room)
            tail = shortExt.isEmpty ? cut : (cut.isEmpty ? shortExt : "\(cut).\(shortExt)")
        }
        return folder.appendingPathComponent(tail.isEmpty ? tag : "\(tag)-\(tail)")
    }
}
