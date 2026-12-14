import Foundation

/// The settings of one test, never the real ones.
///
/// In memory by default: a value read right after it was written is always
/// that value. The tests used a settings file per test (a domain named by a
/// path in the temporary folder), and under the load of a full run macOS's
/// settings storage once returned the list as it was before a save: in the
/// 1.8.0 release check a deleted Apple account was still read back
/// (`deletingTheAccountInUse`, `storedApart`), although the save itself had
/// worked. What inside macOS caused it isn't known; with nothing on disk and
/// no settings service in between, it can't happen.
///
/// `onDisk: true` keeps the real domain, for the tests that check what macOS
/// itself does with a domain (emptied, no file left in ~/Library/Preferences).
final class TemporaryDefaults {
    static let folder = FileManager.default.temporaryDirectory
        .appending(path: "SerialNumberReader-test-settings", directoryHint: .isDirectory)

    /// A unique name; a file path in the temporary folder when on disk.
    let domain: String
    let defaults: UserDefaults
    let isOnDisk: Bool

    init(_ purpose: String, onDisk: Bool = false) {
        isOnDisk = onDisk
        domain = Self.folder.appending(path: "\(purpose)-\(UUID().uuidString)").path
        guard onDisk else {
            defaults = InMemoryDefaults()
            return
        }
        // A domain is a file path in the temporary folder (UserDefaults
        // stores it at that path), kept out of ~/Library/Preferences:
        // emptying a named domain isn't enough, because macOS writes the
        // empty file back a moment later.
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        // Never the real settings: without its own domain the test stops here.
        guard let defaults = Self.suite(domain) else {
            preconditionFailure("No settings domain at \(domain); the test won't fall back to the real settings.")
        }
        self.defaults = defaults
    }

    /// The domain's settings, or nil when it can't be made: never `.standard`.
    static func suite(_ domain: String) -> UserDefaults? {
        UserDefaults(suiteName: domain)
    }

    func remove() {
        guard isOnDisk else {
            (defaults as? InMemoryDefaults)?.removeAll()
            return
        }
        defaults.removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(atPath: domain + ".plist")
    }

    /// Whether nothing of this domain is in ~/Library/Preferences.
    var leavesNothingInPreferences: Bool {
        let preferences = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Preferences").path
        let name = URL(filePath: domain).lastPathComponent
        let files = (try? FileManager.default.contentsOfDirectory(atPath: preferences)) ?? []
        return !files.contains { $0.contains(name) }
    }
}

/// Settings kept in this object only: nothing is read from or written to
/// disk or macOS's settings service. UserDefaults' typed calls (`data`,
/// `string`, `bool`, `set(true, …)`, …) all go through these three.
final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    /// A throwaway domain behind `super`, never the app's own: a call that
    /// isn't overridden here can't reach the real settings either.
    static let fallbackDomain = "be.jordythery.SerialNumberReader.in-memory-test-settings"

    init() {
        // The values come from the overrides below, never from this domain.
        super.init(suiteName: Self.fallbackDomain)!
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.withLock { values[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        lock.withLock { values[defaultName] = value }
    }

    override func removeObject(forKey defaultName: String) {
        lock.withLock { values[defaultName] = nil }
    }

    func removeAll() {
        lock.withLock { values.removeAll() }
    }

    // The whole-domain calls stay in memory too: they never reach the
    // app's own domain behind `super`.

    override func dictionaryRepresentation() -> [String: Any] {
        lock.withLock { values }
    }

    override func persistentDomain(forName domainName: String) -> [String: Any]? {
        lock.withLock { values }
    }

    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {
        lock.withLock { values = domain }
    }

    override func removePersistentDomain(forName domainName: String) {
        removeAll()
    }

    override func synchronize() -> Bool { true }
}
