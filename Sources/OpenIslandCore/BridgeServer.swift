import Dispatch
import Darwin
import Foundation

public final class BridgeServer: @unchecked Sendable {
    private struct RegistrationRequestKey: Hashable {
        let sessionID: String
        let requestID: UUID
        let isQuestion: Bool
    }

    private struct RegistrationEvent {
        let event: AgentEvent
        var isBlocking = false
        var resumesAfterOmittedRequest = false
    }

    private struct RegistrationBaseline {
        let session: AgentSession
        let eventIndex: Int
    }

    private struct OutputFrame {
        let data: Data
        let deadline: DispatchTime
        var offset = 0
    }

    private struct OutputQueue {
        private var storage: [OutputFrame?] = []
        private var head = 0
        var isEmpty: Bool { head == storage.count }
        var first: OutputFrame? { isEmpty ? nil : storage[head] }
        subscript(index: Int) -> OutputFrame {
            get { storage[head + index]! }
            set { storage[head + index] = newValue }
        }
        mutating func append(_ frame: OutputFrame) { storage.append(frame) }
        mutating func removeFirst() {
            storage[head] = nil
            head += 1
            if isEmpty {
                storage.removeAll(keepingCapacity: false)
                head = 0
            } else if head >= 256 && head >= storage.count - head {
                storage.removeFirst(head)
                head = 0
            }
        }
    }

    private struct ClientConnection {
        let id: UUID
        let fileDescriptor: Int32
        let readSource: DispatchSourceRead
        var role: BridgeClientRole?
        var buffer = Data()
        var scanCursor = 0
        var hasReadEOF = false
        var awaitingRegistration = true
        var registrationEvents: [RegistrationEvent] = []
        var registrationBytes = 0
        var registrationBaselines: [String: RegistrationBaseline] = [:]
        var blockingRequestIDs = Set<UUID>()
        var blockingRegistrationRequests = Set<RegistrationRequestKey>()
        var registrationRequestIndices: [RegistrationRequestKey: [Int]] = [:]
        var registrationStartedSessionIDs = Set<String>()
        var output = OutputQueue()
        var outputBytes = 0
        var writeSource: DispatchSourceWrite?
        var outputTimer: DispatchSourceTimer?
        let sourceGroup: DispatchGroup
    }

    private struct PendingApproval {
        let clientID: UUID
        let hookEventName: CodexHookEventName
        let session: AgentSession?
    }

    private struct PendingClaudeToolContext {
        let sessionID: String
        let toolUseID: String?
        let toolName: String?
        let toolInput: ClaudeHookJSONValue?
    }

    private struct PendingTaskCreation {
        let sessionID: String
        let tempID: String
    }

    private struct ClaudeTranscriptCursor {
        var transcriptPath: String
        var readOffset: UInt64
        var pendingData = Data()
    }

    private struct PendingClaudeInteraction {
        enum Kind {
            case permission(ClaudeHookPayload)
            case question(ClaudeHookPayload, QuestionPrompt)
        }

        let clientID: UUID
        let kind: Kind
        let session: AgentSession?
    }

    private struct PendingOpenCodeInteraction {
        enum Kind {
            case permission(OpenCodeHookPayload)
            case question(OpenCodeHookPayload)
        }

        let clientID: UUID
        let kind: Kind
        let session: AgentSession?
    }

    private struct Listener {
        let fileDescriptor: Int32
        let acceptSource: DispatchSourceRead
        let socketURL: URL
    }

    private struct PendingCursorInteraction {
        let clientID: UUID
        let payload: CursorHookPayload
    }

    private struct AntigravityReplyRequest: Sendable {
        let token: UUID
        let surface: AntigravitySurface
        let conversationID: String
        let suppliedTranscriptPath: String?
        let expectedPrompt: String?
        let correlation: AntigravityReplyReader.Correlation
    }

    private let socketURL: URL
    private let antigravityHomeDirectory: URL
    private let antigravityReplyPollDelays: [TimeInterval]
    private let onAntigravityReplyPoll: (@Sendable (Int) -> Void)?
    private var pendingAntigravityReplies: [String: UUID] = [:]
    private let queue = DispatchQueue(label: "app.openisland.bridge.server")
    private let queueKey = DispatchSpecificKey<Void>()

    private var listeners: [Listener] = []
    private var clients: [UUID: ClientConnection] = [:]
    private var pendingApprovals: [String: PendingApproval] = [:]
    private var pendingClaudeToolContexts: [String: PendingClaudeToolContext] = [:]
    private var pendingClaudeInteractions: [String: PendingClaudeInteraction] = [:]
    private var pendingOpenCodeInteractions: [String: PendingOpenCodeInteraction] = [:]
    private var pendingCursorInteractions: [String: PendingCursorInteraction] = [:]
    /// Caches Agent tool description from preToolUse for use by the next subagentStart.
    private var pendingAgentDescriptions: [String: String] = [:]
    /// Maps toolUseID → temporary task ID for TaskCreate, so postToolUse can update with real ID.
    private var pendingTaskCreations: [String: PendingTaskCreation] = [:]
    /// Tracks the portion of each live Claude transcript already inspected for
    /// terminal background-agent task notifications.
    private var claudeTranscriptCursors: [String: ClaudeTranscriptCursor] = [:]
    private var stateSnapshot = SessionState()
    /// Local working state: tracks sessions emitted by this server between
    /// snapshot pushes from AppModel. This is NOT a duplicate of AppModel's
    /// state — it only contains sessions created via bridge hooks and is
    /// overwritten whenever AppModel pushes a fresh snapshot.
    private var localState = SessionState()

    public init(
        socketURL: URL = BridgeSocketLocation.defaultURL,
        antigravityHomeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        antigravityReplyPollDelays: [TimeInterval] = [0.15, 0.4, 0.8, 1.5, 3.0, 5.0],
        onAntigravityReplyPoll: (@Sendable (Int) -> Void)? = nil
    ) {
        self.socketURL = socketURL
        self.antigravityHomeDirectory = antigravityHomeDirectory
        self.antigravityReplyPollDelays = antigravityReplyPollDelays
        self.onAntigravityReplyPoll = onAntigravityReplyPoll
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit {
        stop()
    }

    public func start() throws {
        guard listeners.isEmpty else {
            return
        }

        // Primary socket in a stable, user-owned directory.
        let primaryListener = try bindListener(at: socketURL)
        listeners.append(primaryListener)

        // Older hook binaries still use the legacy /tmp path. Only bind it for
        // the default production socket so isolated test/harness servers never
        // steal the running app's legacy listener.
        if socketURL == BridgeSocketLocation.defaultURL,
           let legacyListener = try? bindListener(at: BridgeSocketLocation.legacyURL) {
            listeners.append(legacyListener)
        }
    }

    private func bindListener(at url: URL) throws -> Listener {
        let parentURL = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentURL, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd != -1 else {
            throw BridgeTransportError.systemCallFailed("socket", errno)
        }

        do {
            var reuseAddress: Int32 = 1
            guard setsockopt(
                fd, SOL_SOCKET, SO_REUSEADDR,
                &reuseAddress, socklen_t(MemoryLayout<Int32>.size)
            ) != -1 else {
                throw BridgeTransportError.systemCallFailed("setsockopt", errno)
            }

            try withUnixSocketAddress(path: url.path) { address, length in
                guard bind(fd, address, length) != -1 else {
                    throw BridgeTransportError.systemCallFailed("bind", errno)
                }
            }

            guard listen(fd, 16) != -1 else {
                throw BridgeTransportError.systemCallFailed("listen", errno)
            }

            try makeSocketNonBlocking(fd)
        } catch {
            close(fd)
            try? FileManager.default.removeItem(at: url)
            throw error
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingClients(on: fd)
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()

        return Listener(fileDescriptor: fd, acceptSource: source, socketURL: url)
    }

    public func stop() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopLocked()
        } else {
            queue.sync {
                stopLocked()
            }
        }
    }

    /// Pushes the authoritative session state from AppModel so BridgeServer
    /// can read session data without maintaining its own copy.
    public func updateStateSnapshot(_ snapshot: SessionState) {
        queue.async { [self] in
            stateSnapshot = snapshot
            localState = snapshot
        }
    }

    private func stopLocked() {
        pendingApprovals.removeAll()
        pendingClaudeInteractions.removeAll()
        pendingClaudeToolContexts.removeAll()
        pendingAgentDescriptions.removeAll()
        pendingTaskCreations.removeAll()
        pendingOpenCodeInteractions.removeAll()
        pendingCursorInteractions.removeAll()
        pendingAntigravityReplies.removeAll()

        let activeConnections = Array(clients.values)
        activeConnections.forEach {
            $0.writeSource?.cancel()
            $0.outputTimer?.cancel()
            $0.readSource.cancel()
        }
        clients.removeAll()

        for listener in listeners {
            listener.acceptSource.cancel()
        }
        listeners.removeAll()

        // Do NOT delete socket files here.  start() / bindListener() already
        // clean up stale sockets before binding.  Deleting in stop() causes
        // a race when the old process is being terminated while a new process
        // has already created its socket at the same path.
    }

    private func acceptPendingClients(on listeningFileDescriptor: Int32) {
        while true {
            let clientFileDescriptor = accept(listeningFileDescriptor, nil, nil)

            if clientFileDescriptor == -1 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }

                return
            }

            do {
                try disableSocketSigPipe(clientFileDescriptor)
                try makeSocketNonBlocking(clientFileDescriptor)
                configureClient(fileDescriptor: clientFileDescriptor)
            } catch {
                close(clientFileDescriptor)
            }
        }
    }

    private func configureClient(fileDescriptor: Int32) {
        let clientID = UUID()
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fileDescriptor, queue: queue)

        readSource.setEventHandler { [weak self] in
            self?.readAvailableData(from: clientID)
        }
        let sourceGroup = DispatchGroup()
        sourceGroup.enter()
        // A descriptor must outlive both read and write source cancellation.
        // Only this handler closes it, including when the server is released.
        readSource.setCancelHandler { [queue] in
            sourceGroup.leave()
            sourceGroup.notify(queue: queue) { close(fileDescriptor) }
        }

        clients[clientID] = ClientConnection(
            id: clientID,
            fileDescriptor: fileDescriptor,
            readSource: readSource,
            role: nil,
            sourceGroup: sourceGroup
        )
        readSource.resume()

        markBlockingRegistrationEvents()
        send(.hello(BridgeHello()), to: clientID)
    }

    private func readAvailableData(from clientID: UUID) {
        guard var client = clients[clientID], !client.hasReadEOF else {
            return
        }

        var localBuffer = [UInt8](repeating: 0, count: 8_192)

        while true {
            let bytesRead = read(client.fileDescriptor, &localBuffer, localBuffer.count)

            if bytesRead > 0 {
                client.buffer.append(localBuffer, count: bytesRead)

                do {
                    let envelopes = try BridgeCodec.decodeLines(
                        from: &client.buffer,
                        scanCursor: &client.scanCursor
                    )
                    clients[clientID] = client

                    for envelope in envelopes {
                        if case let .command(command) = envelope {
                            handle(command, from: clientID)
                            markBlockingRegistrationEvents()
                        }
                    }

                    // `handle` can change this client (`registerClient` sets
                    // its role) or remove it. Reload it, so the write-back
                    // below neither drops the role nor revives a removed client.
                    guard let current = clients[clientID] else {
                        return
                    }
                    client = current
                } catch {
                    removeClient(clientID)
                    return
                }

                continue
            }

            if bytesRead == 0 {
                if client.output.isEmpty {
                    removeClient(clientID)
                } else {
                    // A caller can finish writing while still awaiting replies.
                    // Stop reading, then close after queued output drains or
                    // its existing deadline expires.
                    client.hasReadEOF = true
                    client.awaitingRegistration = false
                    clients[clientID] = client
                    client.readSource.cancel()
                }
                return
            }

            if errno == EAGAIN || errno == EWOULDBLOCK {
                clients[clientID] = client
                return
            }

            removeClient(clientID)
            return
        }
    }

    private func handle(_ command: BridgeCommand, from clientID: UUID) {
        if case .registerClient = command {} else {
            clients[clientID]?.awaitingRegistration = false
            clients[clientID]?.registrationEvents.removeAll()
            clients[clientID]?.registrationBytes = 0
            clients[clientID]?.registrationBaselines.removeAll()
            clients[clientID]?.blockingRequestIDs.removeAll()
            clients[clientID]?.blockingRegistrationRequests.removeAll()
            clients[clientID]?.registrationRequestIndices.removeAll()
            clients[clientID]?.registrationStartedSessionIDs.removeAll()
        }
        switch command {
        case let .registerClient(role):
            guard var client = clients[clientID] else {
                return
            }

            let needsCatchUp = client.role != .observer && role == .observer
            let backlog = client.registrationEvents
            let baselines = client.registrationBaselines
            let blockingRequestIDs = client.blockingRequestIDs
            let blockingRequests = client.blockingRegistrationRequests
            client.awaitingRegistration = false
            client.registrationEvents.removeAll()
            client.registrationBytes = 0
            client.registrationBaselines.removeAll()
            client.blockingRequestIDs.removeAll()
            client.blockingRegistrationRequests.removeAll()
            client.registrationRequestIndices.removeAll()
            client.registrationStartedSessionIDs.removeAll()
            client.role = role
            clients[clientID] = client
            if needsCatchUp {
                let restored = replayRegistrationEvents(
                    backlog, baselines: baselines, blockingRequestIDs: blockingRequestIDs,
                    blockingRequests: blockingRequests, to: clientID
                )
                replayPendingInteractions(to: clientID, restored: restored)
            }
            send(.response(.acknowledged), to: clientID)

        case let .requestQuestion(sessionID, prompt):
            guard hasSession(id: sessionID) else {
                send(.response(.acknowledged), to: clientID)
                return
            }

            emit(
                .questionAsked(
                    QuestionAsked(
                        sessionID: sessionID,
                        prompt: prompt,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case let .resolvePermission(sessionID, resolution, requestID):
            guard let requestID, requestID == actionRequestID(sessionID: sessionID, isQuestion: false) else {
                send(.response(.acknowledged), to: clientID)
                return
            }
            if pendingClaudeInteractions[sessionID] != nil {
                resolvePendingClaudeInteraction(sessionID: sessionID, resolution: resolution)
                send(.response(.acknowledged), to: clientID)
                return
            }

            if pendingOpenCodeInteractions[sessionID] != nil {
                resolvePendingOpenCodeInteraction(sessionID: sessionID, resolution: resolution)
                send(.response(.acknowledged), to: clientID)
                return
            }

            if let interaction = pendingCursorInteractions.removeValue(forKey: sessionID) {
                let directive: CursorHookDirective
                let summary: String
                let phase: SessionPhase
                switch resolution {
                case .allowOnce:
                    directive = CursorHookDirective(continue: true, permission: .allow)
                    summary = "Permission approved."
                    phase = .running
                case let .deny(message, _):
                    directive = CursorHookDirective(continue: true, permission: .deny, agentMessage: message)
                    summary = message ?? "Permission denied in Open Island."
                    phase = .completed
                }

                emitResolution(sessionID: sessionID, summary: summary, phase: phase)

                send(.response(.cursorHookDirective(directive)), to: interaction.clientID)
                send(.response(.acknowledged), to: clientID)
                return
            }

            guard let pendingApproval = pendingApprovals[sessionID] else {
                emit(
                    .actionableStateResolved(
                        ActionableStateResolved(
                            sessionID: sessionID,
                            summary: "Permission request is no longer active.",
                            timestamp: .now
                        )
                    )
                )
                send(.response(.acknowledged), to: clientID)
                return
            }

            let approvedSummary = pendingApproval.hookEventName == .permissionRequest
                ? "Permission approved. Codex continued the tool."
                : "Permission approved. Codex continued the command."
            let deniedSummary: String = {
                if case let .deny(message, _) = resolution {
                    return message ?? "Permission denied in Open Island."
                }

                return "Permission denied in Open Island."
            }()

            emitResolution(
                sessionID: sessionID,
                summary: resolution.isApproved ? approvedSummary : deniedSummary,
                phase: resolution.isApproved ? .running : .completed,
                session: pendingApproval.session
            )
            resolvePendingApproval(sessionID: sessionID, resolution: resolution)
            send(.response(.acknowledged), to: clientID)

        case let .answerQuestion(sessionID, response, requestID):
            guard let requestID, requestID == actionRequestID(sessionID: sessionID, isQuestion: true) else {
                send(.response(.acknowledged), to: clientID)
                return
            }
            if pendingClaudeInteractions[sessionID] != nil {
                resolvePendingClaudeQuestion(sessionID: sessionID, response: response)
                send(.response(.acknowledged), to: clientID)
                return
            }

            if pendingOpenCodeInteractions[sessionID] != nil {
                resolvePendingOpenCodeQuestion(sessionID: sessionID, response: response)
                send(.response(.acknowledged), to: clientID)
                return
            }

            guard let prompt = localState.session(id: sessionID)?.questionPrompt else {
                send(.response(.acknowledged), to: clientID)
                return
            }

            let summary = response.displaySummary.isEmpty
                ? "Answered the question."
                : "Answered: \(response.displaySummary)"
            emitResolution(sessionID: sessionID, summary: summary, phase: .running, requestID: prompt.id)
            send(.response(.acknowledged), to: clientID)

        case let .processCodexHook(payload):
            handleCodexHook(payload, from: clientID)

        case let .processClaudeHook(payload):
            handleClaudeHook(payload, from: clientID)

        case let .processOpenCodeHook(payload):
            handleOpenCodeHook(payload, from: clientID)

        case let .processCursorHook(payload):
            handleCursorHook(payload, from: clientID)

        case let .processGeminiHook(payload):
            handleGeminiHook(payload, from: clientID)

        case let .processAntigravityHook(payload):
            handleAntigravityHook(payload)
            send(.response(.acknowledged), to: clientID)

        case let .processGrokHook(payload):
            handleGrokHook(payload, from: clientID)
        case let .processPiHook(payload):
            handlePiHook(payload, from: clientID)
        case let .processHermesHook(payload):
            handleHermesHook(payload, from: clientID)
        }
    }

    private func handleCodexHook(_ payload: CodexHookPayload, from clientID: UUID) {
        if CodexInternalSessionFilter.isInternalReview(transcriptPath: payload.transcriptPath) {
            send(.response(.acknowledged), to: clientID)
            return
        }

        // Filter out Codex.app internal invocations (e.g. conversation title
        // generation).  These fire hooks but have no transcript file — they're
        // ephemeral API calls, not user-facing sessions.
        if payload.terminalApp == "Codex.app",
           (payload.transcriptPath ?? "").isEmpty {
            send(.response(.acknowledged), to: clientID)
            return
        }

        switch payload.hookEventName {
        case .sessionStart:
            let event = AgentEvent.sessionStarted(
                SessionStarted(
                    sessionID: payload.sessionID,
                    title: payload.sessionTitle,
                    tool: .codex,
                    origin: .live,
                    summary: payload.implicitStartSummary,
                    timestamp: .now,
                    jumpTarget: payload.defaultJumpTarget,
                    codexMetadata: payload.defaultCodexMetadata.isEmpty ? nil : payload.defaultCodexMetadata
                )
            )

            emit(event)
            send(.response(.acknowledged), to: clientID)

        case .userPromptSubmit:
            ensureSessionExists(for: payload)
            synchronizeJumpTarget(for: payload)
            synchronizeCodexMetadata(for: payload)
            let prompt = payload.prompt ?? payload.promptPreview ?? "User submitted a prompt to Codex."
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: "Prompt: \(prompt)",
                        phase: .running,
                        timestamp: .now,
                        codexTurnID: payload.turnID,
                        startsNewTurn: true
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .preToolUse:
            ensureSessionExists(for: payload)
            synchronizeJumpTarget(for: payload)
            synchronizeCodexMetadata(for: payload)

            let command = payload.commandPreview ?? "Bash command"

            let approvalEvent = AgentEvent.permissionRequested(
                PermissionRequested(
                    sessionID: payload.sessionID,
                    request: PermissionRequest(
                        title: "Run Bash command",
                        summary: "Codex wants to run a shell command.",
                        affectedPath: payload.commandText ?? command,
                        primaryActionTitle: "Allow",
                        secondaryActionTitle: "Deny"
                    ),
                    timestamp: .now
                )
            )

            emit(approvalEvent)

            pendingApprovals[payload.sessionID] = PendingApproval(
                clientID: clientID,
                hookEventName: .preToolUse,
                session: localState.session(id: payload.sessionID)
            )

        case .permissionRequest:
            ensureSessionExists(for: payload)
            synchronizeJumpTarget(for: payload)
            synchronizeCodexMetadata(for: payload)

            emit(
                .permissionRequested(
                    PermissionRequested(
                        sessionID: payload.sessionID,
                        request: PermissionRequest(
                            title: payload.permissionRequestTitle,
                            summary: payload.permissionRequestSummary,
                            affectedPath: payload.permissionRequestAffectedPath,
                            primaryActionTitle: "Allow",
                            secondaryActionTitle: "Deny",
                            toolName: payload.toolName,
                            toolUseID: payload.toolUseID
                        ),
                        timestamp: .now
                    )
                )
            )

            pendingApprovals[payload.sessionID] = PendingApproval(
                clientID: clientID,
                hookEventName: .permissionRequest,
                session: localState.session(id: payload.sessionID)
            )

        case .postToolUse:
            ensureSessionExists(for: payload)
            synchronizeJumpTarget(for: payload)
            synchronizeCodexMetadata(for: payload)
            let command = payload.commandPreview ?? "Bash command"
            let responsePreview = payload.toolResponsePreview
            let summary = responsePreview.map { "Bash finished: \(command) · \($0)" } ?? "Bash finished: \(command)"

            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: summary,
                        phase: .running,
                        timestamp: .now,
                        codexTurnID: payload.turnID
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .stop:
            ensureSessionExists(for: payload)
            synchronizeJumpTarget(for: payload)
            synchronizeCodexMetadata(for: payload)
            let summary = payload.lastAssistantMessage ?? payload.assistantMessagePreview ?? "Codex completed the turn."

            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: summary,
                        timestamp: .now,
                        codexTurnID: payload.turnID
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)
        }
    }

    private func handleClaudeHook(_ payload: ClaudeHookPayload, from clientID: UUID) {
        // Subagent processes fire their own hooks with agentID set.
        // The parent session already receives SubagentStart/SubagentStop events,
        // so we suppress subagent hooks to avoid creating duplicate sessions.
        if payload.agentID != nil,
           payload.hookEventName != .subagentStart,
           payload.hookEventName != .subagentStop {
            send(.response(.acknowledged), to: clientID)
            return
        }

        reconcileCompletedClaudeSubagents(for: payload)

        // On every event from the parent session, opportunistically clean up
        // subagents whose SubagentStop and task notification were never received.
        cleanUpStaleSubagents(forSession: payload.sessionID)

        switch payload.hookEventName {
        case .sessionStart:
            clearStaleClaudeInteractionIfNeeded(for: payload.sessionID)
            emit(
                .sessionStarted(
                    SessionStarted(
                        sessionID: payload.sessionID,
                        title: payload.sessionTitle,
                        tool: payload.resolvedAgentTool,
                        origin: .live,
                        initialPhase: .completed,
                        summary: payload.implicitStartSummary,
                        timestamp: .now,
                        jumpTarget: payload.defaultJumpTarget,
                        claudeMetadata: payload.defaultClaudeMetadata.isEmpty ? nil : payload.defaultClaudeMetadata,
                        isRemote: payload.remote == true
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .userPromptSubmit:
            clearStaleClaudeInteractionIfNeeded(for: payload.sessionID)
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            synchronizeClaudeMetadata(for: payload)
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.promptPreview.map { "Prompt: \($0)" } ?? payload.implicitStartSummary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .preToolUse:
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            synchronizeClaudeMetadata(for: payload)
            pendingClaudeToolContexts[payload.permissionCorrelationKey] = PendingClaudeToolContext(
                sessionID: payload.sessionID,
                toolUseID: payload.toolUseID,
                toolName: payload.toolName,
                toolInput: payload.toolInput
            )

            // Cache Agent tool description for upcoming subagentStart
            if payload.toolName == "Agent",
               case let .object(obj) = payload.toolInput,
               case let .string(desc) = obj["description"],
               !desc.isEmpty {
                pendingAgentDescriptions[payload.sessionID] = desc
            }

            // Capture task creation/updates from TaskCreate, TaskUpdate tools
            if let toolName = payload.toolName,
               case let .object(obj) = payload.toolInput {
                if toolName == "TaskCreate" {
                    let tempID = updateTask(from: obj, toolName: toolName, sessionID: payload.sessionID)
                    if let tempID, let toolUseID = payload.toolUseID {
                        pendingTaskCreations[toolUseID] = PendingTaskCreation(
                            sessionID: payload.sessionID,
                            tempID: tempID
                        )
                    }
                } else if toolName == "TaskUpdate" {
                    _ = updateTask(from: obj, toolName: toolName, sessionID: payload.sessionID)
                }
            }

            let summary = payload.toolName.map { "Running \($0)" } ?? "Running \(payload.resolvedAgentTool.displayName) tool"
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.toolInputPreview.map { "\(summary): \($0)" } ?? summary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .permissionRequest:
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            synchronizeClaudeMetadata(for: payload)

            if let prompt = payload.questionPrompt {
                emit(
                    .questionAsked(
                        QuestionAsked(
                            sessionID: payload.sessionID,
                            prompt: prompt,
                            timestamp: .now
                        )
                    )
                )

                pendingClaudeInteractions[payload.sessionID] = PendingClaudeInteraction(
                    clientID: clientID,
                    kind: .question(payload, prompt),
                    session: localState.session(id: payload.sessionID)
                )
            } else {
                let suggestions = payload.permissionSuggestions ?? []

                emit(
                    .permissionRequested(
                        PermissionRequested(
                            sessionID: payload.sessionID,
                            request: PermissionRequest(
                                title: payload.permissionRequestTitle,
                                summary: payload.permissionRequestSummary,
                                affectedPath: payload.permissionAffectedPath,
                                primaryActionTitle: "Allow Once",
                                secondaryActionTitle: "Deny",
                                toolName: payload.toolName,
                                toolUseID: claudeToolUseID(for: payload),
                                suggestedUpdates: suggestions
                            ),
                            timestamp: .now
                        )
                    )
                )

                pendingClaudeInteractions[payload.sessionID] = PendingClaudeInteraction(
                    clientID: clientID,
                    kind: .permission(payload),
                    session: localState.session(id: payload.sessionID)
                )
            }

        case .postToolUse:
            clearStaleClaudeInteractionIfNeeded(for: payload.sessionID)
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            synchronizeClaudeMetadata(for: payload)
            pendingClaudeToolContexts.removeValue(forKey: payload.permissionCorrelationKey)

            // After TaskCreate completes, update the temporary ID with the real task_id from the response
            if payload.toolName == "TaskCreate",
               let toolUseID = payload.toolUseID,
               let pending = pendingTaskCreations.removeValue(forKey: toolUseID) {
                replaceTaskID(
                    sessionID: payload.sessionID,
                    tempID: pending.tempID,
                    response: payload.toolResponse
                )
            }

            let summary = {
                if payload.toolName == "AskUserQuestion" {
                    return "\(payload.resolvedAgentTool.displayName) captured your answers."
                }

                if let preview = payload.toolResponsePreview,
                   let toolName = payload.toolName {
                    return "\(toolName) finished: \(preview)"
                }

                if let toolName = payload.toolName {
                    return "\(toolName) finished."
                }

                return payload.implicitStartSummary
            }()

            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: summary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .postToolUseFailure:
            clearStaleClaudeInteractionIfNeeded(for: payload.sessionID)
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            synchronizeClaudeMetadata(for: payload)
            pendingClaudeToolContexts.removeValue(forKey: payload.permissionCorrelationKey)

            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.error ?? "\(payload.resolvedAgentTool.displayName) tool failed.",
                        phase: payload.isInterrupt == true ? .completed : .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .permissionDenied:
            clearStaleClaudeInteractionIfNeeded(for: payload.sessionID)
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            synchronizeClaudeMetadata(for: payload)

            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: payload.error ?? "\(payload.resolvedAgentTool.displayName) permission was denied.",
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .notification:
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            synchronizeClaudeMetadata(for: payload)

            let currentPhase = localState.session(id: payload.sessionID)?.phase ?? .completed
            let notificationPhase: SessionPhase
            if payload.isIdleNotification {
                notificationPhase = .completed
            } else {
                // Notifications are informational — never escalate phase to running.
                notificationPhase = currentPhase
            }

            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.notificationPreview ?? payload.implicitStartSummary,
                        phase: notificationPhase,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .stop:
            clearStaleClaudeInteractionIfNeeded(for: payload.sessionID)
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            synchronizeClaudeMetadata(for: payload)

            // Turn is complete — all subagents from this turn must be finished.
            clearAllActiveSubagents(fromSession: payload.sessionID)
            dropPendingClaudeContexts(forSession: payload.sessionID)

            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: payload.lastAssistantMessage ?? payload.assistantMessagePreview ?? "\(payload.resolvedAgentTool.displayName) completed the turn.",
                        timestamp: .now,
                        isInterrupt: payload.isInterrupt
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .stopFailure:
            clearStaleClaudeInteractionIfNeeded(for: payload.sessionID)
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            synchronizeClaudeMetadata(for: payload)

            // Turn failed — all subagents from this turn must be finished.
            clearAllActiveSubagents(fromSession: payload.sessionID)
            dropPendingClaudeContexts(forSession: payload.sessionID)

            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: payload.error ?? payload.lastAssistantMessage ?? payload.assistantMessagePreview ?? "\(payload.resolvedAgentTool.displayName) failed to finish the turn.",
                        timestamp: .now,
                        isInterrupt: payload.isInterrupt
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .subagentStart:
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            synchronizeClaudeMetadata(for: payload)

            if let agentID = payload.agentID {
                let desc = pendingAgentDescriptions.removeValue(forKey: payload.sessionID)
                addSubagent(
                    ClaudeSubagentInfo(
                        agentID: agentID,
                        agentType: payload.agentType,
                        taskDescription: desc,
                        startedAt: .now
                    ),
                    toSession: payload.sessionID
                )
            }

            let summary = payload.agentType.map { "Started \($0) subagent." } ?? "Started \(payload.resolvedAgentTool.displayName) subagent."
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: summary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .subagentStop:
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            let sessionWasAlreadyCompleted = localState.session(id: payload.sessionID)?.phase == .completed
            if !sessionWasAlreadyCompleted {
                synchronizeClaudeMetadata(for: payload)
            }

            if let agentID = payload.agentID {
                removeSubagent(agentID: agentID, fromSession: payload.sessionID)
            }

            if sessionWasAlreadyCompleted {
                send(.response(.acknowledged), to: clientID)
                return
            }

            let summary = payload.lastAssistantMessage ?? payload.assistantMessagePreview
                ?? payload.agentType.map { "Finished \($0) subagent." }
                ?? "Finished \(payload.resolvedAgentTool.displayName) subagent."
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: summary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .preCompact:
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            synchronizeClaudeMetadata(for: payload)

            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: "\(payload.resolvedAgentTool.displayName) is compacting the conversation.",
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .sessionEnd:
            clearStaleClaudeInteractionIfNeeded(for: payload.sessionID)
            ensureClaudeSessionExists(for: payload)
            synchronizeClaudeJumpTarget(for: payload)
            synchronizeClaudeMetadata(for: payload)

            // Session is ending — clean up any lingering subagents.
            clearAllActiveSubagents(fromSession: payload.sessionID)
            dropPendingClaudeContexts(forSession: payload.sessionID)

            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: "\(payload.resolvedAgentTool.displayName) session ended.",
                        timestamp: .now,
                        isInterrupt: true,
                        isSessionEnd: true
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)
        }
    }

    private func handleOpenCodeHook(_ payload: OpenCodeHookPayload, from clientID: UUID) {
        switch payload.hookEventName {
        case .sessionStart:
            clearStaleOpenCodeInteractionIfNeeded(for: payload.sessionID)
            if hasSession(id: payload.sessionID) {
                synchronizeOpenCodeJumpTarget(for: payload)
                synchronizeOpenCodeMetadata(for: payload)
                emit(
                    .activityUpdated(
                        SessionActivityUpdated(
                            sessionID: payload.sessionID,
                            summary: payload.implicitStartSummary,
                            phase: .running,
                            timestamp: .now
                        )
                    )
                )
                send(.response(.acknowledged), to: clientID)
                return
            }
            emit(
                .sessionStarted(
                    SessionStarted(
                        sessionID: payload.sessionID,
                        title: payload.sessionTitle,
                        tool: .openCode,
                        origin: .live,
                        initialPhase: .running,
                        summary: payload.implicitStartSummary,
                        timestamp: .now,
                        jumpTarget: openCodeJumpTarget(for: payload),
                        openCodeMetadata: payload.defaultOpenCodeMetadata.isEmpty ? nil : payload.defaultOpenCodeMetadata
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .userPromptSubmit:
            clearStaleOpenCodeInteractionIfNeeded(for: payload.sessionID)
            ensureOpenCodeSessionExists(for: payload)
            synchronizeOpenCodeJumpTarget(for: payload)
            synchronizeOpenCodeMetadata(for: payload)
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.promptPreview.map { "Prompt: \($0)" } ?? payload.implicitStartSummary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .preToolUse:
            clearStaleOpenCodeInteractionIfNeeded(for: payload.sessionID)
            ensureOpenCodeSessionExists(for: payload)
            synchronizeOpenCodeJumpTarget(for: payload)
            synchronizeOpenCodeMetadata(for: payload)
            let summary = payload.toolName.map { "Running \($0)" } ?? "Running OpenCode tool"
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.toolInputPreview.map { "\(summary): \($0)" } ?? summary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .postToolUse:
            clearStaleOpenCodeInteractionIfNeeded(for: payload.sessionID)
            ensureOpenCodeSessionExists(for: payload)
            synchronizeOpenCodeJumpTarget(for: payload)
            synchronizeOpenCodeMetadata(for: payload)
            let summary = payload.toolName.map { "\($0) finished." } ?? "OpenCode tool finished."
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: summary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .permissionRequest:
            ensureOpenCodeSessionExists(for: payload)
            synchronizeOpenCodeJumpTarget(for: payload)
            synchronizeOpenCodeMetadata(for: payload)

            emit(
                .permissionRequested(
                    PermissionRequested(
                        sessionID: payload.sessionID,
                        request: PermissionRequest(
                            title: payload.permissionTitle ?? payload.toolName.map { "Allow \($0)" } ?? "Allow OpenCode tool",
                            summary: payload.permissionDescription ?? "OpenCode needs permission to continue.",
                            affectedPath: payload.toolInputPreview ?? payload.cwd,
                            primaryActionTitle: "Allow",
                            secondaryActionTitle: "Deny",
                            toolName: payload.toolName
                        ),
                        timestamp: .now
                    )
                )
            )

            pendingOpenCodeInteractions[payload.sessionID] = PendingOpenCodeInteraction(
                clientID: clientID,
                kind: .permission(payload),
                session: localState.session(id: payload.sessionID)
            )

        case .questionAsked:
            ensureOpenCodeSessionExists(for: payload)
            synchronizeOpenCodeJumpTarget(for: payload)
            synchronizeOpenCodeMetadata(for: payload)

            emit(
                .questionAsked(
                    QuestionAsked(
                        sessionID: payload.sessionID,
                        prompt: payload.questionPrompt,
                        timestamp: .now
                    )
                )
            )

            pendingOpenCodeInteractions[payload.sessionID] = PendingOpenCodeInteraction(
                clientID: clientID,
                kind: .question(payload),
                session: localState.session(id: payload.sessionID)
            )

        case .stop:
            clearStaleOpenCodeInteractionIfNeeded(for: payload.sessionID)
            ensureOpenCodeSessionExists(for: payload)
            synchronizeOpenCodeJumpTarget(for: payload)
            synchronizeOpenCodeMetadata(for: payload)
            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: payload.lastAssistantMessage ?? payload.assistantMessagePreview ?? "OpenCode completed the turn.",
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .sessionEnd:
            clearStaleOpenCodeInteractionIfNeeded(for: payload.sessionID)
            ensureOpenCodeSessionExists(for: payload)
            synchronizeOpenCodeJumpTarget(for: payload)
            synchronizeOpenCodeMetadata(for: payload)
            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: "OpenCode session ended.",
                        timestamp: .now,
                        isInterrupt: true,
                        isSessionEnd: true
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)
        }
    }

    private func handlePiHook(_ payload: PiHookPayload, from clientID: UUID) {
        let displayName = payload.agent.tool.displayName

        switch payload.hookEventName {
        case .sessionStart:
            emit(
                .sessionStarted(
                    piSessionStarted(for: payload, initialPhase: .completed)
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .heartbeat:
            if localState.session(id: payload.sessionID)?.isSessionEnded == true {
                send(.response(.acknowledged), to: clientID)
                return
            }
            ensurePiSessionExists(for: payload, initialPhase: .completed)
            emit(
                .sessionHeartbeat(
                    SessionHeartbeat(
                        sessionID: payload.sessionID,
                        timestamp: .now,
                        recoverySession: piSessionStarted(
                            for: payload,
                            initialPhase: .completed
                        )
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .userPromptSubmit:
            ensurePiSessionExists(for: payload)
            synchronizePiJumpTarget(for: payload)
            synchronizePiMetadata(for: payload)
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.promptPreview.map { "Prompt: \($0)" } ?? payload.implicitStartSummary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .preToolUse:
            ensurePiSessionExists(for: payload)
            synchronizePiJumpTarget(for: payload)
            synchronizePiMetadata(for: payload)
            let summary = payload.toolName.map { "Running \($0)" } ?? "Running \(displayName) tool"
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.toolInputPreview.map { "\(summary): \($0)" } ?? summary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .postToolUse:
            ensurePiSessionExists(for: payload)
            synchronizePiJumpTarget(for: payload)
            synchronizePiMetadata(for: payload)
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.toolName.map { "\($0) finished." } ?? "\(displayName) tool finished.",
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .stop:
            ensurePiSessionExists(for: payload)
            synchronizePiJumpTarget(for: payload)
            synchronizePiMetadata(for: payload)
            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: payload.assistantMessagePreview
                            ?? "\(displayName) completed the turn.",
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .sessionEnd:
            ensurePiSessionExists(for: payload)
            synchronizePiJumpTarget(for: payload)
            synchronizePiMetadata(for: payload)
            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: "\(displayName) session ended.",
                        timestamp: .now,
                        isInterrupt: true,
                        isSessionEnd: true
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)
        }
    }

    /// Dispatches a Cursor hook payload to the appropriate handler based on
    /// the hook event name, managing session lifecycle, metadata, and
    /// permission directives.
    private func handleCursorHook(_ payload: CursorHookPayload, from clientID: UUID) {
        switch payload.hookEventName {
        case .beforeSubmitPrompt:
            clearStaleCursorInteractionIfNeeded(for: payload.sessionID)
            ensureCursorSessionExists(for: payload)
            synchronizeCursorJumpTarget(for: payload)
            synchronizeCursorMetadata(for: payload)
            let promptSummary = payload.promptPreview
                ?? localState.session(id: payload.sessionID)?.cursorMetadata?.initialUserPrompt
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: promptSummary.map { "Prompt: \($0)" } ?? payload.implicitStartSummary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .beforeShellExecution:
            clearStaleCursorInteractionIfNeeded(for: payload.sessionID)
            ensureCursorSessionExists(for: payload)
            synchronizeCursorJumpTarget(for: payload)
            synchronizeCursorMetadata(for: payload)
            let shellSummary = payload.commandPreview.map { "Running: \($0)" } ?? "Running shell command"
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: shellSummary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.cursorHookDirective(CursorHookDirective(permission: .allow))), to: clientID)

        case .beforeMCPExecution:
            clearStaleCursorInteractionIfNeeded(for: payload.sessionID)
            ensureCursorSessionExists(for: payload)
            synchronizeCursorJumpTarget(for: payload)
            synchronizeCursorMetadata(for: payload)
            let mcpSummary = payload.toolName.map { "Calling \($0)" } ?? "Calling MCP tool"
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: mcpSummary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.cursorHookDirective(CursorHookDirective(permission: .allow))), to: clientID)

        case .beforeReadFile:
            clearStaleCursorInteractionIfNeeded(for: payload.sessionID)
            ensureCursorSessionExists(for: payload)
            synchronizeCursorJumpTarget(for: payload)
            synchronizeCursorMetadata(for: payload)
            let summary = payload.filePath.map { "Reading \($0)" } ?? "Reading a file"
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: summary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .afterFileEdit:
            clearStaleCursorInteractionIfNeeded(for: payload.sessionID)
            ensureCursorSessionExists(for: payload)
            synchronizeCursorJumpTarget(for: payload)
            synchronizeCursorMetadata(for: payload)
            let summary = payload.filePath.map { "Edited \($0)" } ?? "Cursor edited a file"
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: summary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .stop:
            clearStaleCursorInteractionIfNeeded(for: payload.sessionID)
            ensureCursorSessionExists(for: payload)
            synchronizeCursorJumpTarget(for: payload)
            synchronizeCursorMetadata(for: payload)
            let stopSummary: String
            switch payload.status {
            case "error":
                stopSummary = "Cursor encountered an error."
            case "aborted":
                stopSummary = "Cursor task was aborted."
            default:
                stopSummary = "Cursor completed the turn."
            }
            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: stopSummary,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)
        }
    }

    private func handleAntigravityHook(_ payload: AntigravityHookPayload) {
        let id = payload.sessionID
        let session = localState.session(id: id)
        let now = Date.now
        let previous = session?.antigravityMetadata
        var turn = previous?.turn ?? AntigravityTurnState()
        let isUnstartedSessionPlaceholder = turn.completedAt == nil
            && session?.summary.hasPrefix("Started Antigravity session") == true
        let completedCard = session?.phase == .completed
            && session?.isSessionEnded != true
            && session?.summary != AntigravityRuntime.disconnectedSummary
            && !isUnstartedSessionPlaceholder
        if completedCard, turn.completedAt == nil {
            turn.completedAt = session?.updatedAt
        }
        if completedCard, turn.completedPrompt == nil {
            turn.completedPrompt = previous?.lastUserPrompt
        }

        var metadata = payload.metadata ?? AntigravitySessionMetadata(surface: payload.surface)
        let incomingPrompt = metadata.lastUserPrompt
        let promptChanged = incomingPrompt.map { newPrompt in
            previous?.lastUserPrompt.map { $0 != newPrompt } ?? false
        } ?? false

        switch payload.event {
        case .sessionStart:
            pendingAntigravityReplies.removeValue(forKey: id)
            metadata.lastUserPrompt = incomingPrompt ?? previous?.lastUserPrompt
            metadata.currentTool = nil
            metadata.currentToolInputPreview = nil
            metadata.lastAssistantMessage = nil
            metadata.lastAssistantMessageBody = nil
            metadata.turn = turn
            emit(.sessionStarted(SessionStarted(
                sessionID: id,
                title: payload.workspaceName,
                tool: .antigravity,
                origin: .live,
                initialPhase: .completed,
                summary: "Started Antigravity session in \(payload.workspaceName).",
                timestamp: now,
                jumpTarget: payload.jumpTarget,
                antigravityMetadata: metadata
            )))

        case .postInvocation:
            if session == nil || session?.isSessionEnded == true {
                turn.startedAt = now
                metadata.lastUserPrompt = incomingPrompt ?? previous?.lastUserPrompt
                metadata.turn = turn
                emit(.sessionStarted(SessionStarted(
                    sessionID: id,
                    title: payload.workspaceName,
                    tool: .antigravity,
                    origin: .live,
                    initialPhase: .running,
                    summary: AntigravityRuntime.workingSummary,
                    timestamp: now,
                    jumpTarget: payload.jumpTarget,
                    antigravityMetadata: metadata
                )))
            } else {
                synchronizeAntigravityJumpTarget(payload, session: session, at: now)
            }

        case .preInvocation:
            pendingAntigravityReplies.removeValue(forKey: id)
            if completedCard || session == nil || session?.isSessionEnded == true || promptChanged || turn.startedAt == nil {
                turn.startedAt = now
                turn.activeExecutionNumber = nil
                turn.firstReplyStepIndex = nil
            }
            turn.activeExecutionNumber = payload.executionNumber ?? turn.activeExecutionNumber
            turn.firstReplyStepIndex = turn.firstReplyStepIndex ?? payload.firstReplyStepIndex

            metadata.lastUserPrompt = incomingPrompt ?? previous?.lastUserPrompt
            metadata.lastAssistantMessage = nil
            metadata.lastAssistantMessageBody = nil
            metadata.currentTool = nil
            metadata.currentToolInputPreview = nil
            metadata.turn = turn

            if session == nil || session?.isSessionEnded == true {
                emit(.sessionStarted(SessionStarted(
                    sessionID: id,
                    title: payload.workspaceName,
                    tool: .antigravity,
                    origin: .live,
                    initialPhase: .running,
                    summary: AntigravityRuntime.workingSummary,
                    timestamp: now,
                    jumpTarget: payload.jumpTarget,
                    antigravityMetadata: metadata
                )))
            } else {
                synchronizeAntigravityJumpTarget(payload, session: session, at: now)
                if session?.phase == .waitingForAnswer {
                    emit(.actionableStateResolved(ActionableStateResolved(
                        sessionID: id,
                        summary: AntigravityRuntime.workingSummary,
                        timestamp: now
                    )))
                }
                emit(.activityUpdated(SessionActivityUpdated(
                    sessionID: id,
                    summary: AntigravityRuntime.workingSummary,
                    phase: .running,
                    timestamp: now,
                    antigravityMetadata: metadata
                )))
            }

        case .preToolUse:
            pendingAntigravityReplies.removeValue(forKey: id)
            if completedCard || session == nil || session?.isSessionEnded == true || promptChanged || turn.startedAt == nil {
                turn.startedAt = now
                turn.activeExecutionNumber = nil
                turn.firstReplyStepIndex = nil
            }
            turn.activeExecutionNumber = payload.executionNumber ?? turn.activeExecutionNumber

            metadata.lastUserPrompt = incomingPrompt ?? previous?.lastUserPrompt
            metadata.lastAssistantMessage = nil
            metadata.lastAssistantMessageBody = nil
            metadata.turn = turn

            let questionPrompt = payload.hitlQuestionPrompt
            let summary = questionPrompt?.title
                ?? payload.toolName.map { "Running \($0)" }
                ?? AntigravityRuntime.workingSummary

            if session == nil || session?.isSessionEnded == true {
                emit(.sessionStarted(SessionStarted(
                    sessionID: id,
                    title: payload.workspaceName,
                    tool: .antigravity,
                    origin: .live,
                    initialPhase: questionPrompt != nil ? .waitingForAnswer : .running,
                    summary: summary,
                    timestamp: now,
                    jumpTarget: payload.jumpTarget,
                    antigravityMetadata: metadata
                )))
            } else {
                synchronizeAntigravityJumpTarget(payload, session: session, at: now)
                if questionPrompt == nil, session?.phase == .waitingForAnswer {
                    emit(.actionableStateResolved(ActionableStateResolved(
                        sessionID: id,
                        summary: summary,
                        timestamp: now
                    )))
                }
                emit(.activityUpdated(SessionActivityUpdated(
                    sessionID: id,
                    summary: summary,
                    phase: questionPrompt != nil ? .waitingForAnswer : .running,
                    timestamp: now,
                    antigravityMetadata: metadata
                )))
            }

            if let questionPrompt {
                emit(.questionAsked(QuestionAsked(
                    sessionID: id,
                    prompt: questionPrompt,
                    timestamp: now
                )))
            }

        case .postToolUse:
            guard let existing = session, !existing.isSessionEnded else { return }
            synchronizeAntigravityJumpTarget(payload, session: existing, at: now)
            metadata.lastUserPrompt = incomingPrompt ?? previous?.lastUserPrompt
            metadata.currentTool = nil
            metadata.currentToolInputPreview = nil
            metadata.lastAssistantMessage = previous?.lastAssistantMessage
            metadata.lastAssistantMessageBody = previous?.lastAssistantMessageBody
            metadata.turn = turn

            if existing.phase == .waitingForAnswer {
                emit(.actionableStateResolved(ActionableStateResolved(
                    sessionID: id,
                    summary: AntigravityRuntime.workingSummary,
                    timestamp: now
                )))
            }
            if existing.phase != .completed {
                let summary = payload.errorMessage.map { "Tool failed: \($0)" }
                    ?? AntigravityRuntime.workingSummary
                emit(.activityUpdated(SessionActivityUpdated(
                    sessionID: id,
                    summary: summary,
                    phase: .running,
                    timestamp: now,
                    antigravityMetadata: metadata
                )))
            }

        case .stop:
            guard payload.fullyIdle != nil || payload.hasExplicitTerminalFailure,
                  antigravityStopMatchesTurn(
                      payload,
                      turn: turn,
                      completedCard: completedCard,
                      currentPrompt: previous?.lastUserPrompt,
                      incomingPrompt: incomingPrompt
                  ) else {
                return
            }

            let finished = payload.fullyIdle == true
                || (payload.fullyIdle == nil && payload.hasExplicitTerminalFailure)

            if !finished {
                // Record turn evidence when a background-work Stop resumes a
                // restored or missed-start card so the subsequent idle Stop matches.
                if completedCard || session == nil || session?.isSessionEnded == true || promptChanged || turn.startedAt == nil {
                    turn.startedAt = now
                    turn.firstReplyStepIndex = nil
                    if promptChanged || completedCard {
                        turn.activeExecutionNumber = nil
                    }
                }
                if let execution = payload.executionNumber {
                    turn.activeExecutionNumber = execution
                }
            }

            metadata.lastUserPrompt = incomingPrompt ?? previous?.lastUserPrompt
            metadata.currentTool = nil
            metadata.currentToolInputPreview = nil
            metadata.lastAssistantMessage = nil
            metadata.lastAssistantMessageBody = nil
            metadata.turn = turn

            if session == nil || session?.isSessionEnded == true {
                emit(.sessionStarted(SessionStarted(
                    sessionID: id,
                    title: payload.workspaceName,
                    tool: .antigravity,
                    origin: .live,
                    initialPhase: .running,
                    summary: finished ? AntigravityRuntime.workingSummary : AntigravityRuntime.backgroundWorkSummary,
                    timestamp: now,
                    jumpTarget: payload.jumpTarget,
                    antigravityMetadata: metadata
                )))
            } else {
                synchronizeAntigravityJumpTarget(payload, session: session, at: now)
                if !finished {
                    if session?.phase == .waitingForAnswer {
                        emit(.actionableStateResolved(ActionableStateResolved(
                            sessionID: id,
                            summary: AntigravityRuntime.backgroundWorkSummary,
                            timestamp: now
                        )))
                    }
                    emit(.activityUpdated(SessionActivityUpdated(
                        sessionID: id,
                        summary: AntigravityRuntime.backgroundWorkSummary,
                        phase: .running,
                        timestamp: now,
                        antigravityMetadata: metadata
                    )))
                }
            }

            if finished {
                pendingAntigravityReplies.removeValue(forKey: id)
                let completionID = UUID()
                let hasTurnHistory = turn.startedAt != nil
                    || turn.firstReplyStepIndex != nil
                    || turn.completedAt != nil
                    || turn.confirmedReplyStepIndex != nil

                var immediateReply: AntigravityReplyReader.Reply?
                var baseline: AntigravityReplyReader.ReadResult = .unreadable

                if payload.canReadCompletedReply {
                    let initialRead = AntigravityReplyReader.read(
                        homeDirectory: antigravityHomeDirectory,
                        surface: payload.surface,
                        conversationID: payload.conversationID,
                        suppliedTranscriptPath: metadata.transcriptPath ?? previous?.transcriptPath,
                        expectedPrompt: metadata.lastUserPrompt,
                        startedAt: turn.startedAt
                    )
                    if hasTurnHistory {
                        let immediateCorrelation = AntigravityReplyReader.Correlation(
                            startedAt: turn.startedAt,
                            firstReplyStepIndex: turn.firstReplyStepIndex,
                            previousCompletion: turn.completedAt,
                            lastConfirmedReplyStepIndex: turn.confirmedReplyStepIndex,
                            previousTurnHadReply: turn.completedReplyStepIndex != nil,
                            baseline: .unreadable
                        )
                        if case let .reply(candidate) = initialRead,
                           immediateCorrelation.accepts(candidate) {
                            immediateReply = candidate
                        }
                    } else {
                        baseline = initialRead
                    }
                }

                completeAntigravityTurn(
                    payload,
                    metadata: metadata,
                    immediateReply: immediateReply,
                    completionID: completionID,
                    at: now
                )

                if payload.canReadCompletedReply, immediateReply == nil {
                    scheduleAntigravityReply(
                        for: payload,
                        transcriptPath: metadata.transcriptPath ?? previous?.transcriptPath,
                        expectedPrompt: metadata.lastUserPrompt,
                        turn: turn,
                        baseline: baseline,
                        completionID: completionID
                    )
                }
            }
        }
    }

    private func antigravityStopMatchesTurn(
        _ payload: AntigravityHookPayload,
        turn: AntigravityTurnState,
        completedCard: Bool,
        currentPrompt: String?,
        incomingPrompt: String?
    ) -> Bool {
        let promptDiffersFromActive = turn.startedAt != nil
            && incomingPrompt != nil
            && currentPrompt != nil
            && incomingPrompt != currentPrompt

        if promptDiffersFromActive {
            // Never let a Stop for an earlier turn hijack a positively identified active execution.
            if let active = turn.activeExecutionNumber {
                guard let incoming = payload.executionNumber, incoming == active else {
                    return false
                }
            }
            // Reject a stale replay from the previously completed prompt unless
            // a strictly higher execution number proves a newer turn completed.
            if let completed = turn.completedExecutionNumber {
                guard let incoming = payload.executionNumber, incoming > completed else {
                    return false
                }
                return true
            }
            if let completedPrompt = turn.completedPrompt, incomingPrompt == completedPrompt {
                return false
            }
            return payload.executionNumber != nil
        }

        let matchesNewPrompt = incomingPrompt.map { prompt in
            guard let completedPrompt = turn.completedPrompt, prompt != completedPrompt else {
                return false
            }
            return turn.startedAt != nil && prompt == currentPrompt
        } ?? false

        if let active = turn.activeExecutionNumber, let incoming = payload.executionNumber {
            guard active == incoming else { return false }
            return turn.completedExecutionNumber != incoming || matchesNewPrompt || incoming == 0
        }

        // Antigravity resets `executionNum` to 0 at the start of every new user turn
        // (only incrementing on Stop-hook continuations within the same turn). Once a
        // live turn has been opened via PreInvocation/PreToolUse (`!completedCard` and
        // `turn.startedAt != nil`) and its prompt matches, accept `executionNum == 0`
        // or omitted execution numbers even when the user repeats the same prompt.
        if !completedCard, turn.startedAt != nil, turn.activeExecutionNumber == nil {
            if let incoming = payload.executionNumber {
                if incoming == 0 {
                    return true
                }
                if let completed = turn.completedExecutionNumber {
                    return incoming > completed || (incoming == completed && matchesNewPrompt)
                }
                return true
            }
            return true
        }

        if let incoming = payload.executionNumber, let completed = turn.completedExecutionNumber {
            return incoming > completed || (incoming == completed && matchesNewPrompt)
        }

        if completedCard {
            // A Stop without an execution number can still identify a new turn
            // whose start hook was missed when its prompt differs from the last completed card.
            return incomingPrompt.map { $0 != turn.completedPrompt } == true && turn.completedPrompt != nil
        }

        if turn.completedAt != nil {
            return matchesNewPrompt
        }
        return true
    }

    private func synchronizeAntigravityJumpTarget(
        _ payload: AntigravityHookPayload,
        session: AgentSession?,
        at timestamp: Date
    ) {
        guard let existingSession = session else { return }
        let merged: JumpTarget
        if payload.surface == .desktop,
           existingSession.jumpTarget?.terminalApp != AntigravityRuntime.desktopAppName {
            merged = payload.jumpTarget
        } else {
            merged = Self.mergeJumpTargetPreservingExistingResolvedFields(
                incoming: payload.jumpTarget,
                existing: existingSession.jumpTarget
            )
        }
        guard existingSession.jumpTarget != merged else { return }
        emit(.jumpTargetUpdated(JumpTargetUpdated(
            sessionID: payload.sessionID,
            jumpTarget: merged,
            timestamp: timestamp
        )))
    }

    private func completeAntigravityTurn(
        _ payload: AntigravityHookPayload,
        metadata: AntigravitySessionMetadata,
        immediateReply: AntigravityReplyReader.Reply?,
        completionID: UUID,
        at timestamp: Date
    ) {
        var completed = metadata
        var turn = completed.turn ?? AntigravityTurnState()
        let preservedStep = turn.confirmedReplyStepIndex
        turn.startedAt = nil
        turn.firstReplyStepIndex = nil
        turn.completedAt = timestamp
        turn.completedTurnID = completionID
        turn.completedExecutionNumber = payload.executionNumber
            ?? turn.activeExecutionNumber
            ?? turn.completedExecutionNumber
        turn.activeExecutionNumber = nil
        turn.completedPrompt = completed.lastUserPrompt
        if let immediateReply {
            completed.lastAssistantMessage = immediateReply.preview
            completed.lastAssistantMessageBody = immediateReply.body
            turn.completedReplyStepIndex = immediateReply.stepIndex
            turn.lastConfirmedReplyStepIndex = immediateReply.stepIndex ?? preservedStep
        } else {
            turn.completedReplyStepIndex = nil
            turn.lastConfirmedReplyStepIndex = preservedStep
        }
        completed.turn = turn
        emit(.sessionCompleted(SessionCompleted(
            sessionID: payload.sessionID,
            summary: payload.completionSummary,
            timestamp: timestamp,
            isInterrupt: payload.isUserCanceled ? true : nil,
            antigravityMetadata: completed
        )))
    }

    private func scheduleAntigravityReply(
        for payload: AntigravityHookPayload,
        transcriptPath: String?,
        expectedPrompt: String?,
        turn: AntigravityTurnState,
        baseline: AntigravityReplyReader.ReadResult,
        completionID: UUID
    ) {
        let correlation = AntigravityReplyReader.Correlation(
            startedAt: turn.startedAt,
            firstReplyStepIndex: turn.firstReplyStepIndex,
            previousCompletion: turn.completedAt,
            lastConfirmedReplyStepIndex: turn.confirmedReplyStepIndex,
            previousTurnHadReply: turn.completedReplyStepIndex != nil,
            baseline: baseline
        )
        let request = AntigravityReplyRequest(
            token: completionID,
            surface: payload.surface,
            conversationID: payload.conversationID,
            suppliedTranscriptPath: transcriptPath,
            expectedPrompt: expectedPrompt,
            correlation: correlation
        )
        pendingAntigravityReplies[payload.sessionID] = request.token
        refreshAntigravityReply(
            request,
            sessionID: payload.sessionID,
            attempt: 1,
            delays: antigravityReplyPollDelays[...]
        )
    }

    private func refreshAntigravityReply(
        _ request: AntigravityReplyRequest,
        sessionID id: String,
        attempt: Int,
        delays: ArraySlice<TimeInterval>
    ) {
        guard let delay = delays.first else {
            pendingAntigravityReplies.removeValue(forKey: id)
            return
        }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.pendingAntigravityReplies[id] == request.token else { return }
            guard let session = self.localState.session(id: id),
                  !session.isSessionEnded,
                  session.phase == .completed,
                  var turn = session.antigravityMetadata?.turn,
                  turn.completedTurnID == request.token else {
                self.pendingAntigravityReplies.removeValue(forKey: id)
                return
            }

            let readResult = AntigravityReplyReader.read(
                homeDirectory: self.antigravityHomeDirectory,
                surface: request.surface,
                conversationID: request.conversationID,
                suppliedTranscriptPath: request.suppliedTranscriptPath,
                expectedPrompt: request.expectedPrompt,
                startedAt: request.correlation.startedAt
            )
            self.onAntigravityReplyPoll?(attempt)

            guard case let .reply(reply) = readResult,
                  request.correlation.accepts(reply) else {
                self.refreshAntigravityReply(
                    request,
                    sessionID: id,
                    attempt: attempt + 1,
                    delays: delays.dropFirst()
                )
                return
            }

            self.pendingAntigravityReplies.removeValue(forKey: id)
            if let step = reply.stepIndex {
                turn.completedReplyStepIndex = step
                turn.lastConfirmedReplyStepIndex = step
            }
            var metadata = AntigravitySessionMetadata(
                lastAssistantMessage: reply.preview,
                lastAssistantMessageBody: reply.body
            )
            metadata.turn = turn
            self.emit(.activityUpdated(SessionActivityUpdated(
                sessionID: id,
                summary: session.summary,
                phase: .completed,
                timestamp: session.updatedAt,
                antigravityMetadata: metadata
            )))
        }
    }

    private func handleGrokHook(_ payload: GrokHookPayload, from clientID: UUID) {
        // SessionStart always re-opens; every other event ignores ended sessions
        // so late hooks cannot rewrite phase/summary after SessionEnd.
        if payload.hookEventName != .sessionStart,
           localState.session(id: payload.sessionID)?.isSessionEnded == true {
            send(.response(.acknowledged), to: clientID)
            return
        }

        switch payload.hookEventName {
        case .sessionStart:
            emit(
                .sessionStarted(
                    SessionStarted(
                        sessionID: payload.sessionID,
                        title: payload.sessionTitle,
                        tool: .grokBuild,
                        origin: .live,
                        initialPhase: .completed,
                        summary: payload.implicitSummary,
                        timestamp: .now,
                        jumpTarget: payload.defaultJumpTarget
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .userPromptSubmit:
            ensureGrokSessionExists(for: payload)
            synchronizeGrokJumpTarget(for: payload)
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .preToolUse:
            ensureGrokSessionExists(for: payload)
            synchronizeGrokJumpTarget(for: payload)
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            // Fire-and-forget: Grok fails open without a decision on stdout.
            send(.response(.acknowledged), to: clientID)

        // PermissionDenied fires for both a user Reject (a StopCancelled with
        // permission_rejected follows) and a configured PolicyDeny rule (the
        // model is told the tool was skipped and keeps working), so it must
        // not settle the turn on its own.
        case .postToolUse, .subagentStart, .subagentStop, .preCompact, .postCompact, .permissionDenied:
            ensureGrokSessionExists(for: payload)
            synchronizeGrokJumpTarget(for: payload)
            let currentPhase = localState.session(id: payload.sessionID)?.phase ?? .running
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        phase: currentPhase == .completed ? .completed : .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .notification:
            ensureGrokSessionExists(for: payload)
            synchronizeGrokJumpTarget(for: payload)
            let currentPhase = localState.session(id: payload.sessionID)?.phase ?? .running
            if payload.isIdlePromptNotification {
                // `idle_prompt` is Grok's backstop for turns that reported none
                // of the Stop-family events: settle a still-running session.
                // Once already completed, leave the Stop summary untouched.
                if currentPhase != .completed {
                    emit(
                        .sessionCompleted(
                            SessionCompleted(
                                sessionID: payload.sessionID,
                                summary: payload.implicitSummary,
                                timestamp: .now
                            )
                        )
                    )
                }
            } else {
                emit(
                    .activityUpdated(
                        SessionActivityUpdated(
                            sessionID: payload.sessionID,
                            summary: payload.implicitSummary,
                            phase: currentPhase == .completed ? .completed : .running,
                            timestamp: .now
                        )
                    )
                )
            }
            send(.response(.acknowledged), to: clientID)

        case .postToolUseFailure, .stopFailure:
            ensureGrokSessionExists(for: payload)
            synchronizeGrokJumpTarget(for: payload)
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        phase: .completed,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .stop:
            ensureGrokSessionExists(for: payload)
            synchronizeGrokJumpTarget(for: payload)
            // Ignore observe-only session-end Stop fires (reason != end_turn).
            if payload.isGenuineTurnStop {
                emit(
                    .sessionCompleted(
                        SessionCompleted(
                            sessionID: payload.sessionID,
                            summary: payload.implicitSummary,
                            timestamp: .now
                        )
                    )
                )
            }
            send(.response(.acknowledged), to: clientID)

        case .stopCancelled:
            // Fires *instead of* Stop when a turn ends without completing
            // (user interrupt, declined permission, --max-turns, no-progress
            // bail-out). Settle the turn like a genuine Stop. A cancellation
            // the user caused is flagged as an interrupt so the island does
            // not pop for something they just did; a runtime bail-out
            // (`cancelledBy == "runtime"`, e.g. max turns) is worth surfacing.
            ensureGrokSessionExists(for: payload)
            synchronizeGrokJumpTarget(for: payload)
            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        timestamp: .now,
                        isInterrupt: payload.isUserInitiatedCancellation
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .sessionEnd:
            ensureGrokSessionExists(for: payload)
            synchronizeGrokJumpTarget(for: payload)
            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        timestamp: .now,
                        isInterrupt: true,
                        isSessionEnd: true
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)
        }
    }

    /// Ensures a Grok session row exists for non-`SessionStart` events.
    ///
    /// Policy: if a session with this ID already exists — including after
    /// `SessionEnd` — do **not** recreate it from tool/prompt/stop events.
    /// Only `SessionStart` (which always emits `sessionStarted`) may re-open
    /// an ended session. This prevents late hooks or process-liveness churn
    /// from resurrecting terminated sessions.
    private func ensureGrokSessionExists(for payload: GrokHookPayload) {
        if localState.session(id: payload.sessionID) != nil {
            return
        }

        emit(
            .sessionStarted(
                SessionStarted(
                    sessionID: payload.sessionID,
                    title: payload.sessionTitle,
                    tool: .grokBuild,
                    origin: .live,
                    initialPhase: .completed,
                    summary: payload.implicitSummary,
                    timestamp: .now,
                    jumpTarget: payload.defaultJumpTarget
                )
            )
        )
    }

    private func synchronizeGrokJumpTarget(for payload: GrokHookPayload) {
        guard let existingSession = localState.session(id: payload.sessionID) else {
            return
        }

        let jumpTarget = Self.mergeJumpTargetPreservingExistingResolvedFields(
            incoming: payload.defaultJumpTarget,
            existing: existingSession.jumpTarget
        )

        guard existingSession.jumpTarget != jumpTarget else {
            return
        }

        emit(
            .jumpTargetUpdated(
                JumpTargetUpdated(
                    sessionID: payload.sessionID,
                    jumpTarget: jumpTarget,
                    timestamp: .now
                )
            )
        )
    }

    private func handleGeminiHook(_ payload: GeminiHookPayload, from clientID: UUID) {
        switch payload.hookEventName {
        case .sessionStart:
            emit(
                .sessionStarted(
                    SessionStarted(
                        sessionID: payload.sessionID,
                        title: payload.sessionTitle,
                        tool: .geminiCLI,
                        origin: .live,
                        initialPhase: .completed,
                        summary: payload.implicitSummary,
                        timestamp: .now,
                        jumpTarget: payload.defaultJumpTarget,
                        geminiMetadata: payload.defaultGeminiMetadata.isEmpty ? nil : payload.defaultGeminiMetadata
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .beforeAgent:
            ensureGeminiSessionExists(for: payload)
            synchronizeGeminiJumpTarget(for: payload)
            synchronizeGeminiMetadata(for: payload)
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .afterAgent:
            ensureGeminiSessionExists(for: payload)
            synchronizeGeminiJumpTarget(for: payload)
            synchronizeGeminiMetadata(for: payload)
            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .sessionEnd:
            ensureGeminiSessionExists(for: payload)
            synchronizeGeminiJumpTarget(for: payload)
            synchronizeGeminiMetadata(for: payload)
            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: payload.reason.map { "Gemini CLI session ended: \($0)." } ?? payload.implicitSummary,
                        timestamp: .now,
                        isInterrupt: true,
                        isSessionEnd: true
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .notification:
            ensureGeminiSessionExists(for: payload)
            synchronizeGeminiJumpTarget(for: payload)
            synchronizeGeminiMetadata(for: payload)

            let currentPhase = localState.session(id: payload.sessionID)?.phase ?? .completed
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.notificationSummary,
                        phase: currentPhase,
                        timestamp: .now
                    )
                )
            )

            send(.response(.acknowledged), to: clientID)
        }
    }

    private func handleHermesHook(_ payload: HermesHookPayload, from clientID: UUID) {
        ensureHermesSessionExists(for: payload)

        switch payload.hookEventName {
        case .onSessionStart:
            // ensureHermesSessionExists already created the session with the
            // start summary; mark it running for the first turn.
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .postLLMCall:
            emit(
                .hermesSessionMetadataUpdated(
                    HermesSessionMetadataUpdated(
                        sessionID: payload.sessionID,
                        hermesMetadata: payload.defaultHermesMetadata,
                        jumpTarget: nil,
                        timestamp: .now
                    )
                )
            )
            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .subagentStop:
            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .onSessionEnd:
            // Hermes fires on_session_end at the end of every run_conversation
            // call (every turn), not just when the session truly exits. Passing
            // isSessionEnd here would evict the row and its completion card
            // almost immediately after they appear. Process monitoring owns
            // hook-managed session lifecycle, so this event is treated as a
            // normal completion, not a real session end.
            //
            // post_llm_call already emitted a sessionCompleted with the
            // assistant response as the summary.  Re-emitting here would
            // overwrite that summary with a generic "Hermes session ended"
            // message, and — because the second sessionCompleted carries a
            // later timestamp — the AppModel's wasAlreadyCompleted guard
            // does not suppress the notification surface for it.  The user
            // sees a second, redundant notch card pop for the same turn.
            // Skip the redundant emit when the session is already completed;
            // keep it as a fallback for turns where post_llm_call did not
            // fire (e.g. interrupted or errored turns).
            if localState.session(id: payload.sessionID)?.phase == .completed {
                send(.response(.acknowledged), to: clientID)
                return
            }

            emit(
                .sessionCompleted(
                    SessionCompleted(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)

        case .preToolCall:
            // Human-in-the-loop: the clarify tool blocks the turn until the
            // user answers, so surface it as an interactive question card.
            if let prompt = payload.hitlQuestionPrompt {
                emit(
                    .questionAsked(
                        QuestionAsked(
                            sessionID: payload.sessionID,
                            prompt: prompt,
                            timestamp: .now
                        )
                    )
                )
            } else {
                emit(
                    .activityUpdated(
                        SessionActivityUpdated(
                            sessionID: payload.sessionID,
                            summary: payload.implicitSummary,
                            phase: .running,
                            timestamp: .now
                        )
                    )
                )
            }
            send(.response(.acknowledged), to: clientID)

        case .preApprovalRequest:
            if let request = payload.hitlPermissionRequest {
                emit(
                    .permissionRequested(
                        PermissionRequested(
                            sessionID: payload.sessionID,
                            request: request,
                            timestamp: .now
                        )
                    )
                )
            }
            send(.response(.acknowledged), to: clientID)

        case .preAPIRequest:
            // Carries the turn's user prompt at the moment the turn starts,
            // so the headline fills in immediately instead of waiting for
            // post_llm_call. Don't pass jumpTarget here: the session already
            // has one from on_session_start, and withRuntimeContext runs the
            // focused-terminal locator on every hook event — if the user
            // switched focus since session start, passing the new target would
            // overwrite the original and break the jump action.
            emit(
                .hermesSessionMetadataUpdated(
                    HermesSessionMetadataUpdated(
                        sessionID: payload.sessionID,
                        hermesMetadata: payload.defaultHermesMetadata,
                        jumpTarget: nil,
                        timestamp: .now
                    )
                )
            )
            emit(
                .activityUpdated(
                    SessionActivityUpdated(
                        sessionID: payload.sessionID,
                        summary: payload.implicitSummary,
                        phase: .running,
                        timestamp: .now
                    )
                )
            )
            send(.response(.acknowledged), to: clientID)
        }
    }

    private func ensureHermesSessionExists(for payload: HermesHookPayload) {
        guard !hasSession(id: payload.sessionID) else {
            return
        }

        emit(
            .sessionStarted(
                SessionStarted(
                    sessionID: payload.sessionID,
                    title: payload.sessionTitle,
                    tool: .hermes,
                    origin: .live,
                    initialPhase: .running,
                    summary: payload.implicitSummary,
                    timestamp: .now,
                    jumpTarget: payload.defaultJumpTarget,
                    hermesMetadata: payload.defaultHermesMetadata
                )
            )
        )
    }

    private func ensureGeminiSessionExists(for payload: GeminiHookPayload) {
        guard !hasSession(id: payload.sessionID) else {
            return
        }

        emit(
            .sessionStarted(
                SessionStarted(
                    sessionID: payload.sessionID,
                    title: payload.sessionTitle,
                    tool: .geminiCLI,
                    origin: .live,
                    initialPhase: .completed,
                    summary: payload.hookEventName == .notification ? payload.notificationSummary : payload.implicitSummary,
                    timestamp: .now,
                    jumpTarget: payload.defaultJumpTarget,
                    geminiMetadata: payload.defaultGeminiMetadata.isEmpty ? nil : payload.defaultGeminiMetadata
                )
            )
        )
    }

    private func synchronizeGeminiJumpTarget(for payload: GeminiHookPayload) {
        guard let existingSession = localState.session(id: payload.sessionID) else {
            return
        }

        let jumpTarget = Self.mergeJumpTargetPreservingExistingResolvedFields(
            incoming: payload.defaultJumpTarget,
            existing: existingSession.jumpTarget
        )

        guard existingSession.jumpTarget != jumpTarget else {
            return
        }

        emit(
            .jumpTargetUpdated(
                JumpTargetUpdated(
                    sessionID: payload.sessionID,
                    jumpTarget: jumpTarget,
                    timestamp: .now
                )
            )
        )
    }

    private func synchronizeGeminiMetadata(for payload: GeminiHookPayload) {
        guard let existingSession = localState.session(id: payload.sessionID) else {
            return
        }

        let update = payload.defaultGeminiMetadata
        let merged = GeminiSessionMetadata(
            transcriptPath: update.transcriptPath ?? existingSession.geminiMetadata?.transcriptPath,
            initialUserPrompt: existingSession.geminiMetadata?.initialUserPrompt ?? update.initialUserPrompt ?? update.lastUserPrompt,
            lastUserPrompt: update.lastUserPrompt ?? existingSession.geminiMetadata?.lastUserPrompt,
            lastAssistantMessage: update.lastAssistantMessage ?? existingSession.geminiMetadata?.lastAssistantMessage,
            lastAssistantMessageBody: update.lastAssistantMessageBody ?? existingSession.geminiMetadata?.lastAssistantMessageBody
        )
        guard !merged.isEmpty else {
            return
        }

        guard existingSession.geminiMetadata != merged else {
            return
        }

        emit(
            .geminiSessionMetadataUpdated(
                GeminiSessionMetadataUpdated(
                    sessionID: payload.sessionID,
                    geminiMetadata: merged,
                    timestamp: .now
                )
            )
        )
    }

    private func clearStaleCursorInteractionIfNeeded(for sessionID: String) {
        guard pendingCursorInteractions.removeValue(forKey: sessionID) != nil else {
            return
        }

        emit(
            .actionableStateResolved(
                ActionableStateResolved(
                    sessionID: sessionID,
                    summary: "Approval was handled outside Open Island.",
                    timestamp: .now
                )
            )
        )
    }

    /// Creates a Cursor session if one does not already exist for the given
    /// conversation, or re-creates it if the previous session was marked as
    /// ended (e.g. after a staleness timeout).
    private func ensureCursorSessionExists(for payload: CursorHookPayload) {
        if let existing = localState.session(id: payload.sessionID), !existing.isSessionEnded {
            return
        }

        emit(
            .sessionStarted(
                SessionStarted(
                    sessionID: payload.sessionID,
                    title: payload.sessionTitle,
                    tool: .cursor,
                    origin: .live,
                    initialPhase: .running,
                    summary: payload.implicitStartSummary,
                    timestamp: .now,
                    jumpTarget: payload.defaultJumpTarget,
                    cursorMetadata: payload.defaultCursorMetadata.isEmpty ? nil : payload.defaultCursorMetadata
                )
            )
        )
    }

    private func synchronizeCursorJumpTarget(for payload: CursorHookPayload) {
        let newTarget = payload.defaultJumpTarget
        guard let existing = localState.session(id: payload.sessionID)?.jumpTarget,
              existing != newTarget else {
            return
        }

        emit(
            .jumpTargetUpdated(
                JumpTargetUpdated(
                    sessionID: payload.sessionID,
                    jumpTarget: newTarget,
                    timestamp: .now
                )
            )
        )
    }

    private func synchronizeCursorMetadata(for payload: CursorHookPayload) {
        let existing = localState.session(id: payload.sessionID)?.cursorMetadata
        let update = payload.defaultCursorMetadata
        let clearToolState = payload.hookEventName == .stop

        let resolvedTranscriptPath = update.transcriptPath ?? existing?.transcriptPath

        var initialPrompt = existing?.initialUserPrompt ?? update.initialUserPrompt
        if initialPrompt == nil, let transcriptPath = resolvedTranscriptPath {
            initialPrompt = CursorTranscriptReader.initialUserPrompt(at: transcriptPath)
        }

        let merged = CursorSessionMetadata(
            conversationId: update.conversationId ?? existing?.conversationId,
            generationId: update.generationId ?? existing?.generationId,
            workspaceRoots: update.workspaceRoots ?? existing?.workspaceRoots,
            initialUserPrompt: initialPrompt,
            lastUserPrompt: update.lastUserPrompt ?? existing?.lastUserPrompt ?? initialPrompt,
            lastAssistantMessage: update.lastAssistantMessage ?? existing?.lastAssistantMessage,
            currentTool: clearToolState ? nil : (update.currentTool ?? existing?.currentTool),
            currentToolInputPreview: clearToolState ? nil : (update.currentToolInputPreview ?? existing?.currentToolInputPreview),
            currentCommandPreview: clearToolState ? nil : (update.currentCommandPreview ?? existing?.currentCommandPreview),
            model: update.model ?? existing?.model,
            transcriptPath: resolvedTranscriptPath
        )

        guard existing != merged else { return }

        emit(
            .cursorSessionMetadataUpdated(
                CursorSessionMetadataUpdated(
                    sessionID: payload.sessionID,
                    cursorMetadata: merged,
                    timestamp: .now
                )
            )
        )
    }

    private func clearStaleOpenCodeInteractionIfNeeded(for sessionID: String) {
        guard let pending = pendingOpenCodeInteractions.removeValue(forKey: sessionID) else {
            return
        }

        emit(
            .actionableStateResolved(
                ActionableStateResolved(
                    sessionID: sessionID,
                    summary: "Approval was handled outside Open Island.",
                    timestamp: .now,
                    resolvedRequestID: pending.session?.actionableRequestID
                )
            ), fallback: pending.session
        )
    }

    private func ensureOpenCodeSessionExists(for payload: OpenCodeHookPayload) {
        guard !hasSession(id: payload.sessionID) else {
            return
        }

        emit(
            .sessionStarted(
                SessionStarted(
                    sessionID: payload.sessionID,
                    title: payload.sessionTitle,
                    tool: .openCode,
                    origin: .live,
                    initialPhase: .running,
                    summary: payload.implicitStartSummary,
                    timestamp: .now,
                    jumpTarget: openCodeJumpTarget(for: payload),
                    openCodeMetadata: payload.defaultOpenCodeMetadata.isEmpty ? nil : payload.defaultOpenCodeMetadata
                )
            )
        )
    }

    private func synchronizeOpenCodeJumpTarget(for payload: OpenCodeHookPayload) {
        guard let existingSession = localState.session(id: payload.sessionID) else {
            return
        }

        var jumpTarget = openCodeJumpTarget(for: payload, existingTarget: existingSession.jumpTarget)

        if jumpTarget.terminalApp != "OpenCode.app",
           jumpTarget.terminalSessionID == nil,
           let existingID = existingSession.jumpTarget?.terminalSessionID,
           !existingID.isEmpty {
            jumpTarget.terminalSessionID = existingID
        }

        guard existingSession.jumpTarget != jumpTarget else {
            return
        }

        emit(
            .jumpTargetUpdated(
                JumpTargetUpdated(
                    sessionID: payload.sessionID,
                    jumpTarget: jumpTarget,
                    timestamp: .now
                )
            )
        )
    }

    private func openCodeJumpTarget(
        for payload: OpenCodeHookPayload,
        existingTarget: JumpTarget? = nil
    ) -> JumpTarget {
        var jumpTarget = payload.defaultJumpTarget
        guard jumpTarget.terminalApp == "OpenCode.app" else {
            return jumpTarget
        }

        if payload.cwd == ".", let existingTarget {
            jumpTarget.workspaceName = existingTarget.workspaceName
            jumpTarget.workingDirectory = existingTarget.workingDirectory
        }
        jumpTarget.terminalSessionID = nil
        jumpTarget.terminalTTY = nil
        jumpTarget.tmuxTarget = nil
        jumpTarget.tmuxSocketPath = nil
        jumpTarget.warpPaneUUID = nil
        return jumpTarget
    }

    private func synchronizeOpenCodeMetadata(for payload: OpenCodeHookPayload) {
        guard let existingSession = localState.session(id: payload.sessionID) else {
            return
        }

        let mergedMetadata = mergedOpenCodeMetadata(
            existing: existingSession.openCodeMetadata,
            update: payload.defaultOpenCodeMetadata,
            hookEventName: payload.hookEventName
        )
        guard !mergedMetadata.isEmpty else {
            return
        }

        guard existingSession.openCodeMetadata != mergedMetadata else {
            return
        }

        emit(
            .openCodeSessionMetadataUpdated(
                OpenCodeSessionMetadataUpdated(
                    sessionID: payload.sessionID,
                    openCodeMetadata: mergedMetadata,
                    timestamp: .now
                )
            )
        )
    }

    private func mergedOpenCodeMetadata(
        existing: OpenCodeSessionMetadata?,
        update: OpenCodeSessionMetadata,
        hookEventName: OpenCodeHookEventName
    ) -> OpenCodeSessionMetadata {
        OpenCodeSessionMetadata(
            initialUserPrompt: existing?.initialUserPrompt ?? update.initialUserPrompt ?? update.lastUserPrompt,
            lastUserPrompt: update.lastUserPrompt ?? existing?.lastUserPrompt,
            lastAssistantMessage: update.lastAssistantMessage ?? existing?.lastAssistantMessage,
            currentTool: mergedOpenCodeCurrentTool(
                existing: existing?.currentTool,
                update: update.currentTool,
                hookEventName: hookEventName
            ),
            currentToolInputPreview: mergedOpenCodeCurrentToolInputPreview(
                existing: existing?.currentToolInputPreview,
                update: update.currentToolInputPreview,
                hookEventName: hookEventName
            ),
            model: update.model ?? existing?.model
        )
    }

    private func mergedOpenCodeCurrentTool(
        existing: String?,
        update: String?,
        hookEventName: OpenCodeHookEventName
    ) -> String? {
        if let update {
            return update
        }

        switch hookEventName {
        case .postToolUse, .stop, .sessionEnd:
            return nil
        case .sessionStart, .userPromptSubmit, .preToolUse, .permissionRequest, .questionAsked:
            return existing
        }
    }

    private func mergedOpenCodeCurrentToolInputPreview(
        existing: String?,
        update: String?,
        hookEventName: OpenCodeHookEventName
    ) -> String? {
        if let update {
            return update
        }

        switch hookEventName {
        case .postToolUse, .stop, .sessionEnd:
            return nil
        case .sessionStart, .userPromptSubmit, .preToolUse, .permissionRequest, .questionAsked:
            return existing
        }
    }

    private func piSessionStarted(
        for payload: PiHookPayload,
        initialPhase: SessionPhase
    ) -> SessionStarted {
        SessionStarted(
            sessionID: payload.sessionID,
            title: payload.sessionTitle,
            tool: payload.agent.tool,
            origin: .live,
            initialPhase: initialPhase,
            summary: payload.implicitStartSummary,
            timestamp: .now,
            jumpTarget: payload.defaultJumpTarget,
            piMetadata: payload.defaultPiMetadata.isEmpty ? nil : payload.defaultPiMetadata
        )
    }

    private func ensurePiSessionExists(
        for payload: PiHookPayload,
        initialPhase: SessionPhase = .running
    ) {
        guard !hasSession(id: payload.sessionID) else { return }
        emit(
            .sessionStarted(
                piSessionStarted(for: payload, initialPhase: initialPhase)
            )
        )
    }

    private func synchronizePiJumpTarget(for payload: PiHookPayload) {
        guard let existingSession = localState.session(id: payload.sessionID) else {
            return
        }

        let jumpTarget = Self.mergeJumpTargetPreservingExistingResolvedFields(
            incoming: payload.defaultJumpTarget,
            existing: existingSession.jumpTarget
        )

        guard existingSession.jumpTarget != jumpTarget else {
            return
        }

        emit(
            .jumpTargetUpdated(
                JumpTargetUpdated(
                    sessionID: payload.sessionID,
                    jumpTarget: jumpTarget,
                    timestamp: .now
                )
            )
        )
    }

    private func synchronizePiMetadata(for payload: PiHookPayload) {
        guard let existingSession = localState.session(id: payload.sessionID) else { return }
        let existing = existingSession.piMetadata
        let update = payload.defaultPiMetadata
        let clearsTool = payload.hookEventName == .postToolUse
            || payload.hookEventName == .stop
            || payload.hookEventName == .sessionEnd
        let merged = PiSessionMetadata.merged(
            existing: existing,
            update: update,
            clearsCurrentTool: clearsTool
        )
        guard !merged.isEmpty, existing != merged else { return }
        emit(
            .piSessionMetadataUpdated(
                PiSessionMetadataUpdated(
                    sessionID: payload.sessionID,
                    piMetadata: merged,
                    timestamp: .now
                )
            )
        )
    }

    private func resolvePendingOpenCodeInteraction(
        sessionID: String,
        resolution: PermissionResolution
    ) {
        guard let pendingInteraction = pendingOpenCodeInteractions.removeValue(forKey: sessionID) else {
            return
        }

        let directive: OpenCodeHookDirective
        let summary: String
        let phase: SessionPhase

        switch (pendingInteraction.kind, resolution) {
        case let (.permission(payload), .allowOnce):
            directive = .allow
            summary = payload.toolName.map { "Permission approved for \($0)." } ?? "Permission approved."
            phase = .running

        case let (.permission(_), .deny(message, _)):
            directive = .deny(reason: message ?? "Permission denied in Open Island.")
            summary = message ?? "Permission denied in Open Island."
            phase = .completed

        case (.question, .allowOnce):
            directive = .allow
            summary = "OpenCode's question was answered."
            phase = .running

        case let (.question(_), .deny(message, _)):
            directive = .deny(reason: message ?? "Declined to answer.")
            summary = message ?? "Declined to answer."
            phase = .completed
        }

        emitResolution(
            sessionID: sessionID, summary: summary, phase: phase,
            session: pendingInteraction.session
        )

        send(.response(.openCodeHookDirective(directive)), to: pendingInteraction.clientID)
    }

    private func resolvePendingOpenCodeQuestion(
        sessionID: String,
        response: QuestionPromptResponse
    ) {
        guard let pendingInteraction = pendingOpenCodeInteractions[sessionID],
              case .question = pendingInteraction.kind else {
            return
        }
        pendingOpenCodeInteractions.removeValue(forKey: sessionID)

        let answerText = response.rawAnswer ?? response.displaySummary
        let summary = answerText.isEmpty
            ? "Answered OpenCode's question."
            : "Answered: \(answerText)"

        emitResolution(
            sessionID: sessionID, summary: summary, phase: .running,
            session: pendingInteraction.session
        )

        send(
            .response(.openCodeHookDirective(.answer(text: answerText))),
            to: pendingInteraction.clientID
        )
    }

    private func clearStaleClaudeInteractionIfNeeded(for sessionID: String) {
        guard let pending = pendingClaudeInteractions.removeValue(forKey: sessionID) else {
            return
        }

        emit(
            .actionableStateResolved(
                ActionableStateResolved(
                    sessionID: sessionID,
                    summary: "Approval was handled outside Open Island.",
                    timestamp: .now,
                    resolvedRequestID: pending.session?.actionableRequestID
                )
            ), fallback: pending.session
        )
    }

    private func ensureSessionExists(for payload: CodexHookPayload) {
        guard !hasSession(id: payload.sessionID) else {
            return
        }

        emit(
            .sessionStarted(
                SessionStarted(
                    sessionID: payload.sessionID,
                    title: payload.sessionTitle,
                    tool: .codex,
                    origin: .live,
                    summary: payload.implicitStartSummary,
                    timestamp: .now,
                    jumpTarget: payload.defaultJumpTarget,
                    codexMetadata: payload.defaultCodexMetadata.isEmpty ? nil : payload.defaultCodexMetadata
                )
            )
        )
    }

    private func synchronizeJumpTarget(for payload: CodexHookPayload) {
        guard let existingSession = localState.session(id: payload.sessionID) else {
            return
        }

        let jumpTarget = Self.mergeJumpTargetPreservingExistingResolvedFields(
            incoming: payload.defaultJumpTarget,
            existing: existingSession.jumpTarget
        )

        guard existingSession.jumpTarget != jumpTarget else {
            return
        }

        emit(
            .jumpTargetUpdated(
                JumpTargetUpdated(
                    sessionID: payload.sessionID,
                    jumpTarget: jumpTarget,
                    timestamp: .now
                )
            )
        )
    }

    private func synchronizeCodexMetadata(for payload: CodexHookPayload) {
        guard let existingSession = localState.session(id: payload.sessionID) else {
            return
        }

        let mergedMetadata = mergedCodexMetadata(
            existing: existingSession.codexMetadata,
            update: payload.defaultCodexMetadata,
            hookEventName: payload.hookEventName
        )
        guard !mergedMetadata.isEmpty else {
            return
        }

        guard existingSession.codexMetadata != mergedMetadata else {
            return
        }

        emit(
            .sessionMetadataUpdated(
                SessionMetadataUpdated(
                    sessionID: payload.sessionID,
                    codexMetadata: mergedMetadata,
                    timestamp: .now
                )
            )
        )
    }

    private func ensureClaudeSessionExists(for payload: ClaudeHookPayload) {
        guard !hasSession(id: payload.sessionID) else {
            return
        }

        emit(
            .sessionStarted(
                SessionStarted(
                    sessionID: payload.sessionID,
                    title: payload.sessionTitle,
                    tool: payload.resolvedAgentTool,
                    origin: .live,
                    initialPhase: .completed,
                    summary: payload.implicitStartSummary,
                    timestamp: .now,
                    jumpTarget: payload.defaultJumpTarget,
                    claudeMetadata: payload.defaultClaudeMetadata.isEmpty ? nil : payload.defaultClaudeMetadata,
                    isRemote: payload.remote == true
                )
            )
        )
    }

    /// Merges an incoming jumpTarget with the session's existing one so
    /// that expensive-to-resolve fields are not silently cleared by a
    /// later hook that failed to re-resolve them.
    ///
    /// Two fields fall into this category:
    ///
    /// 1. `terminalSessionID` — only SessionStart hooks actually query
    ///    Ghostty's focused-terminal locator (subsequent hooks leave it
    ///    nil to avoid stamping the wrong terminal if the user has
    ///    since switched tabs). Without preservation, every non-start
    ///    hook would overwrite a correctly-resolved session id with
    ///    nil. Preservation has been in place since the Ghostty jump
    ///    feature landed.
    ///
    /// 2. `warpPaneUUID` — resolved via a SQLite + process-tree walk
    ///    at hook time. Legitimate transient failures (pgrep race,
    ///    SQLite lock contention, Warp mid-startup) make the resolver
    ///    return nil. Without preservation, the first such transient
    ///    failure after a successful resolve would permanently drop
    ///    the mapping for the rest of the session, demoting precision
    ///    jump to bare activation until the NEXT lucky hook.
    ///
    /// Both are "resolved fields": the hook either succeeds at
    /// finding them or reports nil. nil does NOT mean "absence is the
    /// ground truth" — it means "this invocation could not determine
    /// the value, prefer the last known good one".
    static func mergeJumpTargetPreservingExistingResolvedFields(
        incoming: JumpTarget,
        existing: JumpTarget?
    ) -> JumpTarget {
        var merged = incoming
        if merged.terminalSessionID == nil,
           let existingID = existing?.terminalSessionID,
           !existingID.isEmpty {
            merged.terminalSessionID = existingID
        }
        if merged.warpPaneUUID == nil,
           let existingUUID = existing?.warpPaneUUID,
           !existingUUID.isEmpty {
            merged.warpPaneUUID = existingUUID
        }
        return merged
    }

    private func synchronizeClaudeJumpTarget(for payload: ClaudeHookPayload) {
        guard let existingSession = localState.session(id: payload.sessionID) else {
            return
        }

        let jumpTarget = Self.mergeJumpTargetPreservingExistingResolvedFields(
            incoming: payload.defaultJumpTarget,
            existing: existingSession.jumpTarget
        )

        guard existingSession.jumpTarget != jumpTarget else {
            return
        }

        emit(
            .jumpTargetUpdated(
                JumpTargetUpdated(
                    sessionID: payload.sessionID,
                    jumpTarget: jumpTarget,
                    timestamp: .now
                )
            )
        )
    }

    private func synchronizeClaudeMetadata(for payload: ClaudeHookPayload) {
        guard let existingSession = localState.session(id: payload.sessionID) else {
            return
        }

        let mergedMetadata = mergedClaudeMetadata(
            existing: existingSession.claudeMetadata,
            update: payload.defaultClaudeMetadata,
            hookEventName: payload.hookEventName
        )
        guard !mergedMetadata.isEmpty else {
            return
        }

        guard existingSession.claudeMetadata != mergedMetadata else {
            return
        }

        emit(
            .claudeSessionMetadataUpdated(
                ClaudeSessionMetadataUpdated(
                    sessionID: payload.sessionID,
                    claudeMetadata: mergedMetadata,
                    timestamp: .now
                )
            )
        )
    }

    private func mergedCodexMetadata(
        existing: CodexSessionMetadata?,
        update: CodexSessionMetadata,
        hookEventName: CodexHookEventName
    ) -> CodexSessionMetadata {
        CodexSessionMetadata(
            transcriptPath: update.transcriptPath ?? existing?.transcriptPath,
            initialUserPrompt: existing?.initialUserPrompt ?? update.initialUserPrompt ?? update.lastUserPrompt,
            lastUserPrompt: update.lastUserPrompt ?? existing?.lastUserPrompt,
            lastAssistantMessage: update.lastAssistantMessage ?? existing?.lastAssistantMessage,
            currentTool: mergedCurrentTool(
                existing: existing?.currentTool,
                update: update.currentTool,
                hookEventName: hookEventName
            ),
            currentCommandPreview: mergedCurrentCommandPreview(
                existing: existing?.currentCommandPreview,
                update: update.currentCommandPreview,
                hookEventName: hookEventName
            )
        )
    }

    private func mergedCurrentTool(
        existing: String?,
        update: String?,
        hookEventName: CodexHookEventName
    ) -> String? {
        if let update {
            return update
        }

        switch hookEventName {
        case .userPromptSubmit, .postToolUse, .stop:
            return nil
        case .sessionStart, .preToolUse, .permissionRequest:
            return existing
        }
    }

    private func mergedClaudeMetadata(
        existing: ClaudeSessionMetadata?,
        update: ClaudeSessionMetadata,
        hookEventName: ClaudeHookEventName
    ) -> ClaudeSessionMetadata {
        ClaudeSessionMetadata(
            transcriptPath: update.transcriptPath ?? existing?.transcriptPath,
            initialUserPrompt: existing?.initialUserPrompt ?? update.initialUserPrompt ?? update.lastUserPrompt,
            lastUserPrompt: update.lastUserPrompt ?? existing?.lastUserPrompt,
            lastAssistantMessage: update.lastAssistantMessage ?? existing?.lastAssistantMessage,
            currentTool: mergedClaudeCurrentTool(
                existing: existing?.currentTool,
                update: update.currentTool,
                hookEventName: hookEventName
            ),
            currentToolInputPreview: mergedClaudeCurrentToolInputPreview(
                existing: existing?.currentToolInputPreview,
                update: update.currentToolInputPreview,
                hookEventName: hookEventName
            ),
            model: update.model ?? existing?.model,
            startupSource: update.startupSource ?? existing?.startupSource,
            permissionMode: update.permissionMode ?? existing?.permissionMode,
            agentID: hookEventName.isSubagentLifecycle
                ? existing?.agentID
                : update.agentID ?? existing?.agentID,
            agentType: hookEventName.isSubagentLifecycle
                ? existing?.agentType
                : update.agentType ?? existing?.agentType,
            worktreeBranch: update.worktreeBranch ?? existing?.worktreeBranch,
            activeSubagents: existing?.activeSubagents ?? [],
            activeTasks: existing?.activeTasks ?? []
        )
    }

    private func addSubagent(_ subagent: ClaudeSubagentInfo, toSession sessionID: String) {
        guard var metadata = localState.session(id: sessionID)?.claudeMetadata else {
            return
        }

        metadata.activeSubagents.removeAll { $0.agentID == subagent.agentID }
        metadata.activeSubagents.append(subagent)

        emit(
            .claudeSessionMetadataUpdated(
                ClaudeSessionMetadataUpdated(
                    sessionID: sessionID,
                    claudeMetadata: metadata,
                    timestamp: .now
                )
            )
        )
    }

    private func removeSubagent(agentID: String, fromSession sessionID: String) {
        removeSubagents(agentIDs: [agentID], fromSession: sessionID)
    }

    private func removeSubagents(agentIDs: Set<String>, fromSession sessionID: String) {
        guard !agentIDs.isEmpty else { return }
        guard var metadata = localState.session(id: sessionID)?.claudeMetadata else {
            return
        }

        let previousCount = metadata.activeSubagents.count
        metadata.activeSubagents.removeAll { agentIDs.contains($0.agentID) }
        guard metadata.activeSubagents.count != previousCount else {
            return
        }

        emit(
            .claudeSessionMetadataUpdated(
                ClaudeSessionMetadataUpdated(
                    sessionID: sessionID,
                    claudeMetadata: metadata,
                    timestamp: .now
                )
            )
        )
    }

    private func reconcileCompletedClaudeSubagents(for payload: ClaudeHookPayload) {
        let notifications = readNewClaudeTaskNotifications(
            sessionID: payload.sessionID,
            transcriptPath: payload.transcriptPath
        )
        let completedAgentIDs = Set(notifications.compactMap(\.taskID))
        removeSubagents(agentIDs: completedAgentIDs, fromSession: payload.sessionID)
    }

    private func readNewClaudeTaskNotifications(
        sessionID: String,
        transcriptPath: String?
    ) -> [ClaudeTaskNotification] {
        guard let transcriptPath,
              !transcriptPath.isEmpty,
              let fileSize = fileSize(atPath: transcriptPath) else {
            return []
        }

        guard var cursor = claudeTranscriptCursors[sessionID],
              cursor.transcriptPath == transcriptPath else {
            claudeTranscriptCursors[sessionID] = ClaudeTranscriptCursor(
                transcriptPath: transcriptPath,
                readOffset: fileSize
            )
            return []
        }

        if fileSize < cursor.readOffset {
            cursor.readOffset = fileSize
            cursor.pendingData.removeAll(keepingCapacity: false)
            claudeTranscriptCursors[sessionID] = cursor
            return []
        }

        guard fileSize > cursor.readOffset,
              let fileHandle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: transcriptPath)) else {
            return []
        }
        defer { try? fileHandle.close() }

        do {
            try fileHandle.seek(toOffset: cursor.readOffset)
        } catch {
            cursor.readOffset = fileSize
            cursor.pendingData.removeAll(keepingCapacity: false)
            claudeTranscriptCursors[sessionID] = cursor
            return []
        }

        var bytesRead: UInt64 = 0
        while let chunk = try? fileHandle.read(upToCount: 64 * 1_024),
              !chunk.isEmpty {
            cursor.pendingData.append(chunk)
            bytesRead += UInt64(chunk.count)
        }
        cursor.readOffset += bytesRead

        var notifications: [ClaudeTaskNotification] = []
        let newline = UInt8(ascii: "\n")
        while let newlineIndex = cursor.pendingData.firstIndex(of: newline) {
            let lineData = cursor.pendingData.prefix(upTo: newlineIndex)
            cursor.pendingData.removeSubrange(...newlineIndex)
            guard !lineData.isEmpty,
                  let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            notifications.append(
                contentsOf: ClaudeTaskNotificationParser.terminalNotifications(in: object)
            )
        }

        claudeTranscriptCursors[sessionID] = cursor
        return notifications
    }

    private func fileSize(atPath path: String) -> UInt64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? NSNumber else {
            return nil
        }
        return size.uint64Value
    }

    /// Removes subagents that have been inactive for too long.
    /// Called on each hook event from the parent session as a fallback
    /// in case `SubagentStop` was never received (e.g. hook connection dropped).
    private static let subagentStaleTimeout: TimeInterval = 3 * 60  // 3 minutes

    private func cleanUpStaleSubagents(forSession sessionID: String) {
        guard var metadata = localState.session(id: sessionID)?.claudeMetadata,
              !metadata.activeSubagents.isEmpty else {
            return
        }

        let now = Date.now
        let before = metadata.activeSubagents.count
        metadata.activeSubagents.removeAll { sub in
            guard let started = sub.startedAt else { return false }
            return now.timeIntervalSince(started) > Self.subagentStaleTimeout
        }

        guard metadata.activeSubagents.count != before else { return }

        emit(
            .claudeSessionMetadataUpdated(
                ClaudeSessionMetadataUpdated(
                    sessionID: sessionID,
                    claudeMetadata: metadata,
                    timestamp: .now
                )
            )
        )
    }

    /// Drops cached preToolUse/Agent/TaskCreate context for a session.
    ///
    /// Normal pre→post pairs self-clean at `postToolUse`. When Claude
    /// is interrupted between pre and post (Ctrl-C, crash, network drop)
    /// the entries would otherwise pin large `toolInput` payloads in
    /// memory until the app restarts. Called on `.stop` / `.stopFailure`
    /// / `.sessionEnd`, by which point any in-flight tool for this
    /// session is provably dead.
    private func dropPendingClaudeContexts(forSession sessionID: String) {
        pendingClaudeToolContexts = pendingClaudeToolContexts.filter { _, context in
            context.sessionID != sessionID
        }
        pendingTaskCreations = pendingTaskCreations.filter { _, pending in
            pending.sessionID != sessionID
        }
        pendingAgentDescriptions.removeValue(forKey: sessionID)
    }

    struct PendingClaudeStateSnapshot: Sendable, Equatable {
        let toolContextCount: Int
        let agentDescriptionCount: Int
        let taskCreationCount: Int

        var totalCount: Int {
            toolContextCount + agentDescriptionCount + taskCreationCount
        }
    }

    /// Test-only accessor for verifying pending-context cleanup. Goes
    /// through the bridge's serial queue so the read is consistent.
    func pendingClaudeStateSnapshotForTests() -> PendingClaudeStateSnapshot {
        queue.sync {
            PendingClaudeStateSnapshot(
                toolContextCount: pendingClaudeToolContexts.count,
                agentDescriptionCount: pendingAgentDescriptions.count,
                taskCreationCount: pendingTaskCreations.count
            )
        }
    }

    /// Test-only accessor for the bridge's local session state after hook events.
    /// Reuses the `queueKey` guard from `stop()` so a caller already on the
    /// bridge queue reads directly instead of deadlocking in `queue.sync`.
    func sessionStateSnapshotForTests() -> SessionState {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return localState
        }
        return queue.sync { localState }
    }

    /// Clears all active subagents from the session.
    /// Called when the session's turn ends (`stop`, `stopFailure`, `sessionEnd`)
    /// to ensure no stale subagent indicators linger.
    private func clearAllActiveSubagents(fromSession sessionID: String) {
        claudeTranscriptCursors.removeValue(forKey: sessionID)
        guard var metadata = localState.session(id: sessionID)?.claudeMetadata,
              !metadata.activeSubagents.isEmpty else {
            return
        }

        metadata.activeSubagents.removeAll()

        emit(
            .claudeSessionMetadataUpdated(
                ClaudeSessionMetadataUpdated(
                    sessionID: sessionID,
                    claudeMetadata: metadata,
                    timestamp: .now
                )
            )
        )
    }

    /// Returns the temporary task ID if a task was created, nil otherwise.
    @discardableResult
    private func updateTask(
        from input: [String: ClaudeHookJSONValue],
        toolName: String,
        sessionID: String
    ) -> String? {
        guard var metadata = localState.session(id: sessionID)?.claudeMetadata else {
            return nil
        }

        var createdID: String?

        if toolName == "TaskCreate" {
            guard case let .string(title) = input["subject"] ?? input["description"] else { return nil }
            let id = (input["id"]).flatMap { if case let .string(s) = $0 { s } else { nil } }
                ?? UUID().uuidString
            let statusStr = (input["status"]).flatMap { if case let .string(s) = $0 { s } else { nil } }
            let status = statusStr.flatMap { ClaudeTaskInfo.Status(rawValue: $0) } ?? .pending
            metadata.activeTasks.append(ClaudeTaskInfo(id: id, title: title, status: status))
            createdID = id
        } else if toolName == "TaskUpdate" {
            // Claude Code sends "taskId" (camelCase) in TaskUpdate tool_input
            let taskId: String? = (input["taskId"] ?? input["task_id"] ?? input["id"]).flatMap {
                if case let .string(s) = $0 { s } else { nil }
            }
            guard let taskId else { return nil }
            if let idx = metadata.activeTasks.firstIndex(where: { $0.id == taskId }) {
                if let statusStr = (input["status"]).flatMap({ if case let .string(s) = $0 { s } else { nil } }),
                   let status = ClaudeTaskInfo.Status(rawValue: statusStr) {
                    metadata.activeTasks[idx].status = status
                }
            }
        }

        emit(
            .claudeSessionMetadataUpdated(
                ClaudeSessionMetadataUpdated(
                    sessionID: sessionID,
                    claudeMetadata: metadata,
                    timestamp: .now
                )
            )
        )

        return createdID
    }

    /// Replace a temporary task ID with the real ID from the TaskCreate tool response.
    private func replaceTaskID(
        sessionID: String,
        tempID: String,
        response: ClaudeHookJSONValue?
    ) {
        guard var metadata = localState.session(id: sessionID)?.claudeMetadata,
              let idx = metadata.activeTasks.firstIndex(where: { $0.id == tempID }) else {
            return
        }

        // Try to extract the real task ID from the tool response.
        // Actual response format: {"task": {"id": "7", "subject": "..."}}
        let realID: String? = {
            switch response {
            case let .object(obj):
                // Primary: nested under "task" object — {"task": {"id": "7"}}
                if case let .object(taskObj) = obj["task"],
                   let idVal = taskObj["id"] ?? taskObj["taskId"] {
                    if case let .string(s) = idVal { return s }
                    if case let .number(n) = idVal { return String(Int(n)) }
                }
                // Fallback: top-level "taskId", "task_id", "id"
                return (obj["taskId"] ?? obj["task_id"] ?? obj["id"]).flatMap {
                    if case let .string(s) = $0 { s } else { nil }
                }
            case let .string(s):
                // Fallback for string responses like "Task #7 created successfully"
                if let idRange = s.range(of: #"(?<=Task #)\S+"#, options: .regularExpression) {
                    return String(s[idRange])
                }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            default:
                return nil
            }
        }()

        guard let realID, !realID.isEmpty else { return }

        metadata.activeTasks[idx].id = realID
        emit(
            .claudeSessionMetadataUpdated(
                ClaudeSessionMetadataUpdated(
                    sessionID: sessionID,
                    claudeMetadata: metadata,
                    timestamp: .now
                )
            )
        )
    }

    private func mergedClaudeCurrentTool(
        existing: String?,
        update: String?,
        hookEventName: ClaudeHookEventName
    ) -> String? {
        if let update {
            return update
        }

        switch hookEventName {
        case .postToolUse, .postToolUseFailure, .permissionDenied, .stop, .stopFailure, .sessionEnd:
            return nil
        case .sessionStart, .userPromptSubmit, .preToolUse, .permissionRequest, .notification, .subagentStart, .subagentStop, .preCompact:
            return existing
        }
    }

    private func mergedClaudeCurrentToolInputPreview(
        existing: String?,
        update: String?,
        hookEventName: ClaudeHookEventName
    ) -> String? {
        if let update {
            return update
        }

        switch hookEventName {
        case .postToolUse, .postToolUseFailure, .permissionDenied, .stop, .stopFailure, .sessionEnd:
            return nil
        case .sessionStart, .userPromptSubmit, .preToolUse, .permissionRequest, .notification, .subagentStart, .subagentStop, .preCompact:
            return existing
        }
    }

    private func mergedCurrentCommandPreview(
        existing: String?,
        update: String?,
        hookEventName: CodexHookEventName
    ) -> String? {
        if let update {
            return update
        }

        switch hookEventName {
        case .userPromptSubmit, .postToolUse, .stop:
            return nil
        case .sessionStart, .preToolUse, .permissionRequest:
            return existing
        }
    }

    private func resolvePendingApproval(sessionID: String, resolution: PermissionResolution) {
        guard let pendingApproval = pendingApprovals.removeValue(forKey: sessionID) else {
            return
        }

        let response: BridgeResponse
        switch (pendingApproval.hookEventName, resolution) {
        case (.preToolUse, .allowOnce):
            response = .acknowledged
        case let (.preToolUse, .deny(message, _)):
            response = .codexHookDirective(.deny(reason: message ?? "Permission denied in Open Island."))
        case (.permissionRequest, .allowOnce):
            response = .codexHookDirective(.permissionRequest(.allow))
        case let (.permissionRequest, .deny(message, _)):
            response = .codexHookDirective(
                .permissionRequest(.deny(message: message ?? "Permission denied in Open Island."))
            )
        case (.sessionStart, _), (.postToolUse, _), (.userPromptSubmit, _), (.stop, _):
            assertionFailure("Unexpected Codex hook waiting for permission.")
            response = .acknowledged
        }

        send(.response(response), to: pendingApproval.clientID)
    }

    private func resolvePendingClaudeInteraction(
        sessionID: String,
        resolution: PermissionResolution
    ) {
        guard let pendingInteraction = pendingClaudeInteractions.removeValue(forKey: sessionID) else {
            return
        }

        let directive: ClaudeHookDirective
        let summary: String
        let phase: SessionPhase

        switch (pendingInteraction.kind, resolution) {
        case let (.permission(payload), .allowOnce(updatedInput, updatedPermissions)):
            let finalInput = updatedInput ?? payload.toolInput
            directive = .permissionRequest(
                .allow(updatedInput: finalInput, updatedPermissions: updatedPermissions)
            )
            summary = payload.toolName.map { "Permission approved for \($0)." } ?? "Permission approved."
            phase = .running

        case let (.permission(_), .deny(message, interrupt)):
            directive = .permissionRequest(
                .deny(message: message ?? "Permission denied in Open Island.", interrupt: interrupt)
            )
            summary = message ?? "Permission denied in Open Island."
            phase = .completed

        case let (.question(payload, _), .allowOnce(updatedInput, updatedPermissions)):
            let finalInput = updatedInput ?? payload.toolInput
            directive = .permissionRequest(
                .allow(updatedInput: finalInput, updatedPermissions: updatedPermissions)
            )
            summary = "\(payload.resolvedAgentTool.displayName)'s questions were answered."
            phase = .running

        case let (.question(payload, _), .deny(message, interrupt)):
            let fallback = "Declined to answer \(payload.resolvedAgentTool.displayName)'s questions."
            directive = .permissionRequest(
                .deny(message: message ?? fallback, interrupt: interrupt)
            )
            summary = message ?? fallback
            phase = .completed
        }

        emitResolution(
            sessionID: sessionID, summary: summary, phase: phase,
            session: pendingInteraction.session
        )

        send(.response(.claudeHookDirective(directive)), to: pendingInteraction.clientID)
    }

    private func resolvePendingClaudeQuestion(
        sessionID: String,
        response: QuestionPromptResponse
    ) {
        guard let pendingInteraction = pendingClaudeInteractions[sessionID] else {
            return
        }

        guard case let .question(payload, prompt) = pendingInteraction.kind else {
            return
        }
        pendingClaudeInteractions.removeValue(forKey: sessionID)

        let updatedInput = mergedClaudeQuestionInput(
            payload: payload,
            prompt: prompt,
            response: response
        )
        let summary = response.displaySummary.isEmpty
            ? "Answered \(payload.resolvedAgentTool.displayName)'s questions."
            : "Answered: \(response.displaySummary)"

        emitResolution(
            sessionID: sessionID, summary: summary, phase: .running,
            requestID: prompt.id, session: pendingInteraction.session
        )

        send(
            .response(
                .claudeHookDirective(
                    .permissionRequest(.allow(updatedInput: updatedInput))
                )
            ),
            to: pendingInteraction.clientID
        )
    }

    private func claudeToolUseID(for payload: ClaudeHookPayload) -> String? {
        payload.toolUseID ?? pendingClaudeToolContexts[payload.permissionCorrelationKey]?.toolUseID
    }

    private func mergedClaudeQuestionInput(
        payload: ClaudeHookPayload,
        prompt: QuestionPrompt,
        response: QuestionPromptResponse
    ) -> ClaudeHookJSONValue {
        let fallbackQuestion = prompt.questions.first?.question

        var answers = response.answers
        if answers.isEmpty,
           let rawAnswer = response.rawAnswer,
           !rawAnswer.isEmpty,
           let fallbackQuestion {
            answers[fallbackQuestion] = rawAnswer
        }

        var annotationsObject: [String: ClaudeHookJSONValue] = [:]
        for key in response.annotations.keys.sorted() {
            guard let annotation = response.annotations[key] else {
                continue
            }

            var object: [String: ClaudeHookJSONValue] = [:]
            if let preview = annotation.preview, !preview.isEmpty {
                object["preview"] = .string(preview)
            }
            if let notes = annotation.notes, !notes.isEmpty {
                object["notes"] = .string(notes)
            }
            if !object.isEmpty {
                annotationsObject[key] = .object(object)
            }
        }

        guard case let .object(existingObject) = payload.toolInput else {
            return .object([
                "answers": .object(answers.mapValues { .string($0) }),
                "annotations": .object(annotationsObject),
            ])
        }

        var updatedObject = existingObject
        updatedObject["answers"] = .object(answers.mapValues { .string($0) })
        if !annotationsObject.isEmpty {
            updatedObject["annotations"] = .object(annotationsObject)
        }

        return .object(updatedObject)
    }

    /// Pending helpers own action identity even when an app snapshot is stale.
    /// Missing or mismatched IDs never authorize another request in the session.
    private func actionRequestID(sessionID: String, isQuestion: Bool) -> UUID? {
        let session: AgentSession?
        if let pending = pendingClaudeInteractions[sessionID] {
            session = pending.session
        } else if let pending = pendingOpenCodeInteractions[sessionID] {
            session = pending.session
        } else if let pending = pendingApprovals[sessionID] {
            session = pending.session
        } else if pendingCursorInteractions[sessionID] != nil {
            // Cursor currently has no retained actionable request identity.
            return nil
        } else {
            session = localState.session(id: sessionID)
        }
        return isQuestion ? session?.questionPrompt?.id : session?.permissionRequest?.id
    }

    private func emitResolution(
        sessionID: String, summary: String, phase: SessionPhase,
        requestID: UUID? = nil, session: AgentSession? = nil
    ) {
        guard let requestID = requestID ?? session?.actionableRequestID
            ?? localState.session(id: sessionID)?.actionableRequestID else { return }
        let requestContext = session ?? localState.session(id: sessionID)
        let issuedAt = requestContext?.actionableRequestID == requestID ? requestContext?.actionableRequestAt : nil
        let timestamp = Date.now
        if phase == .completed {
            emit(.sessionCompleted(SessionCompleted(
                sessionID: sessionID, summary: summary, timestamp: timestamp,
                resolvedRequestID: requestID, resolvedRequestIssuedAt: issuedAt
            )), fallback: session)
        } else {
            emit(.activityUpdated(SessionActivityUpdated(
                sessionID: sessionID, summary: summary, phase: phase, timestamp: timestamp,
                resolvedRequestID: requestID, resolvedRequestIssuedAt: issuedAt
            )), fallback: session)
        }
    }

    private func emit(_ event: AgentEvent, fallback: AgentSession? = nil) {
        let current = localState.session(id: registrationSessionID(event))
        var baseline = current ?? fallback
        // An app snapshot can predate the pending hook. Prefer the saved action
        // in that case, while still incorporating discovery's context repairs.
        if let current, let fallback, let issuedAt = fallback.actionableRequestAt,
           issuedAt > max(current.lastActivityAt ?? .distantPast, current.lastCompletionAt ?? .distantPast) {
            baseline = replayContext(fallback)
        }
        var event = event
        if case var .actionableStateResolved(payload) = event {
            if payload.resolvedRequestID == nil {
                guard let requestID = baseline?.actionableRequestID else { return }
                payload.resolvedRequestID = requestID
            }
            let requestContext = fallback ?? baseline
            if requestContext?.actionableRequestID == payload.resolvedRequestID {
                payload.resolvedRequestIssuedAt = requestContext?.actionableRequestAt
            }
            event = .actionableStateResolved(payload)
        }
        if let baseline, baseline != current {
            localState.apply(.sessionContextRestored(SessionContextRestored(session: baseline)))
        }
        localState.apply(event)
        broadcast([.event(event)], baseline: baseline)
    }

    private func hasSession(id: String) -> Bool {
        localState.session(id: id) != nil || localState.session(id: id) != nil
    }

    /// Catch up only the newly registered observer. Keep the session context
    /// with the pending hook: AppModel snapshots may not yet contain events
    /// missed before registration, and resolved hooks must not be replayed.
    private var pendingReplaySessions: [AgentSession] {
        pendingApprovals.values.compactMap(\.session)
            + pendingClaudeInteractions.values.compactMap(\.session)
            + pendingOpenCodeInteractions.values.compactMap(\.session)
    }

    private func registrationSessionID(_ event: AgentEvent) -> String {
        switch event {
        case let .replayed(event): return registrationSessionID(event)
        case let .sessionContextRestored(payload): return payload.session.id
        case let .sessionStarted(payload): return payload.sessionID
        case let .activityUpdated(payload): return payload.sessionID
        case let .permissionRequested(payload): return payload.sessionID
        case let .questionAsked(payload): return payload.sessionID
        case let .sessionCompleted(payload): return payload.sessionID
        case let .jumpTargetUpdated(payload): return payload.sessionID
        case let .sessionMetadataUpdated(payload): return payload.sessionID
        case let .claudeSessionMetadataUpdated(payload): return payload.sessionID
        case let .geminiSessionMetadataUpdated(payload): return payload.sessionID
        case let .openCodeSessionMetadataUpdated(payload): return payload.sessionID
        case let .cursorSessionMetadataUpdated(payload): return payload.sessionID
        case let .piSessionMetadataUpdated(payload): return payload.sessionID
        case let .hermesSessionMetadataUpdated(payload): return payload.sessionID
        case let .sessionHeartbeat(payload): return payload.sessionID
        case let .actionableStateResolved(payload): return payload.sessionID
        }
    }

    // Called after a command has installed its pending record. Remember this
    // even after resolution, so an old blocking card cannot be resurrected.
    private func markBlockingRegistrationEvents() {
        var pendingRequests = Set<RegistrationRequestKey>()
        for session in pendingReplaySessions {
            if let request = session.permissionRequest {
                pendingRequests.insert(RegistrationRequestKey(sessionID: session.id, requestID: request.id, isQuestion: false))
            }
            if let prompt = session.questionPrompt {
                pendingRequests.insert(RegistrationRequestKey(sessionID: session.id, requestID: prompt.id, isQuestion: true))
            }
        }
        for id in Array(clients.keys) {
            guard clients[id]?.awaitingRegistration == true else { continue }
            if !classifyRegistrationRequests(pendingRequests, client: &clients[id]!) {
                removeClient(id)
            }
        }
    }

    private func classifyRegistrationRequests(_ pendingRequests: Set<RegistrationRequestKey>, client: inout ClientConnection) -> Bool {
        let newRequests = pendingRequests.subtracting(client.blockingRegistrationRequests)
        guard !newRequests.isEmpty else { return true }
        let newIDs = Set(newRequests.map(\.requestID)).subtracting(client.blockingRequestIDs)
        let addedBytes = newIDs.count * 16 + newRequests.reduce(0) { $0 + $1.sessionID.utf8.count + 17 }
        guard addedBytes <= 8 * 1_024 * 1_024 - client.registrationBytes else { return false }
        client.registrationBytes += addedBytes
        client.blockingRequestIDs.formUnion(newIDs)
        client.blockingRegistrationRequests.formUnion(newRequests)
        for request in newRequests {
            for index in client.registrationRequestIndices.removeValue(forKey: request) ?? [] {
                client.registrationEvents[index].isBlocking = true
            }
        }
        return true
    }

    private func registrationRequestKey(_ event: AgentEvent) -> RegistrationRequestKey? {
        switch event.originalEvent {
        case let .permissionRequested(payload):
            RegistrationRequestKey(sessionID: payload.sessionID, requestID: payload.request.id, isQuestion: false)
        case let .questionAsked(payload):
            RegistrationRequestKey(sessionID: payload.sessionID, requestID: payload.prompt.id, isQuestion: true)
        default: nil
        }
    }

    private func replayStart(_ session: AgentSession) -> SessionStarted {
        return SessionStarted(
                sessionID: session.id,
                title: session.title,
                tool: session.tool,
                origin: session.origin,
                initialPhase: session.phase,
                summary: session.summary,
                timestamp: session.updatedAt,
                jumpTarget: session.jumpTarget,
                codexMetadata: session.codexMetadata,
                claudeMetadata: session.claudeMetadata,
                geminiMetadata: session.geminiMetadata,
                openCodeMetadata: session.openCodeMetadata,
                cursorMetadata: session.cursorMetadata,
                piMetadata: session.piMetadata,
                hermesMetadata: session.hermesMetadata,
                antigravityMetadata: session.antigravityMetadata,
                isRemote: session.isRemote
            )
    }

    private func replayTarget(_ retained: JumpTarget?, snapshot: JumpTarget?) -> JumpTarget? {
        guard var target = retained else { return snapshot }
        guard let snapshot else { return target }
        if target.terminalApp.caseInsensitiveCompare("Unknown") == .orderedSame,
           snapshot.terminalApp.caseInsensitiveCompare("Unknown") != .orderedSame {
            target = snapshot
        }
        guard target.terminalApp == snapshot.terminalApp else { return target }
        target.terminalSessionID = target.terminalSessionID ?? snapshot.terminalSessionID
        target.terminalTTY = target.terminalTTY ?? snapshot.terminalTTY
        target.warpPaneUUID = target.warpPaneUUID ?? snapshot.warpPaneUUID
        target.codexThreadID = target.codexThreadID ?? snapshot.codexThreadID
        target.tmuxTarget = target.tmuxTarget ?? snapshot.tmuxTarget
        target.tmuxSocketPath = target.tmuxSocketPath ?? snapshot.tmuxSocketPath
        return target
    }

    private func replayContext(_ retained: AgentSession) -> AgentSession {
        guard let current = localState.session(id: retained.id) else { return retained }
        var session = retained
        session.jumpTarget = replayTarget(retained.jumpTarget, snapshot: current.jumpTarget)
        SessionState.refreshCodexAppClassification(for: &session)
        session.codexMetadata = retained.codexMetadata ?? current.codexMetadata
        session.claudeMetadata = retained.claudeMetadata ?? current.claudeMetadata
        session.geminiMetadata = retained.geminiMetadata ?? current.geminiMetadata
        session.openCodeMetadata = retained.openCodeMetadata ?? current.openCodeMetadata
        session.cursorMetadata = retained.cursorMetadata ?? current.cursorMetadata
        session.piMetadata = retained.piMetadata ?? current.piMetadata
        session.hermesMetadata = retained.hermesMetadata ?? current.hermesMetadata
        session.antigravityMetadata = retained.antigravityMetadata ?? current.antigravityMetadata
        return session
    }

    private func replayRegistrationEvents(
        _ backlog: [RegistrationEvent], baselines: [String: RegistrationBaseline],
        blockingRequestIDs: Set<UUID>, blockingRequests: Set<RegistrationRequestKey>, to clientID: UUID
    ) -> Set<String> {
        var initialized = Set<String>()
        for (eventIndex, entry) in backlog.enumerated() {
            guard !entry.isBlocking else { continue }
            let id = registrationSessionID(entry.event)
            var event = entry.event
            if !initialized.contains(id),
               let baseline = baselines[id], eventIndex >= baseline.eventIndex {
                if case .sessionStarted = event {} else {
                    var context = replayContext(baseline.session)
                    // Remove obsolete controls, but retain the waiting phase
                    // so queued cleanup still applies its summary and clocks.
                    if let request = context.permissionRequest,
                       blockingRequests.contains(RegistrationRequestKey(sessionID: id, requestID: request.id, isQuestion: false)) {
                        context.permissionRequest = nil
                    }
                    if let prompt = context.questionPrompt,
                       blockingRequests.contains(RegistrationRequestKey(sessionID: id, requestID: prompt.id, isQuestion: true)) {
                        context.questionPrompt = nil
                    }
                    send(.event(.sessionContextRestored(SessionContextRestored(session: context))), to: clientID)
                    initialized.insert(id)
                }
            }
            let snapshotTarget = localState.session(id: id)?.jumpTarget
            switch event {
            case var .sessionStarted(payload):
                var state = SessionState()
                state.apply(event)
                if let retained = state.session(id: id) {
                    payload = replayStart(replayContext(retained))
                }
                event = .sessionStarted(payload)
                initialized.insert(id)
            case var .jumpTargetUpdated(payload):
                payload.jumpTarget = replayTarget(payload.jumpTarget, snapshot: snapshotTarget) ?? payload.jumpTarget
                event = .jumpTargetUpdated(payload)
            case var .hermesSessionMetadataUpdated(payload):
                if payload.jumpTarget != nil {
                    payload.jumpTarget = replayTarget(payload.jumpTarget, snapshot: snapshotTarget)
                }
                event = .hermesSessionMetadataUpdated(payload)
            case let .actionableStateResolved(payload):
                if entry.resumesAfterOmittedRequest,
                   let requestID = payload.resolvedRequestID, blockingRequestIDs.contains(requestID) {
                    // The blocking request is omitted from replay. Receivers
                    // that never saw it still need its resolved running state.
                    event = .activityUpdated(SessionActivityUpdated(
                        sessionID: payload.sessionID, summary: payload.summary, phase: .running,
                        timestamp: payload.timestamp, resolvedRequestID: requestID,
                        resolvedRequestIssuedAt: payload.resolvedRequestIssuedAt
                    ))
                }
            default: break
            }
            send(.event(.replayed(event)), to: clientID)
        }
        return initialized
    }

    private func replayPendingInteractions(to clientID: UUID, restored: Set<String>) {
        for saved in pendingReplaySessions.sorted(by: { $0.id < $1.id }) {
            var session = replayContext(saved)
            if session.permissionRequest != nil { session.phase = .waitingForApproval }
            else if session.questionPrompt != nil { session.phase = .waitingForAnswer }
            if !restored.contains(session.id) {
                send(.event(.sessionContextRestored(SessionContextRestored(session: session))), to: clientID)
            }

            if let request = session.permissionRequest {
                send(.event(.permissionRequested(PermissionRequested(
                    sessionID: session.id,
                    request: request,
                    timestamp: session.updatedAt
                ))), to: clientID)
            } else if let prompt = session.questionPrompt {
                send(.event(.questionAsked(QuestionAsked(
                    sessionID: session.id,
                    prompt: prompt,
                    timestamp: session.updatedAt
                ))), to: clientID)
            }
        }
    }

    private func send(_ envelope: BridgeEnvelope, to clientID: UUID) {
        guard let outputBytes = clients[clientID]?.outputBytes else { return }
        guard let data = try? BridgeCodec.encodeLine(envelope),
              data.count <= 8 * 1_024 * 1_024 - outputBytes else {
            removeClient(clientID)
            return
        }
        // The serial queue owns this dictionary. Keep the stored array unique
        // while appending an entire registration backlog.
        enqueueOutput(data, client: &clients[clientID]!, clientID: clientID)
    }

    private func enqueueOutput(_ data: Data, client: inout ClientConnection, clientID: UUID) {
        client.output.append(OutputFrame(data: data, deadline: .now() + .seconds(1)))
        client.outputBytes += data.count
        if client.writeSource == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: client.fileDescriptor, queue: queue)
            let group = client.sourceGroup
            group.enter()
            source.setCancelHandler { group.leave() }
            source.setEventHandler { [weak self] in self?.drainOutput(to: clientID) }
            client.writeSource = source
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                guard let self, let first = self.clients[clientID]?.output.first else { return }
                if DispatchTime.now() >= first.deadline {
                    self.removeClient(clientID)
                } else {
                    self.clients[clientID]?.outputTimer?.schedule(deadline: first.deadline)
                }
            }
            client.outputTimer = timer
            timer.schedule(deadline: client.output[0].deadline)
            source.resume()
            timer.resume()
        }
    }

    private func drainOutput(to clientID: UUID) {
        guard clients[clientID] != nil else { return }
        let keepClient = drainOutput(client: &clients[clientID]!)
        if !keepClient { removeClient(clientID) }
    }

    private func drainOutput(client: inout ClientConnection) -> Bool {
        var budget = 65_536
        while budget > 0, var frame = client.output.first {
            guard DispatchTime.now() < frame.deadline else {
                return false
            }
            let count = min(budget, frame.data.count - frame.offset)
            let written = frame.data.withUnsafeBytes {
                Darwin.write(client.fileDescriptor, $0.baseAddress!.advanced(by: frame.offset), count)
            }
            if written == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) { break }
            if written == -1 && errno == EINTR { break }
            guard written > 0 else { return false }
            frame.offset += written
            budget -= written
            client.outputBytes -= written
            if frame.offset == frame.data.count { client.output.removeFirst() }
            else { client.output[0] = frame }
        }
        if let next = client.output.first {
            client.outputTimer?.schedule(deadline: next.deadline)
        } else {
            if client.hasReadEOF {
                return false
            }
            client.writeSource?.cancel()
            client.outputTimer?.cancel()
            client.writeSource = nil
            client.outputTimer = nil
        }
        return true
    }

    /// Sends events only to clients registered as observers. Hook helpers
    /// never register: they wait for their own response, and may still be
    /// writing a large command and not reading yet. They receive only their
    /// own response; output backpressure is handled per connection (#777).
    private func broadcast(_ envelopes: [BridgeEnvelope], baseline: AgentSession?) {
        for envelope in envelopes {
            guard case let .event(event) = envelope,
                  let data = try? BridgeCodec.encodeLine(.event(.replayed(event))) else { continue }
            for id in Array(clients.keys) {
                guard clients[id]?.awaitingRegistration == true else { continue }
                if !retainRegistrationEvent(event, encodedBytes: data.count, baseline: baseline, client: &clients[id]!) {
                    removeClient(id)
                }
            }
        }
        let clientIDs = clients.values
            .filter { $0.role == .observer && !$0.hasReadEOF }
            .map(\.id)

        for clientID in clientIDs {
            for envelope in envelopes {
                send(envelope, to: clientID)
            }
        }
    }

    /// Mutate in place so appending does not copy the retained event array or
    /// request index through a second ClientConnection value.
    private func retainRegistrationEvent(
        _ event: AgentEvent, encodedBytes: Int, baseline: AgentSession?, client: inout ClientConnection
    ) -> Bool {
        let sessionID = registrationSessionID(event)
        let needsBaseline = client.registrationBaselines[sessionID] == nil
            && !client.registrationStartedSessionIDs.contains(sessionID)
        let savedBaseline = needsBaseline ? baseline : nil
        let baselineBytes = savedBaseline.flatMap {
            try? BridgeCodec.encodeLine(.event(.sessionContextRestored(SessionContextRestored(session: $0)))).count
        } ?? 0
        let requestKey = registrationRequestKey(event)
        let isBlocking = requestKey.map { client.blockingRegistrationRequests.contains($0) } ?? false
        let indexBytes = requestKey.map {
            isBlocking ? 0 : MemoryLayout<Int>.size
                + (client.registrationRequestIndices[$0] == nil ? $0.sessionID.utf8.count + 17 : 0)
        } ?? 0
        guard encodedBytes + baselineBytes + indexBytes <= 8 * 1_024 * 1_024 - client.registrationBytes else { return false }
        var entry = RegistrationEvent(event: event)
        entry.isBlocking = isBlocking
        if case .actionableStateResolved = event, let baseline,
           baseline.phase.requiresAttention, SessionState(sessions: [baseline]).accepts(event),
           localState.session(id: sessionID)?.phase == .running {
            entry.resumesAfterOmittedRequest = true
        }
        let eventIndex = client.registrationEvents.count
        client.registrationEvents.append(entry)
        client.registrationBytes += encodedBytes + baselineBytes + indexBytes
        if let requestKey, !isBlocking {
            client.registrationRequestIndices[requestKey, default: []].append(eventIndex)
        }
        if case .sessionStarted = event { client.registrationStartedSessionIDs.insert(sessionID) }
        if let savedBaseline {
            client.registrationBaselines[sessionID] = RegistrationBaseline(session: savedBaseline, eventIndex: eventIndex)
        }
        return true
    }

    private func removeClient(_ clientID: UUID) {
        guard let client = clients.removeValue(forKey: clientID) else {
            return
        }

        let pendingSessionIDs = pendingApprovals.compactMap { entry -> String? in
            let (sessionID, pendingApproval) = entry
            return pendingApproval.clientID == clientID ? sessionID : nil
        }

        for sessionID in pendingSessionIDs {
            let pending = pendingApprovals.removeValue(forKey: sessionID)
            emit(
                .actionableStateResolved(
                    ActionableStateResolved(
                        sessionID: sessionID,
                        summary: "Hook process disconnected.",
                        timestamp: .now,
                        resolvedRequestID: pending?.session?.actionableRequestID
                    )
                ), fallback: pending?.session
            )
        }

        let pendingClaudeSessionIDs = pendingClaudeInteractions.compactMap { entry -> String? in
            let (sessionID, pendingInteraction) = entry
            return pendingInteraction.clientID == clientID ? sessionID : nil
        }

        for sessionID in pendingClaudeSessionIDs {
            let pending = pendingClaudeInteractions.removeValue(forKey: sessionID)
            emit(
                .actionableStateResolved(
                    ActionableStateResolved(
                        sessionID: sessionID,
                        summary: "Hook process disconnected.",
                        timestamp: .now,
                        resolvedRequestID: pending?.session?.actionableRequestID
                    )
                ), fallback: pending?.session
            )
        }

        let pendingOpenCodeSessionIDs = pendingOpenCodeInteractions.compactMap { entry -> String? in
            let (sessionID, pendingInteraction) = entry
            return pendingInteraction.clientID == clientID ? sessionID : nil
        }

        for sessionID in pendingOpenCodeSessionIDs {
            let pending = pendingOpenCodeInteractions.removeValue(forKey: sessionID)
            emit(
                .actionableStateResolved(
                    ActionableStateResolved(
                        sessionID: sessionID,
                        summary: "Plugin process disconnected.",
                        timestamp: .now,
                        resolvedRequestID: pending?.session?.actionableRequestID
                    )
                ), fallback: pending?.session
            )
        }

        let pendingCursorSessionIDs = pendingCursorInteractions.compactMap { entry -> String? in
            let (sessionID, pendingInteraction) = entry
            return pendingInteraction.clientID == clientID ? sessionID : nil
        }

        for sessionID in pendingCursorSessionIDs {
            pendingCursorInteractions.removeValue(forKey: sessionID)
            emit(
                .actionableStateResolved(
                    ActionableStateResolved(
                        sessionID: sessionID,
                        summary: "Hook process disconnected.",
                        timestamp: .now
                    )
                )
            )
        }

        client.writeSource?.cancel()
        client.outputTimer?.cancel()
        client.readSource.cancel()
    }
}

private extension ClaudeHookEventName {
    var isSubagentLifecycle: Bool {
        self == .subagentStart || self == .subagentStop
    }
}
