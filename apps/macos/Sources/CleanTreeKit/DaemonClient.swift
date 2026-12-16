import Darwin
import Foundation

// MARK: - Errors

/// Errors raised while talking to `cleantreed` over its Unix socket.
public enum DaemonClientError: Error, LocalizedError, Sendable, Equatable {
    case socketPathTooLong(String)
    case socketCreateFailed(errno: Int32)
    case connectFailed(path: String, errno: Int32)
    case peerIdentityMismatch
    case writeFailed(errno: Int32)
    case readFailed(errno: Int32)
    case timedOut(method: String)
    case disconnected
    case responseTooLarge
    case malformedResponse(String)
    case rpc(code: Int64, message: String)
    case helperNotFound
    case helperLaunchFailed(String)
    case helperDidNotStart(path: String)

    /// True when the daemon is not listening, so spawning the helper may help.
    public var isConnectionFailure: Bool {
        switch self {
        case .connectFailed(_, let code):
            return code == ENOENT || code == ECONNREFUSED || code == ENOTSOCK
        default:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let path):
            return "The daemon socket path is too long for a Unix socket: \(path)"
        case .socketCreateFailed(let code):
            return "Could not create a Unix socket (\(String(cString: strerror(code))))."
        case .connectFailed(let path, let code):
            return "Could not connect to cleantreed at \(path) (\(String(cString: strerror(code))))."
        case .peerIdentityMismatch:
            return "The process listening on the daemon socket belongs to another user."
        case .writeFailed(let code):
            return "Sending the request to cleantreed failed (\(String(cString: strerror(code))))."
        case .readFailed(let code):
            return "Reading the response from cleantreed failed (\(String(cString: strerror(code))))."
        case .timedOut(let method):
            return "cleantreed did not answer \(method) in time."
        case .disconnected:
            return "cleantreed closed the connection before responding."
        case .responseTooLarge:
            return "The daemon response exceeded the client size limit."
        case .malformedResponse(let detail):
            return "cleantreed sent an unexpected response: \(detail)"
        case .rpc(let code, let message):
            return "cleantreed error \(code): \(message)"
        case .helperNotFound:
            return "The cleantreed helper was not found next to the app or in the workspace target folder."
        case .helperLaunchFailed(let detail):
            return "Launching cleantreed failed: \(detail)"
        case .helperDidNotStart(let path):
            return "cleantreed started but its socket never appeared at \(path)."
        }
    }
}

// MARK: - Transport

/// One request/response exchange with the daemon. The transport returns the raw response line
/// whose `id` matches, skipping notifications. Injected in tests.
public protocol DaemonTransport: Sendable {
    func roundTrip(_ requestLine: Data, id: JsonRpcId, method: String, timeout: TimeInterval) async throws -> Data
}

/// Newline-delimited JSON-RPC 2.0 over an `AF_UNIX` stream socket using BSD sockets.
/// Each request opens a short-lived connection, mirroring the Rust `cleantree_daemon::call` client.
public struct UnixSocketTransport: DaemonTransport {
    public let socketPath: String
    /// Responses can carry full scan trees, so the cap is generous.
    public var maxResponseBytes: Int

    public init(socketPath: String, maxResponseBytes: Int = 512 * 1024 * 1024) {
        self.socketPath = socketPath
        self.maxResponseBytes = maxResponseBytes
    }

    public func roundTrip(
        _ requestLine: Data,
        id: JsonRpcId,
        method: String,
        timeout: TimeInterval
    ) async throws -> Data {
        let path = socketPath
        let limit = maxResponseBytes
        // Blocking socket I/O stays off the cooperative thread pool.
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try Self.blockingRoundTrip(
                        path: path,
                        line: requestLine,
                        id: id,
                        method: method,
                        timeout: timeout,
                        limit: limit
                    )
                })
            }
        }
    }

    private struct IdProbe: Decodable {
        let id: JsonRpcId?
        let error: JsonRpcErrorPayload?
    }

    private static func blockingRoundTrip(
        path: String,
        line: Data,
        id: JsonRpcId,
        method: String,
        timeout: TimeInterval,
        limit: Int
    ) throws -> Data {
        let fd = try connectSocket(path: path)
        defer { close(fd) }
        try setTimeout(fd, timeout: timeout)
        try verifyPeer(fd)
        try writeAll(fd, line, method: method)

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        var lineStart = 0
        while true {
            let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count == 0 { throw DaemonClientError.disconnected }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                if code == EAGAIN || code == EWOULDBLOCK { throw DaemonClientError.timedOut(method: method) }
                throw DaemonClientError.readFailed(errno: code)
            }
            let prevCount = buffer.count
            buffer.append(contentsOf: chunk[0..<count])
            if buffer.count > limit { throw DaemonClientError.responseTooLarge }

            // Scan only newly appended bytes for newlines (O(N) total across large responses).
            var searchPos = max(lineStart, prevCount)
            while searchPos < buffer.count,
                  let newline = buffer[searchPos...].firstIndex(of: UInt8(ascii: "\n"))
            {
                let lineData = buffer[lineStart..<newline]
                lineStart = newline + 1
                searchPos = newline + 1
                guard !lineData.allSatisfy({ $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\r") }) else { continue }
                let probe = try? JSONDecoder().decode(IdProbe.self, from: Data(lineData))
                if probe?.id == id || ((probe?.id == nil || probe?.id == .null) && probe?.error != nil) {
                    return Data(lineData)
                }
            }
        }
    }

    /// True when something is listening on `path`.
    static func isAcceptingConnections(path: String) -> Bool {
        guard let fd = try? connectSocket(path: path) else { return false }
        close(fd)
        return true
    }

    private static func connectSocket(path: String) throws -> Int32 {
        var address = sockaddr_un()
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count < capacity else { throw DaemonClientError.socketPathTooLong(path) }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DaemonClientError.socketCreateFailed(errno: errno) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            let code = errno
            close(fd)
            throw DaemonClientError.connectFailed(path: path, errno: code)
        }
        return fd
    }

    private static func setTimeout(_ fd: Int32, timeout: TimeInterval) throws {
        let clamped = max(0.05, timeout)
        var value = timeval(
            tv_sec: Int(clamped),
            tv_usec: Int32((clamped - floor(clamped)) * 1_000_000)
        )
        let size = socklen_t(MemoryLayout<timeval>.size)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, size)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, size)
    }

    /// The daemon only accepts same-UID peers; the client checks the reverse direction.
    private static func verifyPeer(_ fd: Int32) throws {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else {
            throw DaemonClientError.peerIdentityMismatch
        }
        if uid != geteuid() { throw DaemonClientError.peerIdentityMismatch }
    }

    private static func writeAll(_ fd: Int32, _ data: Data, method: String) throws {
        try data.withUnsafeBytes { raw in
            guard var pointer = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = write(fd, pointer, remaining)
                if written < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    if code == EAGAIN || code == EWOULDBLOCK { throw DaemonClientError.timedOut(method: method) }
                    throw DaemonClientError.writeFailed(errno: code)
                }
                remaining -= written
                pointer = pointer.advanced(by: written)
            }
        }
    }
}

// MARK: - Helper discovery

/// Locates the `cleantreed` binary for auto-spawn.
public enum DaemonHelperLocator {
    public static let binaryName = "cleantreed"

    /// Candidate paths in priority order: `CLEANTREE_DAEMON_PATH`, the app bundle's
    /// `Contents/Helpers`, the executable's sibling directory, then `target/{release,debug}`
    /// in any ancestor of the executable or working directory (a workspace build).
    public static func candidates(
        bundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL,
        workingDirectory: String = FileManager.default.currentDirectoryPath,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        var result: [URL] = []
        func add(_ url: URL) {
            let standardized = url.standardizedFileURL
            if !result.contains(standardized) { result.append(standardized) }
        }
        #if DEBUG
        if let override = environment["CLEANTREE_DAEMON_PATH"], !override.isEmpty {
            add(URL(fileURLWithPath: override))
        }
        #endif
        add(bundleURL.appendingPathComponent("Contents/Helpers/\(binaryName)"))
        if let executableDir = executableURL?.deletingLastPathComponent() {
            add(executableDir.appendingPathComponent(binaryName))
        }
        #if DEBUG
        var roots: [URL] = []
        if let executableDir = executableURL?.deletingLastPathComponent() { roots.append(executableDir) }
        roots.append(URL(fileURLWithPath: workingDirectory, isDirectory: true))
        for root in roots {
            var current = root.standardizedFileURL
            for _ in 0..<8 {
                for profile in ["release", "debug"] {
                    add(current.appendingPathComponent("target/\(profile)/\(binaryName)"))
                }
                let parent = current.deletingLastPathComponent()
                if parent.path == current.path { break }
                current = parent
            }
        }
        #endif
        return result
    }

    public static func locate(fileManager: FileManager = .default) -> URL? {
        candidates().first { fileManager.isExecutableFile(atPath: $0.path) }
    }
}

// MARK: - Client

/// Typed async client for every `cleantreed` JSON-RPC method.
public actor DaemonClient {
    public nonisolated let socketPath: String
    public nonisolated let dataDirectory: String
    private let transport: any DaemonTransport
    private let autoSpawn: Bool
    private let requestTimeout: TimeInterval
    private var nextRequestId: Int64 = 1
    private var spawnTask: Task<Void, any Error>?
    private var spawnedProcess: Process?

    /// Default `~/Library/Application Support/CleanTree`, overridden by `CLEANTREE_DATA_DIR`.
    public static func defaultDataDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let dir = environment["CLEANTREE_DATA_DIR"], !dir.isEmpty { return dir }
        return NSHomeDirectory() + "/Library/Application Support/CleanTree"
    }

    /// Resolution order matches the Rust daemon: explicit path, `CLEANTREE_SOCKET`, data directory.
    public static func resolveSocketPath(
        explicit: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let explicit, !explicit.isEmpty { return explicit }
        if let env = environment["CLEANTREE_SOCKET"], !env.isEmpty { return env }
        return defaultDataDirectory(environment: environment) + "/cleantreed.sock"
    }

    /// - Parameters:
    ///   - socketPath: explicit socket; otherwise `CLEANTREE_SOCKET` or the data directory.
    ///   - dataDirectory: daemon state directory passed to an auto-spawned helper.
    ///   - autoSpawn: launch `cleantreed` when nothing is listening.
    public init(
        socketPath: String? = nil,
        dataDirectory: String? = nil,
        autoSpawn: Bool = true,
        requestTimeout: TimeInterval = 300
    ) {
        let resolved = Self.resolveSocketPath(explicit: socketPath)
        self.socketPath = resolved
        self.dataDirectory = dataDirectory ?? Self.defaultDataDirectory()
        self.transport = UnixSocketTransport(socketPath: resolved)
        self.autoSpawn = autoSpawn
        self.requestTimeout = requestTimeout
    }

    /// Injects a custom transport (tests, previews).
    public init(transport: any DaemonTransport, socketPath: String = "memory://cleantreed", autoSpawn: Bool = false, requestTimeout: TimeInterval = 30) {
        self.socketPath = socketPath
        self.dataDirectory = Self.defaultDataDirectory()
        self.transport = transport
        self.autoSpawn = autoSpawn
        self.requestTimeout = requestTimeout
    }

    // MARK: Generic call

    private struct Envelope<Params: Encodable>: Encodable {
        let jsonrpc = "2.0"
        let id: JsonRpcId
        let method: String
        let params: Params
    }

    private struct ResponseEnvelope<Result: Decodable>: Decodable {
        let jsonrpc: String
        let id: JsonRpcId
        let result: Result?
        let error: JsonRpcErrorPayload?
    }

    public struct EmptyParams: Encodable, Sendable {
        public init() {}
    }

    private struct ScanLatestParams: Encodable, Sendable {
        let roots: [String]?
    }

    private struct JobParams: Encodable, Sendable {
        let jobId: String
        enum CodingKeys: String, CodingKey { case jobId = "job_id" }
    }

    /// Sends `method` with typed params and decodes `result` as `Result`.
    public func call<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: String,
        params: Params,
        as resultType: Result.Type = Result.self
    ) async throws -> Result {
        let id = JsonRpcId.number(nextRequestId)
        nextRequestId += 1
        var line = try JSONEncoder().encode(Envelope(id: id, method: method, params: params))
        line.append(UInt8(ascii: "\n"))
        let responseLine = try await exchange(line, id: id, method: method)
        let envelope: ResponseEnvelope<Result>
        do {
            envelope = try JSONDecoder().decode(ResponseEnvelope<Result>.self, from: responseLine)
        } catch {
            throw DaemonClientError.malformedResponse("\(method): \(error)")
        }
        if let error = envelope.error {
            throw DaemonClientError.rpc(code: error.code, message: error.message)
        }
        guard envelope.jsonrpc == "2.0", envelope.id == id else {
            throw DaemonClientError.malformedResponse("\(method): mismatched id or version")
        }
        guard let result = envelope.result else {
            throw DaemonClientError.malformedResponse("\(method): missing result")
        }
        return result
    }

    /// Response envelope where `"result": null` (or a missing `result`) means "nothing yet".
    private struct OptionalResponseEnvelope<Result: Decodable>: Decodable {
        let jsonrpc: String
        let id: JsonRpcId
        let result: Result?
        let error: JsonRpcErrorPayload?

        enum CodingKeys: String, CodingKey { case jsonrpc, id, result, error }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            jsonrpc = try container.decode(String.self, forKey: .jsonrpc)
            id = try container.decode(JsonRpcId.self, forKey: .id)
            error = try container.decodeIfPresent(JsonRpcErrorPayload.self, forKey: .error)
            if container.contains(.result), try !container.decodeNil(forKey: .result) {
                result = try container.decode(Result.self, forKey: .result)
            } else {
                result = nil
            }
        }
    }

    /// Like `call`, but a JSON `null` result decodes to `nil` instead of failing.
    public func callOptional<Params: Encodable & Sendable, Result: Decodable & Sendable>(
        _ method: String,
        params: Params,
        as resultType: Result.Type = Result.self
    ) async throws -> Result? {
        let id = JsonRpcId.number(nextRequestId)
        nextRequestId += 1
        var line = try JSONEncoder().encode(Envelope(id: id, method: method, params: params))
        line.append(UInt8(ascii: "\n"))
        let responseLine = try await exchange(line, id: id, method: method)
        let envelope: OptionalResponseEnvelope<Result>
        do {
            envelope = try JSONDecoder().decode(OptionalResponseEnvelope<Result>.self, from: responseLine)
        } catch {
            throw DaemonClientError.malformedResponse("\(method): \(error)")
        }
        if let error = envelope.error {
            throw DaemonClientError.rpc(code: error.code, message: error.message)
        }
        guard envelope.jsonrpc == "2.0", envelope.id == id else {
            throw DaemonClientError.malformedResponse("\(method): mismatched id or version")
        }
        return envelope.result
    }

    /// Raw call using the shared `JsonRpcRequest` / `JsonRpcResponse` models.
    public func send(_ request: JsonRpcRequest) async throws -> JsonRpcResponse {
        var line = try JSONEncoder().encode(request)
        line.append(UInt8(ascii: "\n"))
        let responseLine = try await exchange(line, id: request.id, method: request.method)
        return try JSONDecoder().decode(JsonRpcResponse.self, from: responseLine)
    }

    private func exchange(_ line: Data, id: JsonRpcId, method: String) async throws -> Data {
        do {
            return try await transport.roundTrip(line, id: id, method: method, timeout: requestTimeout)
        } catch let error as DaemonClientError where error.isConnectionFailure && autoSpawn {
            try await ensureDaemonRunning()
            return try await transport.roundTrip(line, id: id, method: method, timeout: requestTimeout)
        }
    }

    // MARK: Auto-spawn

    /// Starts `cleantreed` once and waits for its socket. Concurrent callers share one attempt.
    public func ensureDaemonRunning() async throws {
        if let spawnTask {
            try await spawnTask.value
            return
        }
        let socket = socketPath
        let task = Task<Void, any Error> { [weak self] in
            guard let self else { return }
            try await self.launchHelper()
            try await Self.waitForSocket(at: socket, timeout: 5)
        }
        spawnTask = task
        do {
            try await task.value
            spawnTask = nil
        } catch {
            spawnTask = nil
            throw error
        }
    }

    private func launchHelper() throws {
        if let spawnedProcess, spawnedProcess.isRunning { return }
        guard let helper = DaemonHelperLocator.locate() else { throw DaemonClientError.helperNotFound }
        let process = Process()
        process.executableURL = helper
        process.arguments = ["--socket", socketPath, "--data-dir", dataDirectory]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw DaemonClientError.helperLaunchFailed(error.localizedDescription)
        }
        spawnedProcess = process
    }

    /// Waits until the socket accepts connections. A stale socket file left by a crashed daemon
    /// exists before the new listener binds, so existence alone is not enough.
    private static func waitForSocket(at path: String, timeout: TimeInterval) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if UnixSocketTransport.isAcceptingConnections(path: path) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw DaemonClientError.helperDidNotStart(path: path)
    }

    /// Whether this client launched the helper process.
    public var didSpawnHelper: Bool { spawnedProcess != nil }

    /// Stops a helper this client launched. The daemon normally outlives the app; tests and
    /// "Quit CleanTree completely" use this.
    public func terminateSpawnedHelper() {
        guard let process = spawnedProcess else { return }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        spawnedProcess = nil
    }

    // MARK: Typed methods

    public func ping() async throws -> PingResponse {
        try await call(RpcMethod.ping, params: EmptyParams())
    }

    public func volumesList() async throws -> [VolumeInfo] {
        try await call(RpcMethod.volumesList, params: EmptyParams())
    }

    @discardableResult
    public func setVolumeRole(mountPoint: String, role: VolumeRole) async throws -> SetVolumeRoleRequest {
        try await call(RpcMethod.volumesSetRole, params: SetVolumeRoleRequest(mountPoint: mountPoint, role: role))
    }

    public func formatSwapPlan(_ request: DriveFormatSwapRequest) async throws -> DriveFormatSwapPlan {
        try await call(RpcMethod.volumesFormatSwapPlan, params: request)
    }

    public func scanStart(_ request: ScanRequest) async throws -> ScanStatus {
        try await call(RpcMethod.scanStart, params: request)
    }

    public func scanStatus(jobId: String) async throws -> ScanStatus {
        try await call(RpcMethod.scanStatus, params: JobParams(jobId: jobId))
    }

    public func scanResult(jobId: String) async throws -> ScanSummary {
        try await call(RpcMethod.scanResult, params: JobParams(jobId: jobId))
    }

    /// The daemon's most recent cached scan (optionally limited to `roots`), or nil when none exists.
    public func scanLatest(roots: [String]? = nil) async throws -> ScanSummary? {
        try await callOptional(RpcMethod.scanLatest, params: ScanLatestParams(roots: roots))
    }

    /// The cached Git discovery report, or nil before the first discovery.
    public func gitLatest() async throws -> GitDiscoverReport? {
        try await callOptional(RpcMethod.gitLatest, params: EmptyParams())
    }

    /// The cached duplicate report, or nil before the first analysis.
    public func dupesLatest() async throws -> DuplicateReport? {
        try await callOptional(RpcMethod.dupesLatest, params: EmptyParams())
    }

    public func cacheStatus() async throws -> CacheStatus {
        try await call(RpcMethod.cacheStatus, params: EmptyParams())
    }

    public func dupesAnalyze(_ request: DupesAnalyzeRequest) async throws -> DuplicateReport {
        try await call(RpcMethod.dupesAnalyze, params: request)
    }

    public func gitDiscover(_ request: GitDiscoverRequest = GitDiscoverRequest()) async throws -> GitDiscoverReport {
        try await call(RpcMethod.gitDiscover, params: request)
    }

    public func gitRefreshGithub(_ request: GitDiscoverRequest = GitDiscoverRequest(includeGithub: true)) async throws -> GitDiscoverReport {
        try await call(RpcMethod.gitRefreshGithub, params: request)
    }

    public func forkitPreview(_ request: ForkItRequest) async throws -> ForkItResult {
        try await call(RpcMethod.gitForkitPreview, params: request)
    }

    public func forkitClone(_ request: ForkItRequest) async throws -> ForkItResult {
        try await call(RpcMethod.gitForkitClone, params: request)
    }

    public func gitHygieneAnalyze(_ request: GitHygieneRequest) async throws -> GitHygieneRecommendation {
        try await call(RpcMethod.gitHygieneAnalyze, params: request)
    }

    public func gitApplyGitignore(_ request: GitApplyGitignoreRequest) async throws -> GitApplyGitignoreResult {
        try await call(RpcMethod.gitApplyGitignore, params: request)
    }

    public func profileGet() async throws -> WorkerProfile {
        let payload: ProfilePayload = try await call(RpcMethod.profileGet, params: EmptyParams())
        return payload.profile
    }

    @discardableResult
    public func profileSet(_ profile: WorkerProfile) async throws -> WorkerProfile {
        let payload: ProfilePayload = try await call(RpcMethod.profileSet, params: ProfilePayload(profile: profile))
        return payload.profile
    }

    public func txnDryRun(items: [CollectorItem]) async throws -> DryRunPlan {
        try await call(RpcMethod.txnDryRun, params: DryRunRequest(items: items))
    }

    public func txnExecute(_ request: ExecutePlanRequest) async throws -> TransactionRecord {
        try await call(RpcMethod.txnExecute, params: request)
    }

    public func txnHistory() async throws -> [TransactionRecord] {
        try await call(RpcMethod.txnHistory, params: EmptyParams())
    }

    public func txnUndo(transactionId: String) async throws -> TransactionRecord {
        try await call(RpcMethod.txnUndo, params: UndoRequest(transactionId: transactionId))
    }

    public func listParked() async throws -> [ParkedProject] {
        try await call(RpcMethod.projectsListParked, params: EmptyParams())
    }

    public func travelSync(_ request: TravelSyncRequest) async throws -> ParkedProject {
        try await call(RpcMethod.projectsTravelSync, params: request)
    }

    public func travelReconcile(_ request: TravelSyncRequest) async throws -> ParkedProject {
        try await call(RpcMethod.projectsTravelReconcile, params: request)
    }

    public func rehydrate(_ request: RehydrateRequest) async throws -> RehydrateResult {
        try await call(RpcMethod.projectsRehydrate, params: request)
    }

    public func systemMemory() async throws -> MemoryPressureInfo {
        try await call(RpcMethod.systemMemory, params: EmptyParams())
    }

    public func systemLocks(mountPoint: String) async throws -> [OpenFileLock] {
        try await call(RpcMethod.systemLocks, params: VolumeTargetRequest(mountPoint: mountPoint))
    }

    public func prepareEject(mountPoint: String) async throws -> EjectReadiness {
        try await call(RpcMethod.systemPrepareEject, params: VolumeTargetRequest(mountPoint: mountPoint))
    }

    public func themesList() async throws -> [ThemePack] {
        try await call(RpcMethod.themesList, params: EmptyParams())
    }

    public func themesImportZip(path: String) async throws -> ThemePack {
        try await call(RpcMethod.themesImportZip, params: ImportThemeZipRequest(zipPath: path))
    }

    public func daemonJobs() async throws -> [ActiveJobInfo] {
        try await call(RpcMethod.daemonJobs, params: EmptyParams())
    }

    public func daemonAlerts() async throws -> [DaemonAlert] {
        try await call(RpcMethod.daemonAlerts, params: EmptyParams())
    }
}
