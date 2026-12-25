import AppKit
import SolStreamLogging

/// Files another app promised in a drag -- Mail its attachments, Photos its
/// pictures -- which it writes only once they are dropped, to a folder of
/// theirs here.
final class PromisedFiles {
    private let promises: [NSFilePromiseReceiver]
    private let folder: URL
    private let isStopped: () -> Bool
    /// Where the apps' answers come. One at a time.
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    /// Nil when there is nowhere to put them.
    init?(_ promises: [NSFilePromiseReceiver], isStopped: @escaping () -> Bool) {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SolStream-drop-\(UUID().uuidString)", isDirectory: true)
        self.promises = promises
        self.isStopped = isStopped
        guard (try? FileManager.default.createDirectory(at: folder,
                                                        withIntermediateDirectories: true)) != nil
        else { return nil }
        Self.folders.insert(folder)
    }

    /// The folders not deleted yet. Main thread only.
    private static var folders: Set<URL> = []

    /// Quitting in the middle of a drop leaves no copy of it behind.
    static func removeAll() {
        folders.forEach { try? FileManager.default.removeItem(at: $0) }
        folders = []
    }

    /// How many are to come, as far as is known: a promise can stand for more
    /// than one file, and says so only once it is taken up.
    var count: Int { promises.reduce(0) { $0 + max($1.fileNames.count, $1.fileTypes.count, 1) } }

    /// Have them written. `done` is told, on the main queue and once, the
    /// files that came and how many did not: when all have been answered for,
    /// or it was stopped.
    func receive(_ done: @escaping ([URL], Int) -> Void) {
        var files: [URL] = []
        var answers = 0
        var expected = Int.max
        var told = false
        func check() {
            guard !told, answers >= expected || isStopped() else { return }
            told = true
            done(files, max(expected == .max ? 0 : expected - files.count, 0))
        }
        for promise in promises {
            promise.receivePromisedFiles(atDestination: folder, options: [:],
                                         operationQueue: queue) { url, error in
                DispatchQueue.main.async {
                    if let error {
                        Log.error("[transfer] a promised file did not come: \(error)")
                    } else {
                        files.append(url)
                    }
                    answers += 1
                    check()
                }
            }
        }
        // Known only now; see `count`.
        expected = promises.reduce(0) { $0 + max($1.fileNames.count, 1) }
        // An app can take minutes, a large film from iCloud, or never answer:
        // it is waited for until it is stopped.
        func watch() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                check()
                if !told { watch() }
            }
        }
        watch()
    }

    /// Once they are sent, or given up. One an app writes after that goes
    /// with it, or fails.
    func remove() {
        try? FileManager.default.removeItem(at: folder)
        Self.folders.remove(folder)
    }
}
