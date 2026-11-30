import Foundation
import Network

/// Read-only loopback HTTP server that serves registered wallpaper
/// directories to WKWebView and browsers over `http://127.0.0.1`, fixing
/// WebGL texture and `fetch` wallpapers that are broken under `file://`
/// (SecurityError / CORS origin `null`).
///
/// Design (plan §3):
/// - loopback-only bind on the last successful port, with an OS-assigned
///   fallback when that port is unavailable
/// - mount registry: `/w/{wallpaperID}/{relativePath}` → registered root;
///   only wallpaperIDs passed to `url(for:...)` are ever resolvable
/// - one request per connection, `Connection: close` (no keep-alive state
///   machine to get wrong)
/// - failures degrade: every public entry point returns nil/throws instead
///   of crashing, and callers fall back to the pre-existing `file://` path
///
/// Thread safety: all mutable state lives behind locks; the public API is
/// intended for the main thread but is safe from any thread. Connection
/// handling runs on per-connection serial queues.
///
/// Sandbox note: if App Sandbox is enabled for distribution later, this
/// process needs the `com.apple.security.network.server` entitlement.
public final class LocalWallpaperServer: @unchecked Sendable {
    public static let shared = LocalWallpaperServer()
    public static let preferredPortDefaultsKey = "WallpaperMac.LocalWallpaperServer.preferredPort"

    public enum ServerError: Error, LocalizedError {
        case bindFailed(String)
        case startTimeout

        public var errorDescription: String? {
            switch self {
            case .bindFailed(let message):
                return "本地壁纸服务启动失败：\(message)"
            case .startTimeout:
                return "本地壁纸服务启动超时。"
            }
        }
    }

    private enum Limits {
        static let maxConcurrentConnections = 16
        static let readHeaderTimeout: TimeInterval = 5
        static let writeIdleTimeout: TimeInterval = 30
        static let startTimeout: TimeInterval = 2
    }

    // MARK: - Locked state

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var listener: NWListener?
        var port: UInt16 = 0
        var running = false
        var mounts: [String: Mount] = [:]
        var activeConnections: [NWConnection] = []
        /// Strong ownership for per-connection contexts: every callback they
        /// install captures `self` weakly, so without this registry the
        /// context would deallocate the moment `accept` returns and the
        /// connection would never be answered.
        var activeContexts: [ConnectionContext] = []
        var connectionCount = 0
    }

    private struct Mount {
        let root: URL
        let allowedRelativePaths: Set<String>?
    }

    private let state = State()
    private let defaults: UserDefaults
    /// Serializes start/stop against each other (both wait on the listener
    /// queue, so they must not interleave).
    private let startLock = NSLock()
    private let listenerQueue = DispatchQueue(label: "com.wallpapermac.localserver.listener")
    private var connectionSequence: Int64 = 0
    private let sequenceLock = NSLock()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    // MARK: - Public API

    public var isRunning: Bool {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.running
    }

    public var baseURL: URL? {
        state.lock.lock()
        defer { state.lock.unlock() }
        guard state.running, state.port > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(state.port)")
    }

    /// Reuses the previous loopback port when available so wallpaper-local
    /// WebKit storage keeps the same origin across app launches.
    /// Throws on bind failure so callers can fall back to `file://`.
    public func start() throws {
        startLock.lock()
        defer { startLock.unlock() }

        state.lock.lock()
        let alreadyRunning = state.running
        state.lock.unlock()
        if alreadyRunning { return }

        let storedPort = defaults.integer(forKey: Self.preferredPortDefaultsKey)
        let preferredPort = (1...Int(UInt16.max)).contains(storedPort) ? UInt16(storedPort) : nil
        do {
            try startListener(preferredPort: preferredPort)
        } catch where preferredPort != nil {
            // A stale preference or another local service may own the port.
            // Fall back to an OS-assigned port without blocking wallpaper playback.
            try startListener(preferredPort: nil)
        }
    }

    private func startListener(preferredPort: UInt16?) throws {
        let params = NWParameters.tcp
        // Loopback only — never 0.0.0.0. Port 0 lets the kernel pick a free port.
        let requestedPort = preferredPort ?? 0
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: requestedPort)!
        )
        params.allowLocalEndpointReuse = preferredPort == nil

        let listener: NWListener
        do {
            listener = try NWListener(using: params)
        } catch {
            throw ServerError.bindFailed(String(describing: error))
        }

        let ready = DispatchSemaphore(value: 0)
        var boundPort: UInt16 = 0
        var startError: Error?
        listener.stateUpdateHandler = { [weak self] newState in
            switch newState {
            case .ready:
                boundPort = listener.port?.rawValue ?? 0
                ready.signal()
            case .failed(let error):
                startError = error
                // Runtime failure after startup: flip to degraded so url()
                // returns nil and callers fall back to file://.
                if let self {
                    self.state.lock.lock()
                    self.state.running = false
                    self.state.port = 0
                    self.state.lock.unlock()
                }
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            self.accept(connection)
        }
        listener.start(queue: listenerQueue)

        if ready.wait(timeout: .now() + Limits.startTimeout) == .timedOut {
            listener.cancel()
            throw ServerError.startTimeout
        }
        if let startError {
            listener.cancel()
            throw ServerError.bindFailed(String(describing: startError))
        }
        guard boundPort > 0 else {
            listener.cancel()
            throw ServerError.bindFailed("no port assigned")
        }

        state.lock.lock()
        state.listener = listener
        state.port = boundPort
        state.running = true
        state.lock.unlock()
        defaults.set(Int(boundPort), forKey: Self.preferredPortDefaultsKey)
    }

    /// Stops the listener and drops every active connection. Idempotent.
    public func stop() {
        startLock.lock()
        defer { startLock.unlock() }
        state.lock.lock()
        let listener = state.listener
        let connections = state.activeConnections
        state.listener = nil
        state.activeConnections = []
        state.activeContexts = []
        state.mounts = [:]
        state.connectionCount = 0
        state.port = 0
        state.running = false
        state.lock.unlock()
        listener?.cancel()
        for connection in connections {
            connection.cancel()
        }
    }

    /// Registers `root` as the mount for `wallpaperID` and returns the
    /// entry URL under it:
    /// `http://127.0.0.1:{port}/w/{wallpaperID}/{relativeEntryPath}`.
    /// Returns nil (caller falls back to `file://`) when the server is not
    /// running, the root/entry fail sanity checks, or the entry escapes the
    /// root — including via symlinks.
    public func url(for wallpaperID: String, root: URL, entry: URL) -> URL? {
        // Wallpaper IDs become a path segment: no separators or traversal.
        guard Self.isValidWallpaperID(wallpaperID) else {
            return nil
        }

        // Root sanity: must be an existing directory, never the filesystem
        // root, never the entire home directory (over-broad mount).
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return nil
        }
        let standardizedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let home = FileManager.default.homeDirectoryForCurrentUser
            .resolvingSymlinksInPath().standardizedFileURL.path
        guard !Self.isFilesystemRootOrHomeAncestor(standardizedRoot.path, homePath: home) else {
            return nil
        }

        // Entry must exist and live inside the root (symlink-checked) so a
        // mount can never claim to serve a file outside its directory.
        let resolvedEntry = entry.resolvingSymlinksInPath().standardizedFileURL
        guard FileManager.default.fileExists(atPath: resolvedEntry.path) else { return nil }
        guard let relative = StaticFileResolver.relativePath(of: resolvedEntry, within: standardizedRoot),
              !relative.isEmpty else {
            return nil
        }

        state.lock.lock()
        guard state.running, state.port > 0 else {
            state.lock.unlock()
            return nil
        }
        let port = state.port
        state.mounts[wallpaperID] = Mount(root: standardizedRoot, allowedRelativePaths: nil)
        state.lock.unlock()

        var components = URLComponents()
        components.scheme = "http"
        components.host = Self.originHost(for: wallpaperID)
        components.port = Int(port)
        components.path = "/w/\(wallpaperID)/\(relative)"
        return components.url
    }

    /// Revokes routes after their wallpaper records are deleted.
    public func unregister(wallpaperIDs: Set<String>) {
        guard !wallpaperIDs.isEmpty else { return }
        state.lock.lock()
        for id in wallpaperIDs {
            state.mounts[id] = nil
        }
        state.lock.unlock()
    }

    /// Convenience for library items: computes the mount root from the
    /// item's source (directory wallpaper → itself; single file → its
    /// parent) and builds the URL. Returns nil for non-web, remote, or
    /// unregistrable items so callers keep their existing fallbacks.
    public func url(forItem item: WallpaperItem) -> URL? {
        guard item.type == .web else { return nil }
        let entry = item.entryURL ?? item.sourceURL
        guard entry.isFileURL else { return nil }
        var isDirectory: ObjCBool = false
        let sourceIsDirectory = FileManager.default.fileExists(
            atPath: item.sourceURL.path, isDirectory: &isDirectory
        ) && isDirectory.boolValue
        let root = sourceIsDirectory
            ? item.sourceURL
            : item.sourceURL.deletingLastPathComponent()
        guard Self.isValidWallpaperID(item.id.uuidString) else { return nil }
        var isRootDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isRootDirectory),
              isRootDirectory.boolValue else { return nil }
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let resolvedEntry = entry.resolvingSymlinksInPath().standardizedFileURL
        guard let relative = StaticFileResolver.relativePath(of: resolvedEntry, within: resolvedRoot),
              !relative.isEmpty else { return nil }
        let allowedPaths = sourceIsDirectory ? nil : Set([relative])
        return register(
            wallpaperID: item.id.uuidString,
            root: resolvedRoot,
            entry: resolvedEntry,
            allowedRelativePaths: allowedPaths
        )
    }

    private func register(
        wallpaperID: String,
        root: URL,
        entry: URL,
        allowedRelativePaths: Set<String>?
    ) -> URL? {
        guard Self.isValidWallpaperID(wallpaperID) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let home = FileManager.default.homeDirectoryForCurrentUser
            .resolvingSymlinksInPath().standardizedFileURL.path
        guard !Self.isFilesystemRootOrHomeAncestor(canonicalRoot.path, homePath: home),
              FileManager.default.fileExists(atPath: entry.path),
              let relative = StaticFileResolver.relativePath(of: entry, within: canonicalRoot),
              !relative.isEmpty else { return nil }

        state.lock.lock()
        guard state.running, state.port > 0 else {
            state.lock.unlock()
            return nil
        }
        let port = state.port
        state.mounts[wallpaperID] = Mount(root: canonicalRoot, allowedRelativePaths: allowedRelativePaths)
        state.lock.unlock()

        var components = URLComponents()
        components.scheme = "http"
        components.host = Self.originHost(for: wallpaperID)
        components.port = Int(port)
        components.path = "/w/\(wallpaperID)/\(relative)"
        return components.url
    }

    private static func originHost(for wallpaperID: String) -> String {
        "\(wallpaperID.lowercased()).localhost"
    }

    private static func isValidWallpaperID(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 64,
              value.first != "-", value.last != "-" else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || scalar.value == 45
        }
    }

    private static func isFilesystemRootOrHomeAncestor(_ rootPath: String, homePath: String) -> Bool {
        guard rootPath != "/" else { return true }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return homePath == rootPath || homePath.hasPrefix(prefix)
    }

    // MARK: - Connection handling

    private func accept(_ connection: NWConnection) {
        let context = ConnectionContext(
            connection: connection,
            queue: nextConnectionQueue(),
            expectedPort: currentPort(),
            mountLookup: { [weak self] wallpaperID in
                guard let self else { return nil }
                self.state.lock.lock()
                defer { self.state.lock.unlock() }
                return self.state.mounts[wallpaperID]
            },
            onFinish: { [weak self] in self?.connectionFinished(connection) }
        )

        state.lock.lock()
        if state.connectionCount >= Limits.maxConcurrentConnections {
            state.lock.unlock()
            // Over the cap: shed load immediately, never queue unbounded.
            connection.start(queue: context.queue)
            connection.send(
                content: StaticFileResponder.errorResponse(
                    status: 503, reason: "Service Unavailable"
                ),
                completion: .contentProcessed { _ in connection.cancel() }
            )
            return
        }
        state.connectionCount += 1
        state.activeConnections.append(connection)
        state.activeContexts.append(context)
        state.lock.unlock()

        context.start()
    }

    private func connectionFinished(_ connection: NWConnection) {
        state.lock.lock()
        state.connectionCount = max(0, state.connectionCount - 1)
        state.activeConnections.removeAll { $0 === connection }
        state.activeContexts.removeAll { $0.connection === connection }
        state.lock.unlock()
    }

    private func currentPort() -> UInt16 {
        state.lock.lock()
        defer { state.lock.unlock() }
        return state.port
    }

    private func nextConnectionQueue() -> DispatchQueue {
        sequenceLock.lock()
        connectionSequence += 1
        let n = connectionSequence
        sequenceLock.unlock()
        return DispatchQueue(label: "com.wallpapermac.localserver.conn.\(n)")
    }

    /// Per-connection state machine. All members are touched only on the
    /// connection's serial queue.
    private final class ConnectionContext {
        let connection: NWConnection
        let queue: DispatchQueue
        // Note: accessed by State/accept for ownership bookkeeping.
        private let expectedPort: UInt16
        private let mountLookup: (String) -> Mount?
        private let onFinish: () -> Void

        private var buffer = Data()
        private var finished = false
        private var headersParsed = false
        private var writeTimeoutGeneration: UInt64 = 0

        init(
            connection: NWConnection,
            queue: DispatchQueue,
            expectedPort: UInt16,
            mountLookup: @escaping (String) -> Mount?,
            onFinish: @escaping () -> Void
        ) {
            self.connection = connection
            self.queue = queue
            self.expectedPort = expectedPort
            self.mountLookup = mountLookup
            self.onFinish = onFinish
        }

        func start() {
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .cancelled:
                    self?.queue.async { self?.finish() }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            // Slow-loris guard: no complete header within the read window
            // drops the connection. Neutralized once headers are parsed.
            queue.asyncAfter(deadline: .now() + Limits.readHeaderTimeout) { [weak self] in
                guard let self, !self.finished, !self.headersParsed else { return }
                self.finish()
            }
            receiveMore()
        }

        private func receiveMore() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) {
                [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data {
                    self.buffer.append(data)
                }
                switch HTTPRequestParser.parse(self.buffer, expectedPort: self.expectedPort) {
                case .incomplete:
                    if error != nil || isComplete {
                        // Peer vanished mid-headers; nothing to answer.
                        self.finish()
                    } else {
                        self.receiveMore()
                    }
                case .failure(let status, let reason):
                    self.beginResponsePhase()
                    self.sendAndFinish(
                        StaticFileResponder.errorResponse(status: status, reason: reason)
                    )
                case .ok(let method, let rawPath):
                    self.beginResponsePhase()
                    self.route(method: method, rawPath: rawPath)
                }
            }
        }

        /// Headers are in: the read timeout no longer applies. The write
        /// timeout is an idle timeout and is refreshed after each successful
        /// header or body send, so a large but steadily flowing file is not
        /// cut off at a fixed total duration.
        private func beginResponsePhase() {
            headersParsed = true
            refreshWriteTimeout()
        }

        private func refreshWriteTimeout() {
            guard !finished else { return }
            writeTimeoutGeneration &+= 1
            let generation = writeTimeoutGeneration
            queue.asyncAfter(deadline: .now() + Limits.writeIdleTimeout) { [weak self] in
                guard let self,
                      !self.finished,
                      self.writeTimeoutGeneration == generation else { return }
                self.finish()
            }
        }

        private func route(method: HTTPRequestParser.Method, rawPath: String) {
            guard rawPath.hasPrefix("/w/") else {
                sendAndFinish(
                    StaticFileResponder.errorResponse(status: 404, reason: "Not Found")
                )
                return
            }
            let rest = String(rawPath.dropFirst(3))
            let wallpaperID: String
            let relative: String
            if let slash = rest.firstIndex(of: "/") {
                wallpaperID = String(rest[..<slash])
                relative = String(rest[rest.index(after: slash)...])
            } else {
                wallpaperID = rest
                relative = ""
            }
            guard !wallpaperID.isEmpty, let mount = mountLookup(wallpaperID) else {
                sendAndFinish(
                    StaticFileResponder.errorResponse(status: 404, reason: "Not Found")
                )
                return
            }

            switch StaticFileResolver.resolve(
                rawPath: relative,
                mountRoot: mount.root,
                allowedRelativePaths: mount.allowedRelativePaths
            ) {
            case .badRequest:
                sendAndFinish(
                    StaticFileResponder.errorResponse(status: 400, reason: "Bad Request")
                )
            case .forbidden:
                sendAndFinish(
                    StaticFileResponder.errorResponse(status: 403, reason: "Forbidden")
                )
            case .notFound:
                sendAndFinish(
                    StaticFileResponder.errorResponse(status: 404, reason: "Not Found")
                )
            case .file(let fileURL):
                serve(fileURL: fileURL, isHead: method == .head)
            }
        }

        private func serve(fileURL: URL, isHead: Bool) {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
                  let size = values.fileSize else {
                sendAndFinish(
                    StaticFileResponder.errorResponse(status: 500, reason: "Internal Server Error")
                )
                return
            }
            let headers = StaticFileResponder.successHeaders(
                contentType: MIMETypeTable.contentType(forFileURL: fileURL),
                length: Int64(size),
                isHead: isHead
            )
            StaticFileResponder.streamFile(
                at: fileURL,
                headers: headers,
                isHead: isHead,
                connection: connection,
                queue: queue,
                onProgress: { [weak self] in
                    self?.refreshWriteTimeout()
                }
            ) { [weak self] _ in
                self?.finish()
            }
        }

        private func sendAndFinish(_ data: Data) {
            connection.send(content: data, completion: .contentProcessed { [weak self] _ in
                self?.finish()
            })
        }

        private func finish() {
            guard !finished else { return }
            finished = true
            connection.cancel()
            onFinish()
        }
    }
}
