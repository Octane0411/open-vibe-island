import Foundation

// MARK: - Protocol models

/// A Codex thread as reported by the app-server JSON-RPC protocol.
public struct CodexThread: Codable, Sendable {
    public let id: String
    public let cwd: String
    public let name: String?
    public let preview: String
    public let modelProvider: String
    public let createdAt: Int
    public let updatedAt: Int
    public let ephemeral: Bool
    public let path: String?
    public let status: CodexThreadStatus
    public let source: CodexThreadSource?

    /// Turns are only populated on `thread/resume` and `thread/fork`
    /// responses, empty otherwise.
    public let turns: [CodexTurn]?
}

public enum CodexThreadStatusType: String, Codable, Sendable {
    case notLoaded
    case idle
    case systemError
    case active
}

public struct CodexThreadStatus: Codable, Sendable {
    public let type: CodexThreadStatusType
    /// Only present when `type == .active`.
    public let activeFlags: [String]?

    public var isWaitingOnApproval: Bool {
        activeFlags?.contains("waitingOnApproval") == true
    }

    public var isWaitingOnUserInput: Bool {
        activeFlags?.contains("waitingOnUserInput") == true
    }
}

public enum CodexThreadSource: String, Codable, Sendable {
    case cli
    case vscode
    case appServer = "app-server"
    case codexExec = "codex-exec"
    case unknown

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = CodexThreadSource(rawValue: value) ?? .unknown
    }
}

public struct CodexTurn: Codable, Sendable {
    public let id: String
    public let status: CodexTurnStatus
}

public enum CodexTurnStatus: String, Codable, Sendable {
    case completed
    case interrupted
    case failed
    case inProgress
}

// MARK: - Notifications

public enum CodexAppServerNotification: Sendable {
    case threadStarted(thread: CodexThread)
    case threadStatusChanged(threadId: String, status: CodexThreadStatus)
    case threadClosed(threadId: String)
    case threadNameUpdated(threadId: String, name: String?)
    case turnStarted(threadId: String, turn: CodexTurn)
    case turnCompleted(threadId: String, turn: CodexTurn)
    case unknown(method: String)
}

/// Waiting flags describe status, not a new hook request. Preserve an existing
/// action and only resolve requests explicitly marked as status placeholders.
public enum CodexAppServerStatusReducer {
    public static func events(
        threadID: String, status: CodexThreadStatus, session: AgentSession?, at timestamp: Date
    ) -> [AgentEvent] {
        guard isFreshObservation(session: session, at: timestamp) else { return [] }
        switch status.type {
        case .active where status.isWaitingOnApproval || status.isWaitingOnUserInput:
            guard timestamp > (session?.lastCompletionAt ?? .distantPast) else { return [] }
            var events: [AgentEvent] = []
            if let currentID = session?.actionableRequestID {
                guard session?.actionableRequestIsStatusPlaceholder == true else { return [] }
                let sameKind = status.isWaitingOnApproval
                    ? session?.permissionRequest != nil : session?.questionPrompt != nil
                guard !sameKind else { return [] }
                events.append(.actionableStateResolved(ActionableStateResolved(
                    sessionID: threadID, summary: "Codex waiting status changed.", timestamp: timestamp,
                    resolvedRequestID: currentID, resolvedRequestIssuedAt: session?.actionableRequestAt
                )))
            }
            let id = UUID()
            if status.isWaitingOnApproval {
                return events + [.permissionRequested(PermissionRequested(
                    sessionID: threadID,
                    request: PermissionRequest(id: id, title: "Approval Required",
                                               summary: "Codex is waiting for approval.", affectedPath: "",
                                               isStatusPlaceholder: true),
                    timestamp: timestamp
                ))]
            }
            return events + [.questionAsked(QuestionAsked(
                sessionID: threadID,
                prompt: QuestionPrompt(id: id, title: "Codex is waiting for input.", options: [], isStatusPlaceholder: true),
                timestamp: timestamp
            ))]
        case .active:
            return resumedEvents(threadID: threadID, session: session, at: timestamp)
        case .idle, .systemError:
            return [.activityUpdated(SessionActivityUpdated(
                sessionID: threadID, summary: status.type == .idle ? "Idle." : "Turn failed.",
                phase: .completed, timestamp: timestamp, isStatusObservation: true
            ))]
        case .notLoaded:
            return []
        }
    }

    public static func resumedEvents(threadID: String, session: AgentSession?, at timestamp: Date, turnID: String? = nil) -> [AgentEvent] {
        guard isFreshObservation(session: session, at: timestamp) else { return [] }
        var events: [AgentEvent] = []
        if session?.actionableRequestIsStatusPlaceholder == true, let id = session?.actionableRequestID {
            events.append(.actionableStateResolved(ActionableStateResolved(
                sessionID: threadID, summary: "Codex resumed work.", timestamp: timestamp,
                resolvedRequestID: id, resolvedRequestIssuedAt: session?.actionableRequestAt
            )))
        }
        events.append(.activityUpdated(SessionActivityUpdated(
            sessionID: threadID, summary: "Codex is working…", phase: .running, timestamp: timestamp,
            isStatusObservation: true, codexTurnID: turnID
        )))
        return events
    }

    private static func isFreshObservation(session: AgentSession?, at timestamp: Date) -> Bool {
        timestamp >= ([session?.lastActivityAt, session?.lastCompletionAt, session?.actionableRequestAt]
            .compactMap { $0 }.max() ?? .distantPast)
    }
}

// MARK: - JSON-RPC transport

/// A lightweight JSON-RPC client that communicates with Codex app-server
/// over a stdio-based `Process`.  Uses newline-delimited JSON messages
/// (one JSON object per line, no Content-Length framing).
public final class CodexAppServerClient: @unchecked Sendable {
    private let codexPath: String
    private var process: Process?
    private var stdoutReadHandle: FileHandle?
    private var stderrReadHandle: FileHandle?
    /// Internal access so tests can inject a discard `Pipe` and drive
    /// the request path without launching a real codex subprocess.
    var stdin: FileHandle?
    /// Per-request timeout. App-server RPC calls (initialize,
    /// thread/list, …) normally complete in tens of milliseconds; a
    /// hang past 30 s means codex is wedged and we must release the
    /// caller rather than pin its `Task` forever.
    var requestTimeoutSeconds: TimeInterval = 30
    private var readBuffer = Data()

    /// Test-only accessor for asserting buffer state after `handleIncomingData`.
    var readBufferCountForTests: Int {
        readBuffer.count
    }
    private var pendingRequests: [Int: CheckedContinuation<Data, any Error>] = [:]
    var pendingRequestCountForTests: Int { lock.withLock { pendingRequests.count } }
    private var nextRequestID = 1
    private let lock = NSLock()

    public var onNotification: (@Sendable (CodexAppServerNotification) -> Void)?

    public init(codexPath: String = "/Applications/Codex.app/Contents/Resources/codex") {
        self.codexPath = codexPath
    }

    /// Resolve the CLI inside the installed desktop bundle, including the
    /// nested CLI app shipped by newer builds. Never fall back to a PATH CLI.
    public static func executableURL(
        in bundleURL: URL,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        ["Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
         "Contents/Resources/codex"]
            .map { bundleURL.appendingPathComponent($0) }
            .first { isExecutable($0.path) }
    }

    public var isRunning: Bool {
        process?.isRunning == true
    }

    // MARK: - Lifecycle

    /// Launch the app-server subprocess and perform the `initialize` handshake.
    public func start() async throws {
        guard !isRunning else { return }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: codexPath)
        proc.arguments = ["app-server", "--listen", "stdio://"]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        self.stdin = stdinPipe.fileHandleForWriting
        self.process = proc

        configureOutputHandlers(
            stdout: stdoutPipe.fileHandleForReading,
            stderr: stderrPipe.fileHandleForReading
        )

        try proc.run()

        // Send initialize request.
        struct InitializeParams: Encodable {
            struct ClientInfo: Encodable {
                let name: String
                let version: String
            }
            let clientInfo: ClientInfo
        }
        _ = try await sendRequest(
            method: "initialize",
            params: InitializeParams(clientInfo: .init(name: "OpenIsland", version: "1.0.0"))
        )
    }

    func configureOutputHandlers(stdout: FileHandle, stderr: FileHandle) {
        stdoutReadHandle = stdout
        stderrReadHandle = stderr

        // Read stdout in a background thread.
        stdout.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.handleIncomingData(data)
        }

        // Drain stderr so a full pipe can't block the child process.
        stderr.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            }
        }
    }

    /// Stop the app-server subprocess.
    public func stop() {
        stdoutReadHandle?.readabilityHandler = nil
        stderrReadHandle?.readabilityHandler = nil
        stdoutReadHandle = nil
        stderrReadHandle = nil
        process?.terminate()
        process = nil
        lock.lock()
        stdin = nil
        let pending = pendingRequests
        pendingRequests.removeAll()
        lock.unlock()
        for (_, continuation) in pending {
            continuation.resume(throwing: CodexAppServerError.disconnected)
        }
    }

    // MARK: - Requests

    /// List currently loaded threads from the app-server.
    public func listLoadedThreads() async throws -> [CodexThread] {
        struct Params: Encodable { let cursor: String? }
        struct ReadParams: Encodable {
            let threadId: String
            let includeTurns = false
        }
        struct ReadResult: Decodable { let thread: CodexThread }
        var threads: [CodexThread] = []
        var cursor: String?
        var visitedCursors = Set<String>()
        repeat {
            let data = try await sendRequest(method: "thread/loaded/list", params: Params(cursor: cursor))
            let page = try Self.decodeLoadedThreadListResponse(data)
            threads.append(contentsOf: page.threads)
            for id in page.ids {
                // A thread may unload between listing and reading it.
                let data: Data
                do {
                    data = try await sendRequest(method: "thread/read", params: ReadParams(threadId: id))
                } catch CodexAppServerError.rpcError {
                    continue
                }
                guard let result = try? JSONDecoder().decode(ReadResult.self, from: data) else { continue }
                threads.append(result.thread)
            }
            cursor = page.nextCursor
            if let cursor, !visitedCursors.insert(cursor).inserted { break }
        } while cursor != nil
        return threads
    }

    /// Read one turn summary instead of loading a thread's entire history.
    /// Older servers without turn pagination use the existing read protocol.
    public func latestTurn(threadID: String, deadline: ContinuousClock.Instant? = nil) async throws -> CodexTurn? {
        struct Params: Encodable {
            let threadId: String
            let limit = 1
            let sortDirection = "desc"
        }
        struct Page: Decodable { let data: [CodexTurn] }
        do {
            let data = try await sendRequest(method: "thread/turns/list", params: Params(threadId: threadID), deadline: deadline)
            return try JSONDecoder().decode(Page.self, from: data).data.first
        } catch CodexAppServerError.rpcError {
            struct ReadParams: Encodable {
                let threadId: String
                let includeTurns = true
            }
            struct ReadResult: Decodable { let thread: CodexThread }
            let data = try await sendRequest(method: "thread/read", params: ReadParams(threadId: threadID), deadline: deadline)
            return try JSONDecoder().decode(ReadResult.self, from: data).thread.turns?.last
        }
    }

    static func decodeLoadedThreadListResponse(_ data: Data) throws -> (ids: [String], threads: [CodexThread], nextCursor: String?) {
        struct Result: Decodable {
            let data: [String]
            let nextCursor: String?
        }
        if let result = try? JSONDecoder().decode(Result.self, from: data) {
            return (result.data, [], result.nextCursor)
        }
        // Older servers returned full objects, rather than IDs.
        return ([], try decodeThreadListResponse(data), nil)
    }

    /// List all threads (including not-loaded) from the app-server.
    public func listThreads(limit: Int? = nil) async throws -> [CodexThread] {
        struct Params: Encodable { let limit: Int? }
        let data = try await sendRequest(method: "thread/list", params: Params(limit: limit))
        return try Self.decodeThreadListResponse(data)
    }

    static func decodeThreadListResponse(_ data: Data) throws -> [CodexThread] {
        struct Result: Decodable {
            let data: [CodexThread]?
            let threads: [CodexThread]?
        }

        let result = try JSONDecoder().decode(Result.self, from: data)
        guard let threads = result.data ?? result.threads else {
            throw DecodingError.keyNotFound(
                CodingKeys.data,
                .init(codingPath: [], debugDescription: "Missing thread list")
            )
        }
        return threads
    }

    private enum CodingKeys: String, CodingKey { case data }

    // MARK: - JSON-RPC transport

    /// Returns raw JSON `result` bytes from the response.
    @discardableResult
    private func sendRequest<P: Encodable>(
        method: String,
        params: P,
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> Data {
        guard let stdin else {
            throw CodexAppServerError.notConnected
        }

        let requestID: Int = lock.withLock {
            let id = nextRequestID
            nextRequestID += 1
            return id
        }

        // Encode params via JSONEncoder, then decode back to Any for
        // JSONSerialization so we can embed it in the JSON-RPC envelope.
        let paramsData = try JSONEncoder().encode(params)
        let paramsObj = try JSONSerialization.jsonObject(with: paramsData)
        let envelope: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestID,
            "method": method,
            "params": paramsObj,
        ]
        var line = try JSONSerialization.data(withJSONObject: envelope)
        line.append(contentsOf: [UInt8(ascii: "\n")])

        let expires = min(deadline ?? .now.advanced(by: .seconds(requestTimeoutSeconds)),
                          .now.advanced(by: .seconds(requestTimeoutSeconds)))
        var timeoutTask: Task<Void, Never>?
        defer { timeoutTask?.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard self.stdin != nil, ContinuousClock.now < expires else {
                    let error: CodexAppServerError = self.stdin == nil ? .disconnected : .timeout
                    lock.unlock()
                    continuation.resume(throwing: error)
                    return
                }
                pendingRequests[requestID] = continuation
                lock.unlock()
                // Register before arming the timer, including an expired budget.
                timeoutTask = Task { [weak self] in
                    do { try await ContinuousClock().sleep(until: expires) } catch { return }
                    self?.failPendingRequest(id: requestID, with: CodexAppServerError.timeout)
                }
                stdin.write(line)
            }
        } onCancel: {
            self.failPendingRequest(id: requestID, with: CancellationError())
        }
    }

    /// Atomically removes a pending request and resumes its
    /// continuation with the given error. Safe to call concurrently
    /// with `handleResponse`: whichever side wins the dictionary
    /// removal performs the resume; the other side gets `nil` and
    /// no-ops.
    private func failPendingRequest(id: Int, with error: any Error) {
        lock.lock()
        let continuation = pendingRequests.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: error)
    }

    // MARK: - Incoming data

    /// Maximum bytes we will accumulate without seeing a newline. Codex
    /// app-server RPC messages are line-delimited JSON; lines past this
    /// size indicate either a malformed stream or a runaway result. We
    /// drop the buffer rather than let it grow without bound (would OOM
    /// if the producer never sends `\n`).
    static let maxLineByteCount = 8 * 1_024 * 1_024

    func handleIncomingData(_ data: Data) {
        readBuffer.append(data)

        while let newlineIndex = readBuffer.firstIndex(of: UInt8(ascii: "\n")) {
            // Slice the line out, then trim the consumed prefix in place
            // with `removeSubrange`. The previous `readBuffer = Data(...)`
            // re-allocated and copied the whole tail on every line, so a
            // burst of N lines from codex was O(N²) — measurable when a
            // tool result emits hundreds of progress events back-to-back.
            let lineData = readBuffer[readBuffer.startIndex..<newlineIndex]
            let consumeUpTo = readBuffer.index(after: newlineIndex)
            defer { readBuffer.removeSubrange(readBuffer.startIndex..<consumeUpTo) }

            guard !lineData.isEmpty,
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            else { continue }

            if let id = json["id"] as? Int {
                handleResponse(id: id, json: json)
            } else if let method = json["method"] as? String {
                handleNotification(method: method, json: json)
            }
        }

        if readBuffer.count > Self.maxLineByteCount {
            // Drop the runaway prefix; keep the connection up so the next
            // well-framed line still has a chance. The peer will likely
            // emit a protocol error which propagates as a normal `rpcError`.
            readBuffer.removeAll(keepingCapacity: false)
        }
    }

    private func handleResponse(id: Int, json: [String: Any]) {
        lock.lock()
        let continuation = pendingRequests.removeValue(forKey: id)
        lock.unlock()

        if let error = json["error"] as? [String: Any] {
            let message = error["message"] as? String ?? "Unknown error"
            continuation?.resume(throwing: CodexAppServerError.rpcError(message))
        } else {
            let result = json["result"] ?? [String: Any]()
            let data = (try? JSONSerialization.data(withJSONObject: result)) ?? Data()
            continuation?.resume(returning: data)
        }
    }

    private func handleNotification(method: String, json: [String: Any]) {
        guard let params = json["params"] else { return }
        let paramsData = (try? JSONSerialization.data(withJSONObject: params)) ?? Data()
        let decoder = JSONDecoder()

        let notification: CodexAppServerNotification
        switch method {
        case "thread/started":
            guard let n = try? decoder.decode(ThreadStartedParams.self, from: paramsData) else { return }
            notification = .threadStarted(thread: n.thread)
        case "thread/status/changed":
            guard let n = try? decoder.decode(ThreadStatusChangedParams.self, from: paramsData) else { return }
            notification = .threadStatusChanged(threadId: n.threadId, status: n.status)
        case "thread/closed":
            guard let n = try? decoder.decode(ThreadClosedParams.self, from: paramsData) else { return }
            notification = .threadClosed(threadId: n.threadId)
        case "thread/name/updated":
            guard let n = try? decoder.decode(ThreadNameUpdatedParams.self, from: paramsData) else { return }
            notification = .threadNameUpdated(threadId: n.threadId, name: n.name)
        case "turn/started":
            guard let n = try? decoder.decode(TurnNotificationParams.self, from: paramsData) else { return }
            notification = .turnStarted(threadId: n.threadId, turn: n.turn)
        case "turn/completed":
            guard let n = try? decoder.decode(TurnNotificationParams.self, from: paramsData) else { return }
            notification = .turnCompleted(threadId: n.threadId, turn: n.turn)
        default:
            notification = .unknown(method: method)
        }

        onNotification?(notification)
    }
}

// MARK: - Notification param structs (private)

private struct ThreadStartedParams: Codable {
    let thread: CodexThread
}

private struct ThreadStatusChangedParams: Codable {
    let threadId: String
    let status: CodexThreadStatus
}

private struct ThreadClosedParams: Codable {
    let threadId: String
}

private struct ThreadNameUpdatedParams: Codable {
    let threadId: String
    let name: String?
}

private struct TurnNotificationParams: Codable {
    let threadId: String
    let turn: CodexTurn
}

// MARK: - Errors

public enum CodexAppServerError: Error, LocalizedError {
    case notConnected
    case disconnected
    case rpcError(String)
    case timeout

    public var errorDescription: String? {
        switch self {
        case .notConnected: "Codex app-server is not connected."
        case .disconnected: "Codex app-server connection was lost."
        case .rpcError(let msg): "Codex app-server error: \(msg)"
        case .timeout: "Codex app-server request timed out."
        }
    }
}
