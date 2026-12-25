import Foundation

/// Where the Home layout shared between the user's devices is kept. Both calls block, so they run off the main thread.
public protocol SharedLayoutCopy: Sendable {
    /// The shared copy, or nil when there is none yet. Throws when it cannot be reached, for example when no folder is chosen.
    func read() throws -> Data?
    func write(_ data: Data) throws
}

/// The Home layout, shared with the user's other devices through `shared`. This device keeps its own copy in a `DefaultsWidgetStore`
/// and always works from it, so Home never waits for the shared copy. The last layout saved on any device wins.
///
/// Every write of the shared copy gives it a new stamp. The stamp this device last wrote or took in is kept beside its layout, so
/// another stamp means another device saved since. A device without a stamp yet takes in the shared layout; when there is none, a
/// device with its own layout starts it. A device on the automatic layout never starts it, so it cannot reset another's layout.
public final class SyncedWidgetStore: WidgetStore, @unchecked Sendable {
    /// The key, in this device's defaults, of the stamp of the shared layout this device last wrote or took in.
    public static let stampKey = "home.widgets.sharedStamp"

    /// Set, in this device's defaults, while the last layout saved here has not reached the shared copy.
    private static let unsentKey = "home.widgets.sharedUnsent"

    private struct Shared: Codable {
        var stamp: String
        /// The layout as `DefaultsWidgetStore` stores it, as JSON text; nil is the automatic layout.
        var layout: String?

        var layoutData: Data? { layout.map { Data($0.utf8) } }
    }

    private let local: DefaultsWidgetStore
    private let defaults: UserDefaults
    private let shared: any SharedLayoutCopy
    /// Reads and writes of the shared copy, one at a time and in order.
    private let queue = DispatchQueue(label: "app.blusion.sharedHomeLayout", qos: .utility)
    private let lock = NSLock()
    /// How many times a layout was saved here, so a slow look at the shared copy can tell that a later one was.
    private var saves = 0

    public init(defaults: UserDefaults = .standard, shared: any SharedLayoutCopy) {
        local = DefaultsWidgetStore(defaults: defaults)
        self.defaults = defaults
        self.shared = shared
    }

    public func load() async -> [HomeWidget]? {
        await local.load()
    }

    public func save(_ widgets: [HomeWidget]?) async {
        noteSave()
        await local.save(widgets)
        queue.async { try? self.share() }
    }

    public func resetLayout() async throws {
        noteSave()
        await local.save(nil)
        // With no chosen folder the layout is device-local.
        if let folder = shared as? SharedFolder, !folder.isConfigured { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.share()
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    public func takeInSharedLayout() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.takeIn()) }
        }
    }

    /// Counts a save, before the layout is stored, and marks it as not shared yet.
    private func noteSave() {
        lock.withLock {
            saves += 1
            defaults.set(true, forKey: Self.unsentKey)
        }
    }

    /// Remembers the stamp this device's layout is shared under. A layout saved here since `count` saves is still to be shared.
    private func settle(stamp: String, saves count: Int) {
        lock.withLock {
            defaults.set(stamp, forKey: Self.stampKey)
            if saves == count { defaults.removeObject(forKey: Self.unsentKey) }
        }
    }

    private func takeIn() -> Bool {
        let before = lock.withLock { saves }
        let copy: Shared?
        do { copy = try readShared() } catch { return false }
        guard let copy else {
            if local.storedData != nil { try? share() }
            return false
        }
        guard copy.stamp != defaults.string(forKey: Self.stampKey) else {
            // Nobody has saved since: a layout saved here while the shared copy was out of reach goes out now.
            if defaults.bool(forKey: Self.unsentKey) { try? share() }
            return false
        }
        let theirs = copy.layoutData
        return lock.withLock {
            // A layout saved here while the copy was being read is the later one, and its own share follows this look.
            guard saves == before else { return false }
            defaults.set(copy.stamp, forKey: Self.stampKey)
            defaults.removeObject(forKey: Self.unsentKey)
            guard theirs != local.storedData else { return false }
            local.replaceStoredData(theirs)
            return true
        }
    }

    /// Writes this device's layout to the shared copy with a new stamp, unless the shared copy holds it already.
    private func share() throws {
        let count = lock.withLock { saves }
        let mine = local.storedData
        let current: Shared?
        current = try readShared()
        if let current, current.layoutData == mine {
            settle(stamp: current.stamp, saves: count)
            return
        }
        var layout: String?
        if let mine {
            guard let text = String(data: mine, encoding: .utf8) else { return }
            layout = text
        }
        let next = Shared(stamp: UUID().uuidString, layout: layout)
        let data = try JSONEncoder().encode(next)
        try shared.write(data)
        settle(stamp: next.stamp, saves: count)
    }

    /// The shared copy, or nil when there is none. One this build cannot read counts as none, so the next save replaces it.
    private func readShared() throws -> Shared? {
        guard let data = try shared.read() else { return nil }
        return try? JSONDecoder().decode(Shared.self, from: data)
    }
}

/// The folder the user chose to share the Home layout through, such as one in iCloud Drive, so their other devices read the same file.
/// The choice is kept as a bookmark in this device's defaults. With no folder chosen, nothing is shared.
#if canImport(Darwin)
public final class SharedFolder: SharedLayoutCopy, @unchecked Sendable {
    public static let bookmarkKey = "sync.folderBookmark"
    static let fileName = "Blusion Home.json"

    public enum Failure: Error {
        case noFolder
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var isConfigured: Bool { defaults.data(forKey: Self.bookmarkKey) != nil }

    /// The chosen folder's name as the Files app shows it, or nil when none is chosen or it is gone.
    public var folderName: String? {
        try? withFolder { FileManager.default.displayName(atPath: $0.path) }
    }

    /// Shares through `url`, a folder from the system's folder picker, from now on. The new folder is met as a first time.
    public func choose(_ url: URL) throws {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(bookmark, forKey: Self.bookmarkKey)
        defaults.removeObject(forKey: SyncedWidgetStore.stampKey)
    }

    /// Stops sharing. The layout here stays as it is.
    public func forget() {
        defaults.removeObject(forKey: Self.bookmarkKey)
        defaults.removeObject(forKey: SyncedWidgetStore.stampKey)
    }

    public func read() throws -> Data? {
        try withFolder { (folder: URL) -> Data? in
            var result: Result<Data?, Error> = .success(nil)
            var coordinationError: NSError?
            // A coordinated read also fetches a copy iCloud Drive has not downloaded to this device yet.
            NSFileCoordinator().coordinate(readingItemAt: folder.appendingPathComponent(Self.fileName), options: [],
                                           error: &coordinationError) { url in
                do {
                    result = .success(try Data(contentsOf: url))
                } catch {
                    result = Self.isMissingFile(error) ? .success(nil) : .failure(error)
                }
            }
            if let coordinationError {
                guard Self.isMissingFile(coordinationError) else { throw coordinationError }
                return nil
            }
            return try result.get()
        }
    }

    public func write(_ data: Data) throws {
        try withFolder { (folder: URL) -> Void in
            var writeError: Error?
            var coordinationError: NSError?
            NSFileCoordinator().coordinate(writingItemAt: folder.appendingPathComponent(Self.fileName), options: .forReplacing,
                                           error: &coordinationError) { url in
                do { try data.write(to: url, options: .atomic) } catch { writeError = error }
            }
            if let coordinationError { throw coordinationError }
            if let writeError { throw writeError }
        }
    }

    private static func isMissingFile(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSCocoaErrorDomain
            && [CocoaError.Code.fileNoSuchFile.rawValue, CocoaError.Code.fileReadNoSuchFile.rawValue].contains(error.code)
    }

    /// Runs `body` with the chosen folder open to this app, renewing a bookmark the system says is stale.
    private func withFolder<T>(_ body: (URL) throws -> T) throws -> T {
        guard let bookmark = defaults.data(forKey: Self.bookmarkKey) else { throw Failure.noFolder }
        var isStale = false
        let folder = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale)
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        if isStale, let fresh = try? folder.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(fresh, forKey: Self.bookmarkKey)
        }
        return try body(folder)
    }
}
#else
/// A host without security-scoped bookmarks or file coordination never has a folder to share through.
public final class SharedFolder: SharedLayoutCopy, Sendable {
    public init(defaults: UserDefaults = .standard) {}
    public var isConfigured: Bool { false }
    public func forget() {}
    public func read() throws -> Data? { nil }
    public func write(_ data: Data) throws {}
}
#endif
