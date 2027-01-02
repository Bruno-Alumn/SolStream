import AppKit
import XCTest
@testable import AgentChannel
@testable import SolStreamClient
@testable import VideoDecoder

/// What a drop on a stream window takes, and what is said when it is over.
final class DroppedFilesTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DroppedFilesTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    func testAllAcrossIsSaidShortly() {
        XCTAssertEqual(AppWindow.sentText(received: 1, onClipboard: true),
                       "1 file copied to the PC. Press ⌘V to paste.")
        XCTAssertEqual(AppWindow.sentText(received: 3, onClipboard: false, leftOut: 2),
                       "3 files saved in Downloads\\SolStream on the PC. 2 items were left out: "
                       + "only files can be sent, not folders.")
    }

    /// One that failed is named with why, beside those that did cross.
    func testAFailureIsNamedBesideWhatCrossed() {
        XCTAssertEqual(AppWindow.sentText(received: 18, onClipboard: true,
                                          failed: [("film.mov", "It's too big.")]),
                       "18 files copied to the PC. Press ⌘V to paste. "
                       + "Couldn't send film.mov to the PC. It's too big.")
        XCTAssertEqual(AppWindow.sentText(received: 0, onClipboard: false,
                                          failed: [("a", nil), ("b", "Other.")], leftOut: 1),
                       "Couldn't send 2 files, the first a. Check that the PC has room and "
                       + "SolStream there is up to date. One item was left out too: only files "
                       + "can be sent, not folders.")
    }

    /// With the connection gone, what was never tried is counted.
    func testWhatWasNeverTriedIsSaid() {
        let text = AppWindow.sentText(received: 2, onClipboard: false,
                                      failed: [("c.txt", "The connection dropped.")], unsent: 5)
        XCTAssertEqual(text, "2 files saved in Downloads\\SolStream on the PC. Couldn't send c.txt "
                       + "to the PC. The connection dropped. The 5 files after it weren't sent either.")
    }

    private func outcome(_ ends: [AppWindow.Sent], stopAfter: Int = .max)
        -> (outcome: AppWindow.SendOutcome?, tried: [Int]) {
        var tried: [Int] = [], result: AppWindow.SendOutcome?
        AppWindow.sendEach(ends.count, isStopped: { tried.count >= stopAfter }, send: { index, then in
            tried.append(index)
            then(ends[index])
        }, done: { XCTAssertNil(result, "told twice"); result = $0 })
        return (result, tried)
    }

    /// The second of four used to end the drop, with the last two never tried
    /// and the first not there to paste.
    func testTheRestGoAfterOneThatFailed() {
        let (end, tried) = outcome([.across("a"), .failed("Too big."), .across("c"), .failed(nil)])
        XCTAssertEqual(tried, [0, 1, 2, 3])
        XCTAssertEqual(end?.received, ["a", "c"])
        XCTAssertEqual(end?.failed.map(\.index), [1, 3])
        XCTAssertEqual(end?.failed.first?.reason, "Too big.")
        XCTAssertEqual(end?.canBePasted, true)
        XCTAssertEqual(outcome([.failed(nil)]).outcome?.canBePasted, false)
    }

    /// Sent again while each try gets further, and a few times when none does.
    func testAFileIsNotSentAgainForEver() {
        var losses = AppWindow.Losses()
        for crossed in 1...20 { XCTAssertTrue(losses.mayGoAgain(after: Int64(crossed))) }
        for _ in 1...4 { XCTAssertTrue(losses.mayGoAgain(after: 20)) }
        XCTAssertFalse(losses.mayGoAgain(after: 20))
    }

    func testALostConnectionEndsTheDrop() {
        for reason in [AgentConnection.connectionLostMidUpload, AgentConnection.pcStoppedAnswering] {
            let (end, tried) = outcome([.across("a"), .failed(reason), .across("c"), .across("d")])
            XCTAssertEqual(tried, [0, 1])
            XCTAssertEqual(end?.unsent, 2)
            XCTAssertEqual(end?.canBePasted, false)
        }
    }

    /// Stopped mid-file, between two, or as the last was across.
    func testAStopEndsTheDropAndLeavesTheClipboard() {
        let mid = outcome([.across("a"), .stopped, .across("c")])
        XCTAssertEqual(mid.tried, [0, 1])
        for end in [mid.outcome, outcome([.across("a"), .across("b")], stopAfter: 1).outcome,
                    outcome([.across("a"), .across("b")], stopAfter: 2).outcome] {
            XCTAssertEqual(end?.stopped, true)
            XCTAssertEqual(end?.canBePasted, false)
        }
    }

    func testOnlyAFileKeptElsewhereIsDownloadedFirst() throws {
        let file = folder.appendingPathComponent("here.txt")
        try Data("here".utf8).write(to: file)
        XCTAssertFalse(AppWindow.isElsewhere(file))
        XCTAssertFalse(AppWindow.isElsewhere(folder.appendingPathComponent("none")))
    }

    /// Dropped from a disk that takes its time, or a server that has gone: the
    /// window goes on, says what it waits for, and can stop it, or close. What
    /// the disk says after that is nobody's.
    func testADiskThatWaitsHoldsUpOnlyTheDrop() throws {
        let file = folder.appendingPathComponent("a.txt")
        try Data("one".utf8).write(to: file)
        let look = AppWindow.lookAtFile
        defer { AppWindow.lookAtFile = look }
        func wait(until ready: () -> Bool) {
            let end = Date().addingTimeInterval(10)
            while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        }
        for closes in [false, true] {
            let disk = DispatchSemaphore(value: 0), looked = expectation(description: "looked")
            defer { disk.signal() }
            AppWindow.lookAtFile = {
                XCTAssertFalse(Thread.isMainThread)
                _ = disk.wait(timeout: .now() + 20)
                defer { looked.fulfill() }
                return look($0)
            }
            let window = AppWindow.unshown()
            XCTAssertTrue(window.filesDropped([file]))
            XCTAssertTrue(AppWindow.isSendingFiles)
            wait { window.shownNote == AppWindow.fetchingText(1) }
            XCTAssertEqual(window.shownNote, AppWindow.fetchingText(1))
            XCTAssertFalse(window.filesDropped([file]), "two at once")
            if closes {
                window.windowWillClose(Notification(name: NSWindow.willCloseNotification))
            } else {
                window.stopSendingFiles()
            }
            wait { !AppWindow.isSendingFiles }
            XCTAssertFalse(AppWindow.isSendingFiles, "every later drop is refused")
            XCTAssertFalse(TransferHold.shared.isHeld)
            if !closes { XCTAssertEqual(window.shownNote, AppWindow.stoppedText(received: 0)) }
            disk.signal()
            self.wait(for: [looked], timeout: 10)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            XCTAssertFalse(AppWindow.isSendingFiles, "sent all the same")
        }
    }

    /// Nothing but a folder: said, and the next drop is taken.
    func testAFolderAloneIsNotSent() {
        let window = AppWindow.unshown()
        XCTAssertTrue(window.filesDropped([folder]))
        let end = Date().addingTimeInterval(10)
        while AppWindow.isSendingFiles, Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertFalse(AppWindow.isSendingFiles)
        XCTAssertEqual(window.shownNote, AppWindow.onlyFilesText)
        XCTAssertFalse(window.isSendingHere)
    }

    /// A link to a file goes under its own name, and a folder is left out.
    func testWhatIsDroppedIsLookedThrough() throws {
        let file = folder.appendingPathComponent("log-2026.txt")
        try Data("four".utf8).write(to: file)
        let link = folder.appendingPathComponent("latest.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let gone = folder.appendingPathComponent("gone.txt")
        let done = expectation(description: "looked")
        AppWindow.look(at: [link, folder, gone, file], isStopped: { false }, slow: {}) { files in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(files?.map(\.name), ["latest.txt", "log-2026.txt"])
            XCTAssertEqual(files?.map(\.url.lastPathComponent), ["log-2026.txt", "log-2026.txt"])
            XCTAssertEqual(files?.map(\.size), [4, 4])
            XCTAssertEqual(files?.contains { $0.isElsewhere }, false)
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
    }

    /// A valid Finder Alias resolves to its target file under the alias's name;
    /// a broken Finder Alias (or an alias to a folder) is refused rather than
    /// uploading the raw macOS bookmark blob.
    func testFinderAliasResolvesTargetAndBrokenOrDirectoryAliasIsRejected() throws {
        let target = folder.appendingPathComponent("report-target.txt")
        try Data("hello".utf8).write(to: target)
        let alias = folder.appendingPathComponent("Report.txt")
        let bookmark = try target.bookmarkData(options: .suitableForBookmarkFile,
                                               includingResourceValuesForKeys: nil,
                                               relativeTo: nil)
        try URL.writeBookmarkData(bookmark, to: alias)

        let valid = try XCTUnwrap(AppWindow.DroppedFile(alias))
        XCTAssertEqual(valid.name, "Report.txt")
        XCTAssertEqual(valid.url.resolvingSymlinksInPath().path, target.resolvingSymlinksInPath().path)
        XCTAssertEqual(valid.size, 5)

        // Delete target: the alias file itself is still an APFS regular file
        // with kIsAlias set, and must now be rejected.
        try FileManager.default.removeItem(at: target)
        XCTAssertNil(AppWindow.resolvingAlias(alias))
        XCTAssertNil(AppWindow.DroppedFile(alias))
        let looked = expectation(description: "looked at broken alias")
        AppWindow.look(at: [alias], isStopped: { false }, slow: {}) { files in
            XCTAssertEqual(files?.count, 0)
            looked.fulfill()
        }
        wait(for: [looked], timeout: 10)

        // An alias to a directory is rejected whether the directory exists or not.
        let sub = folder.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let dirAlias = folder.appendingPathComponent("Subdir Alias")
        let dirBookmark = try sub.bookmarkData(options: .suitableForBookmarkFile,
                                               includingResourceValuesForKeys: nil,
                                               relativeTo: nil)
        try URL.writeBookmarkData(dirBookmark, to: dirAlias)
        XCTAssertNil(AppWindow.DroppedFile(dirAlias))
        try FileManager.default.removeItem(at: sub)
        XCTAssertNil(AppWindow.DroppedFile(dirAlias))
    }

    // MARK: - Files promised

    /// Writes "attachment" for each promise, or fails, as an app dragged from.
    private final class Source: NSObject, NSFilePromiseProviderDelegate {
        var fails = false
        var written: [URL] = []
        func filePromiseProvider(_ provider: NSFilePromiseProvider,
                                 fileNameForType type: String) -> String {
            provider.userInfo as? String ?? "file"
        }
        func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                 completionHandler: @escaping (Error?) -> Void) {
            guard !fails else { return completionHandler(CocoaError(.fileWriteUnknown)) }
            written.append(url)
            do {
                try Data("attachment".utf8).write(to: url)
                completionHandler(nil)
            } catch { completionHandler(error) }
        }
    }

    private func pasteboard(promising names: [String], from source: Source) -> NSPasteboard {
        let pasteboard = NSPasteboard(name: .init("DroppedFilesTests-\(UUID().uuidString)"))
        pasteboard.clearContents()
        pasteboard.writeObjects(names.map {
            let provider = NSFilePromiseProvider(fileType: "public.plain-text", delegate: source)
            provider.userInfo = $0
            return provider
        })
        return pasteboard
    }

    /// An attachment dragged from Mail is offered as a promise and no file:
    /// the drag used to spring back.
    func testADragOfPromisedFilesIsTaken() {
        let source = Source()
        let board = pasteboard(promising: ["a.txt", "b.txt"], from: source)
        defer { board.releaseGlobally() }
        let drag = Drag(board)
        let view = MetalView(frame: .zero)
        XCTAssertEqual(view.draggingEntered(drag), [], "nobody to take it")
        var taken = 0
        view.onDropFiles = { _ in XCTFail("there is no file yet"); return false }
        view.onDropPromises = { taken = $0.count; return true }
        XCTAssertTrue(view.registeredDraggedTypes.contains(.fileURL))
        XCTAssertTrue(NSFilePromiseReceiver.readableDraggedTypes.allSatisfy {
            view.registeredDraggedTypes.contains(.init(rawValue: $0))
        })
        XCTAssertEqual(view.draggingEntered(drag), .copy)
        XCTAssertTrue(view.performDragOperation(drag))
        XCTAssertEqual(taken, 2)
    }

    /// A drag with the files themselves sends those, promises or not.
    func testFilesThatExistGoBeforePromises() throws {
        let file = folder.appendingPathComponent("real.txt")
        try Data("real".utf8).write(to: file)
        let board = NSPasteboard(name: .init("DroppedFilesTests-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let source = Source()
        board.clearContents()
        board.writeObjects([file as NSURL,
                            NSFilePromiseProvider(fileType: "public.plain-text", delegate: source)])
        let view = MetalView(frame: .zero)
        var files: [URL] = []
        view.onDropFiles = { files = $0; return true }
        view.onDropPromises = { _ in XCTFail("the file is there"); return false }
        XCTAssertTrue(view.performDragOperation(Drag(board)))
        XCTAssertEqual(files.map(\.lastPathComponent), ["real.txt"])
    }

    /// Stopped while the app they come from has not answered: over at once.
    func testStoppingEndsTheWaitForPromises() throws {
        var stop = false
        // Nothing promised by anybody, so nothing ever answers.
        let coming = try XCTUnwrap(PromisedFiles([SilentPromise()], isStopped: { stop }))
        defer { coming.remove() }
        let done = expectation(description: "over")
        coming.receive { files, _ in
            XCTAssertEqual(files, [])
            done.fulfill()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        stop = true
        wait(for: [done], timeout: 2)
    }

    /// All answers in, with one that failed counted and the folder gone after.
    func testPromisedFilesAreGatheredAndDeletedAfter() throws {
        let good = WritingPromise(name: "a.txt"), bad = WritingPromise(name: nil)
        let coming = try XCTUnwrap(PromisedFiles([good, bad], isStopped: { false }))
        let done = expectation(description: "over")
        var got: [URL] = []
        coming.receive { files, missing in
            got = files
            XCTAssertEqual(missing, 1)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(got.map(\.lastPathComponent), ["a.txt"])
        XCTAssertEqual(try got.first.map { try Data(contentsOf: $0) }, Data("attachment".utf8))
        coming.remove()
        XCTAssertFalse(got.contains { FileManager.default.fileExists(atPath: $0.path) })
    }

    /// A Pages document can be a folder, which only shows once it has come:
    /// "Getting the file…" stayed over the picture for good after that.
    func testAPromiseThatTurnsOutAFolderLeavesNoNoteBehind() throws {
        let window = AppWindow.unshown()
        let promise = WritingPromise(name: "Letter.pages", isFolder: true)
        XCTAssertTrue(window.filesPromised([promise]))
        XCTAssertEqual(window.shownNote, AppWindow.fetchingText(1))
        func wait(_ seconds: Double, until ready: () -> Bool) {
            let end = Date().addingTimeInterval(seconds)
            while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        }
        wait(5) { window.shownNote == AppWindow.onlyFilesText }
        XCTAssertTrue(window.shownNote == AppWindow.onlyFilesText, window.shownNote ?? "none")
        wait(9) { window.shownNote == nil }
        XCTAssertNil(window.shownNote)
        XCTAssertFalse(AppWindow.isSendingFiles)
        let folder = try XCTUnwrap(promise.destination)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    /// Quitting before the app they come from has written them.
    func testQuittingDeletesWhatWasPromised() throws {
        let promise = WritingPromise(name: "film.mov")
        let coming = try XCTUnwrap(PromisedFiles([promise], isStopped: { false }))
        let done = expectation(description: "written")
        coming.receive { _, _ in done.fulfill() }
        wait(for: [done], timeout: 5)
        let folder = try XCTUnwrap(promise.destination)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        PromisedFiles.removeAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    // MARK: - A second window with no room

    func testAWindowWithNoRoomIsSaid() {
        XCTAssertEqual(AppDelegate.notShown(.noRoom, title: "RE: Lunch", fullScreen: false),
                       "“RE: Lunch” opened on the PC, but there's no room to show it. Make this "
                       + "window smaller, then choose PC › Add App…")
        XCTAssertEqual(AppDelegate.notShown(.noRoom, title: " ", fullScreen: true),
                       "Another window opened on the PC, but there's no room to show it. Leave full "
                       + "screen, make this window smaller, then choose PC › Add App…")
        XCTAssertTrue(AppDelegate.notShown(.full, title: "A", fullScreen: false)?
            .contains("Close one") == true)
        XCTAssertNil(AppDelegate.notShown(.alreadyStreamed, title: "A", fullScreen: false))
        XCTAssertNil(AppDelegate.notShown(.add(.zero), title: "A", fullScreen: false))
    }
}

/// Never answers, as an app that hangs.
private final class SilentPromise: NSFilePromiseReceiver {
    override var fileNames: [String] { ["never.txt"] }
    override var fileTypes: [String] { ["public.plain-text"] }
    override func receivePromisedFiles(atDestination destinationDir: URL,
                                       options: [AnyHashable: Any] = [:],
                                       operationQueue: OperationQueue,
                                       reader: @escaping (URL, Error?) -> Void) {}
}

/// Writes `name`, or fails without one.
private final class WritingPromise: NSFilePromiseReceiver {
    private let name: String?
    private let isFolder: Bool
    private(set) var destination: URL?
    init(name: String?, isFolder: Bool = false) {
        self.name = name
        self.isFolder = isFolder
        super.init()
    }
    required init?(pasteboardPropertyList: Any, ofType type: NSPasteboard.PasteboardType) { nil }
    override var fileNames: [String] { [name ?? "failed.txt"] }
    override var fileTypes: [String] { ["public.plain-text"] }
    override func receivePromisedFiles(atDestination destinationDir: URL,
                                       options: [AnyHashable: Any] = [:],
                                       operationQueue: OperationQueue,
                                       reader: @escaping (URL, Error?) -> Void) {
        destination = destinationDir
        operationQueue.addOperation { [name, isFolder] in
            let url = destinationDir.appendingPathComponent(name ?? "failed.txt")
            guard name != nil else { return reader(url, CocoaError(.fileWriteUnknown)) }
            do {
                if isFolder {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                } else {
                    try Data("attachment".utf8).write(to: url)
                }
                reader(url, nil)
            } catch { reader(url, error) }
        }
    }
}

/// A drag over a view, with what it carries.
private final class Drag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    init(_ pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
