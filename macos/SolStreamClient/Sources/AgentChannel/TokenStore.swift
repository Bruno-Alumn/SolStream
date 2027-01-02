import Foundation
import Security
import SolStreamLogging

/// The pairing token for each host, in a file only this user can read.
///
/// The token is the root of the media key schedule, so it does not belong in a
/// preferences plist that sync and `defaults read` see. It lives in
/// `~/Library/Application Support/SolStream/pairing-tokens.json`: the directory
/// 0700, the file 0600, excluded from backups -- the same shape the PC keeps its
/// own copy in, under the user's local application data.
///
/// Not the keychain. It was there briefly, and on current macOS a keychain item
/// is tied by its partition list to the exact signed executable that created
/// it; SolStream is signed ad hoc, so every update is a new executable and
/// every update stopped at "SolStream wants to use your confidential
/// information" before it could connect -- whatever the item's own access list
/// said. A program whose whole point is not to interrupt cannot do that.
///
/// Tokens kept by earlier builds are moved across on first use: from the
/// keychain (read with prompts disabled, so an item macOS will not hand over
/// silently is skipped rather than asked about) and from UserDefaults.
///
/// Cached per process, so the connect window can ask "is this host paired?" on
/// every keystroke without touching the disk. Never logs a token.
public enum TokenStore {
    static let service = "com.solstream.macclient"
    private static let legacyPrefix = "SolStream.agentToken."

    private static let lock = NSLock()
    /// host -> token, as stored. Loaded once.
    private static var tokens: [String: String]?
    /// Hosts the old stores were searched for and had nothing for, and whether
    /// they had nothing at all. Nothing writes those stores any more, so a
    /// "no" stays true and the keychain is not asked again on every keystroke.
    private static var legacyChecked: Set<String> = []
    private static var legacyAnyChecked = false

    public static func token(for host: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let known = stored(host) { return known }
        guard let moved = legacyDefault(host) ?? legacyKeychain(host) else { return nil }
        if store(moved, for: host) {
            Log.info("[agent] moved the pairing token for \(host) to SolStream's own store")
        } else {
            Log.info("[agent] the pairing token for \(host) stays where an older build kept it,"
                     + " since SolStream's own store could not be written")
        }
        return moved
    }

    public static func hasToken(for host: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stored(host) != nil { return true }
        if legacyChecked.contains(host) { return false }
        if legacyDefault(host) != nil { return true }
        // Attributes only: whether an old keychain item exists is answerable
        // without its contents, so this never puts up a prompt.
        var query = keychainQuery(host)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = keychainLookup(query)
        if status == errSecSuccess { return true }
        // Only a definite "none" is remembered. A locked keychain or a busy
        // security daemon answers with an error that passes, and remembered,
        // it would call a paired host unpaired for the rest of the run.
        if status == errSecItemNotFound { legacyChecked.insert(host) }
        return false
    }

    /// Whether this Mac has paired with any PC at all: what decides whether the
    /// connect window walks somebody through setting one up.
    ///
    /// The file first, from the in-memory copy, which is all a Mac paired by
    /// any recent build has. Only when that is empty are the places earlier
    /// builds kept tokens looked at -- preferences, and the keychain by
    /// attributes alone, so this never puts up a prompt -- because a Mac that
    /// paired years ago and has not connected since is not a new Mac, and
    /// should not be told how to install the PC end it already has.
    public static var hasAnyToken: Bool {
        lock.lock()
        defer { lock.unlock() }
        if !loaded().isEmpty { return true }
        if legacyAnyChecked { return false }
        if legacyDefaultsAreOurs, UserDefaults.solStream.dictionaryRepresentation().keys
            .contains(where: { $0.hasPrefix(legacyPrefix) }) { return true }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecReturnAttributes as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        let status = keychainLookup(query)
        if status == errSecSuccess { return true }
        // As in `hasToken`: only a definite "none" is remembered.
        if status == errSecItemNotFound { legacyAnyChecked = true }
        return false
    }

    /// The same PC written two ways: a name's case means nothing, and a
    /// trailing dot is the same name. "PC.local", "pc.local" and "PC.local."
    /// were three PCs to the store -- a token typed once, asked for again.
    public static func sameHost(_ a: String, _ b: String) -> Bool {
        func plain(_ host: String) -> String {
            host.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        }
        return plain(a) == plain(b)
    }

    /// The token kept for `host` under any way of writing it. Call with
    /// `lock` held.
    private static func stored(_ host: String) -> String? {
        let all = loaded()
        return all[host] ?? all.first { sameHost($0.key, host) }?.value
    }

    public static func set(_ token: String, for host: String) {
        lock.lock()
        defer { lock.unlock() }
        guard stored(host) != token else { return }
        store(token, for: host)
    }

    /// `host` is about to be recorded with `token`, for the PC called `name`.
    /// When it holds the only pairing with another PC, one by another name,
    /// that is kept under the address a PC has by its name, `NAME.local`: a
    /// router handing one PC's address to the other was the end of it, and it
    /// had to be paired again at its own keyboard. Not under the address the
    /// two may have swapped: what was opened there by a launcher is looked
    /// for elsewhere only while that address is known to be this PC's.
    static func keepPairing(at host: String, replacedBy token: String, named name: String?) {
        lock.lock()
        defer { lock.unlock() }
        var names = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
        guard let theirs = stored(host), theirs != token, let name,
              let their = names.first(where: { sameHost($0.key, host) })?.value,
              their.caseInsensitiveCompare(name) != .orderedSame,
              !loaded().contains(where: { $0.value == theirs && !sameHost($0.key, host) })
        else { return }
        let byName = their + ".local"
        guard !sameHost(byName, host), stored(byName) == nil else { return }
        Log.info("[agent] \(host) was \(their)'s; keeping its pairing for \(byName)")
        store(theirs, for: byName)
        names[byName] = their
        defaults.set(names, forKey: namesKey)
    }

    // MARK: Which PC each token is for

    /// address -> the PC's name, as its greeting gave it when the token was
    /// proved there. Not secret -- the name is in every discovery answer --
    /// so kept in preferences, beside the token store rather than in it,
    /// where an older build reading the token file would trip over it.
    private static let namesKey = "SolStream.pairedPCNames"
    /// Where they are kept: tests give their own, as they do the token file.
    static var namesDefaults: UserDefaults = .solStream
    private static var defaults: UserDefaults { namesDefaults }

    /// Record that `host` is the PC called `name`. One that had another name
    /// and has the same token still was renamed, and is at its other addresses
    /// too: left under the old name there, it stayed paired at them when it was
    /// forgotten, and was not looked for at them when it was lost.
    public static func setName(_ name: String, for host: String) {
        lock.lock()
        defer { lock.unlock() }
        var names = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
        guard names[host] != name else { return }
        let before = names[host] ?? names.first { sameHost($0.key, host) }?.value
        if let before, let token = stored(host) {
            for (other, called) in names
            where called.caseInsensitiveCompare(before) == .orderedSame && stored(other) == token {
                names[other] = name
            }
        }
        for key in names.keys where sameHost(key, host) { names[key] = nil }
        names[host] = name
        defaults.set(names, forKey: namesKey)
    }

    /// The PC called `name` takes another token now, and `refused` no more:
    /// its other addresses that have that one are not known to be this PC's
    /// any longer. Two tokens under one name are two PCs, and it was asked for
    /// again at every address it had next.
    ///
    /// The token stays where it is, tried first there and named again if it is
    /// taken: the refusal can also have been another PC's, by the same name, at
    /// an address the router took from the first one. Refused there too, the
    /// PC's new one is found by name.
    static func retire(_ refused: String, forPCNamed name: String) {
        lock.lock()
        defer { lock.unlock() }
        let names = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
        for (host, called) in names
        where called.caseInsensitiveCompare(name) == .orderedSame && stored(host) == refused {
            forgetName(for: host)
        }
    }

    /// The token proved at a PC called `name` -- any of its addresses that
    /// still holds one -- when they all hold the same one. Nil when none
    /// does, or when two PCs share the name and their tokens differ: a guess
    /// between them would be proving one PC's token to the other.
    /// - Parameter refused: one it has just refused, and so not among them.
    public static func token(forPCNamed name: String, besides refused: String? = nil) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let names = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
        let tokens = Set(names
            .filter { $0.value.caseInsensitiveCompare(name) == .orderedSame }
            .compactMap { stored($0.key) }
            .filter { $0 != refused })
        return tokens.count == 1 ? tokens.first : nil
    }

    /// The PC's own name, as its greeting gave it once paired at `host`.
    public static func name(for host: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let names = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
        return names[host] ?? names.first { sameHost($0.key, host) }?.value
    }

    /// Whether `address` is known to be another PC than the one at `host`, by
    /// the same name: paired, with another token. An address that was some
    /// other PC's, by its own name, says nothing: a router hands them on.
    public static func isNamesake(_ address: String, of host: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let theirs = stored(address), let ours = stored(host), theirs != ours else {
            return false
        }
        let names = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
        func name(_ host: String) -> String? { names.first { sameHost($0.key, host) }?.value }
        guard let their = name(address), let our = name(host) else { return true }
        return their.caseInsensitiveCompare(our) == .orderedSame
    }

    /// Whether two addresses are the same PC's: found at another address, or
    /// one written another way.
    public static func isSamePC(_ a: String, _ b: String) -> Bool {
        sameHost(a, b) || addresses(pairedLike: a, named: nil).contains { sameHost($0, b) }
    }

    /// Every address the PC at `address` is paired at: that one, and the
    /// others recorded under its name -- `name`, or the one its greeting gave
    /// at `address` -- that hold the same token. Two PCs can share a name; a
    /// different token is a different PC, and is left out.
    public static func addresses(pairedLike address: String, named name: String?) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let names = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
        guard let pc = name ?? names.first(where: { sameHost($0.key, address) })?.value else {
            return [address]
        }
        let namedHosts = names
            .filter { $0.value.caseInsensitiveCompare(pc) == .orderedSame }
            .map(\.key)
        // The pairing to match: the address's own, or the one token every
        // address by that name holds -- as `token(forPCNamed:)` finds it.
        let shared = Set(namedHosts.compactMap { stored($0) })
        guard let reference = stored(address) ?? (shared.count == 1 ? shared.first : nil) else {
            return [address]
        }
        var hosts = [address]
        for host in namedHosts where stored(host) == reference
            && !hosts.contains(where: { sameHost($0, host) }) {
            hosts.append(host)
        }
        return hosts
    }

    /// Whether `token(forPCNamed:)` would find one.
    public static func hasToken(forPCNamed name: String) -> Bool {
        token(forPCNamed: name) != nil
    }

    /// Call with `lock` held.
    private static func forgetName(for host: String) {
        var names = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
        guard names.keys.contains(where: { sameHost($0, host) }) else { return }
        for key in names.keys where sameHost(key, host) { names[key] = nil }
        defaults.set(names, forKey: namesKey)
    }

    /// Tokens the person has had forgotten in this run. A connection holds the
    /// one it uses, and must not put it back; see `isForgotten`.
    private static var forgotten: Set<String> = []

    /// Whether `token` was forgotten, and not typed again since.
    static func isForgotten(_ token: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return forgotten.contains(token)
    }

    /// `token` was typed, or given at launch: forgotten or not, it is wanted.
    static func wanted(_ token: String) {
        lock.lock()
        defer { lock.unlock() }
        forgotten.remove(token)
    }

    /// Forget the pairing at `host` because the person said so, and where its
    /// token is kept for no PC by name (see `retire`): that is this PC too, and
    /// it stayed paired there.
    public static func forget(host: String) {
        lock.lock()
        let token = stored(host)
        if let token { forgotten.insert(token) }
        // As much of it as can still be read there: by the token, or by the
        // address when it is another one now, or none.
        if let damaged = (try? Data(contentsOf: damagedURL)).map({ String(decoding: $0, as: UTF8.self) }),
           token.map(damaged.contains) == true
            || damaged.split(separator: "\"").contains(where: { sameHost(String($0), host) }) {
            try? FileManager.default.removeItem(at: damagedURL)
        }
        let names = defaults.dictionary(forKey: namesKey) as? [String: String] ?? [:]
        let others = loaded().filter { kept in
            kept.value == token && !sameHost(kept.key, host)
                && !names.keys.contains { sameHost($0, kept.key) }
        }.map(\.key)
        lock.unlock()
        ([host] + others).forEach { remove(for: $0) }
    }

    /// The token kept for `host` is no good. To forget one, see `forget`.
    public static func remove(for host: String) {
        lock.lock()
        defer { lock.unlock() }
        forgetName(for: host)
        var current = loaded()
        for key in current.keys where sameHost(key, host) { current[key] = nil }
        save(current)
        if legacyDefaultsAreOurs { UserDefaults.solStream.removeObject(forKey: legacyPrefix + host) }
        if !runningTests { SecItemDelete(keychainQuery(host) as CFDictionary) }
    }

    /// Forget every host.
    public static func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        namesDefaults.removeObject(forKey: namesKey)
        forgotten.formUnion(loaded().values)
        save([:])
        try? FileManager.default.removeItem(at: damagedURL)
        // A store of its own, under a test: safe to clear.
        for key in UserDefaults.solStream.dictionaryRepresentation().keys
        where legacyDefaultsAreOurs && key.hasPrefix(legacyPrefix) {
            UserDefaults.solStream.removeObject(forKey: key)
        }
        guard !runningTests else { return }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service]
        while SecItemDelete(query as CFDictionary) == errSecSuccess {}
    }

    // MARK: - The file

    /// For tests, so they never read or write the person's real tokens.
    static var directoryOverride: URL? {
        didSet {
            lock.lock()
            tokens = nil
            legacyChecked = []
            legacyAnyChecked = false
            lock.unlock()
        }
    }

    /// Running inside a test that set no `directoryOverride`. Then nothing
    /// here may reach the person's real tokens: a test class that forgot the
    /// override once ran `removeAll()` against them, and the PC had to be
    /// paired again. Such a test gets a store of its own, in a folder of this
    /// process's, and the old keychain items are left alone.
    static var unguardedTest: Bool {
        directoryOverride == nil && runningTests
    }

    /// Inside a test process at all. Then the old keychain items -- the
    /// person's own, whatever folder a test gave the file -- are never read
    /// for their tokens or deleted, and the name records go to a suite of
    /// the process's own unless a test gave one.
    static let runningTests = NSClassFromString("XCTestCase") != nil
        || environmentDirectory != nil

    /// A folder for the token file given in the environment, as the UI tests
    /// give the app they launch: that app is the real binary, without XCTest
    /// loaded, and otherwise read the person's tokens and moved -- deleting --
    /// the old keychain items. Set, the keychain is left alone too, and what
    /// an old build kept in preferences.
    public static let environmentDirectory: URL? = ProcessInfo.processInfo
        .environment["SOLSTREAM_TOKEN_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        .map { URL(fileURLWithPath: $0, isDirectory: true) }

    private static let unguardedTestDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("solstream-unguarded-test-\(ProcessInfo.processInfo.processIdentifier)",
                                isDirectory: true)

    static var fileURL: URL {
        if let directoryOverride {
            return directoryOverride.appendingPathComponent("pairing-tokens.json")
        }
        if let environmentDirectory {
            return environmentDirectory.appendingPathComponent("pairing-tokens.json")
        }
        if unguardedTest {
            return unguardedTestDirectory.appendingPathComponent("pairing-tokens.json")
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("SolStream", isDirectory: true)
            .appendingPathComponent("pairing-tokens.json")
    }

    /// Where a token file that is damaged is put aside.
    private static var damagedURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("pairing-tokens.damaged.json")
    }

    /// Call with `lock` held.
    private static func loaded() -> [String: String] {
        if let tokens { return tokens }
        var read: [String: String] = [:]
        if let data = try? Data(contentsOf: fileURL) {
            if let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
                read = decoded
            } else {
                // Written over by the next pairing, there would be nothing
                // left to put right.
                Log.error("[agent] the pairing tokens could not be read: the file is damaged. It is "
                          + "kept as \(damagedURL.lastPathComponent), and each PC has to be paired again")
                try? FileManager.default.removeItem(at: damagedURL)
                try? FileManager.default.moveItem(at: fileURL, to: damagedURL)
                // As private as the file was meant to be: what damaged it may
                // have been an editor, which writes its own.
                try? makePrivate(damagedURL)
            }
        }
        tokens = read
        return read
    }

    /// Call with `lock` held.
    ///
    /// - Returns: whether the file was written.
    @discardableResult
    private static func store(_ token: String, for host: String) -> Bool {
        var current = loaded()
        // One entry per PC, however its name was typed.
        for key in current.keys where sameHost(key, host) { current[key] = nil }
        current[host] = token
        // Gone from the old places once the new one has it, so a token is never
        // in two stores that could disagree -- and only then: a write that
        // failed leaves the old copy the only one that outlives this run.
        guard save(current) else { return false }
        if legacyDefaultsAreOurs { UserDefaults.solStream.removeObject(forKey: legacyPrefix + host) }
        if !runningTests { SecItemDelete(keychainQuery(host) as CFDictionary) }
        return true
    }

    /// Call with `lock` held. Kept in memory for this run even if the write
    /// fails, so a session that just authenticated keeps working.
    ///
    /// - Returns: whether the file was written, every step of it.
    @discardableResult
    private static func save(_ next: [String: String]) -> Bool {
        tokens = next
        let fm = FileManager.default
        let directory = fileURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(next)
            // Written to a unique 0600 file from the first byte: creating it
            // with the default umask and tightening it afterwards would leave
            // a moment in which it is readable by others, and a fixed temp
            // name could collide with an unwritable leftover.
            let temporary = directory.appendingPathComponent(".pairing-tokens-\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: temporary) }
            guard fm.createFile(atPath: temporary.path, contents: data,
                                attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            if fm.fileExists(atPath: fileURL.path) {
                _ = try fm.replaceItemAt(fileURL, withItemAt: temporary)
            } else {
                try fm.moveItem(at: temporary, to: fileURL)
            }
            try makePrivate(fileURL)
            return true
        } catch {
            Log.error("[agent] could not save the pairing tokens: \(error.localizedDescription)")
            return false
        }
    }

    /// Read by this user alone, and in no backup.
    private static func makePrivate(_ file: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        var url = file
        try url.setResourceValues(excluded)
    }

    // MARK: - Where earlier builds kept them

    /// Whether the keychain has an item matching an attributes-only query.
    /// Replaceable so the tests can have it fail the way a locked keychain
    /// does. Not looked into by them: what it holds is this person's, and an
    /// old item there made a Mac with no PC look paired to a test.
    static var keychainLookup: ([String: Any]) -> OSStatus = { query in
        runningTests ? errSecItemNotFound : SecItemCopyMatching(query as CFDictionary, nil)
    }

    private static func legacyDefault(_ host: String) -> String? {
        legacyDefaultsAreOurs ? UserDefaults.solStream.string(forKey: legacyPrefix + host) : nil
    }

    /// Not when a test has given the real app a folder for its tokens. Its
    /// settings are apart as well, but were the person's once, and a token
    /// found there was moved into the test's folder and gone with it.
    /// Set by the tests alone.
    static var legacyDefaultsAreOurs = environmentDirectory == nil

    private static func keychainQuery(_ host: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: host]
    }

    /// A token a keychain build left behind, if macOS hands it over without
    /// asking. Never with a prompt: an item this executable is not trusted for
    /// fails here, and the person types the token once more instead of meeting
    /// a password dialog at launch.
    private static func legacyKeychain(_ host: String) -> String? {
        // Not read into a test's store, nor deleted after: the keychain is the
        // person's own whatever folder the test gave the file.
        guard !runningTests else { return nil }
        var query = keychainQuery(host)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            if status != errSecItemNotFound {
                Log.info("[agent] an older keychain copy of the token for \(host) "
                         + "could not be read without a prompt (\(status)); skipped")
            }
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
