import Darwin
import Foundation
import Testing
@testable import OpenIslandCore

/// Exercises live request resolution without registration catch-up. These
/// contracts must hold before the separate bridge transport fix is installed.
struct SessionInteractionIntegrationTests {
    @Test(arguments: ["codex-permission", "claude-permission", "claude-question", "opencode-permission", "opencode-question"])
    func staleCommandsCannotResolveReplacementHelper(kind: String) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let observer = try connect(to: url)
        defer { close(observer) }
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        _ = try readUntil(from: observer) { if case .response = $0 { return true }; return false }
        let client = BridgeCommandClient(socketURL: url)
        let id = "replacement-helper"
        let isQuestion = kind.hasSuffix("question")
        let hook: BridgeCommand
        if kind == "codex-permission" {
            hook = .processCodexHook(CodexHookPayload(cwd: "/tmp", hookEventName: .permissionRequest,
                model: "test", permissionMode: .default, sessionID: id, transcriptPath: nil))
        } else if kind.hasPrefix("opencode") {
            hook = .processOpenCodeHook(OpenCodeHookPayload(hookEventName: isQuestion ? .questionAsked : .permissionRequest,
                sessionID: id, cwd: "/tmp", toolName: "Bash", questionText: "Choose"))
        } else {
            hook = .processClaudeHook(ClaudeHookPayload(cwd: "/tmp", hookEventName: .permissionRequest, sessionID: id,
                toolName: isQuestion ? "AskUserQuestion" : "Bash",
                toolInput: isQuestion ? .object(["questions": .array([.object([
                    "question": .string("Choose"), "header": .string("Choice"),
                    "options": .array([.object(["label": .string("Yes")])]),
                ])])]) : .object(["command": .string("pwd")])))
        }
        func action(_ requestID: UUID?) -> BridgeCommand {
            isQuestion
                ? .answerQuestion(sessionID: id, response: QuestionPromptResponse(answer: "Yes"), requestID: requestID)
                : .resolvePermission(sessionID: id, resolution: .allowOnce(), requestID: requestID)
        }
        var previousRequestID: UUID?
        for _ in 0..<2 {
            let helper = try connect(to: url)
            defer { close(helper) }
            try writeAll(BridgeCodec.encodeLine(.command(hook)), to: helper)
            _ = try readUntil(from: observer) {
                if case .event(.permissionRequested) = $0 { return true }
                if case .event(.questionAsked) = $0 { return true }
                return false
            }
            let pending = try #require(server.sessionStateSnapshotForTests().session(id: id))
            let requestID = try #require(pending.actionableRequestID)
            try #require(pending.phase == (isQuestion ? .waitingForAnswer : .waitingForApproval))
            #expect(requestID != previousRequestID)
            // Preserve the helper's identity despite a stale app snapshot.
            server.updateStateSnapshot(SessionState())
            #expect(server.sessionStateSnapshotForTests().session(id: id) == nil)
            let wrongKind: BridgeCommand = isQuestion
                ? .resolvePermission(sessionID: id, resolution: .allowOnce(), requestID: requestID)
                : .answerQuestion(sessionID: id, response: QuestionPromptResponse(answer: "Wrong"), requestID: requestID)
            for command in [action(previousRequestID ?? UUID()), action(nil), wrongKind] {
                #expect(try client.send(command, timeout: 5) == .acknowledged)
                // No resolution, snapshot restoration or helper directive is allowed.
                #expect(server.sessionStateSnapshotForTests().session(id: id) == nil)
            }
            #expect(try client.send(action(requestID), timeout: 5) == .acknowledged)
            let replies = try readUntil(from: helper) { if case .response = $0 { return true }; return false }
            #expect(replies.contains { if case .response = $0 { return true }; return false })
            let resolved = try #require(server.sessionStateSnapshotForTests().session(id: id))
            #expect(resolved.actionableRequestID == nil)
            #expect(resolved.phase == .running)
            // Repeating a successfully handled command must also be harmless.
            #expect(try client.send(action(requestID), timeout: 5) == .acknowledged)
            #expect(server.sessionStateSnapshotForTests().session(id: id) == resolved)
            previousRequestID = requestID
        }
    }

    @Test(arguments: [false, true])
    func staleCommandsCannotClearReplacementWithoutHelper(isQuestion: Bool) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let client = BridgeCommandClient(socketURL: url)
        let pending = AgentSession(id: "no-helper", title: "Waiting", tool: .hermes,
            phase: isQuestion ? .waitingForAnswer : .waitingForApproval, summary: "Waiting", updatedAt: .now,
            permissionRequest: isQuestion ? nil : PermissionRequest(title: "Tool", summary: "Approve", affectedPath: ""),
            questionPrompt: isQuestion ? QuestionPrompt(title: "Choose", options: ["Yes"]) : nil)
        server.updateStateSnapshot(SessionState(sessions: [pending]))
        for requestID in [UUID(), nil] {
            let command: BridgeCommand = isQuestion
                ? .answerQuestion(sessionID: pending.id, response: QuestionPromptResponse(answer: "Yes"), requestID: requestID)
                : .resolvePermission(sessionID: pending.id, resolution: .allowOnce(), requestID: requestID)
            #expect(try client.send(command, timeout: 5) == .acknowledged)
            #expect(server.sessionStateSnapshotForTests().session(id: pending.id) == pending)
        }
    }

    @Test
    func codexHookPreservesTurnIdentityOnTheWire() throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let observer = try connect(to: url)
        defer { close(observer) }
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        _ = try readUntil(from: observer) { if case .response = $0 { return true }; return false }
        let client = BridgeCommandClient(socketURL: url)
        let prompt = CodexHookPayload(cwd: "/tmp", hookEventName: .userPromptSubmit, model: "test", permissionMode: .default,
                                      sessionID: "wire-turn", transcriptPath: nil, turnID: "turn-A")
        #expect(try client.send(.processCodexHook(prompt), timeout: 5) == .acknowledged)
        let started = try readUntil(from: observer) { if case .event(.activityUpdated) = $0 { return true }; return false }
        guard case let .event(.activityUpdated(activity)) = started.last else { Issue.record("Missing activity"); return }
        #expect(activity.codexTurnID == "turn-A")
        #expect(activity.startsNewTurn == true)
        let stop = CodexHookPayload(cwd: "/tmp", hookEventName: .stop, model: "test", permissionMode: .default,
                                    sessionID: "wire-turn", transcriptPath: nil, turnID: "turn-A")
        #expect(try client.send(.processCodexHook(stop), timeout: 5) == .acknowledged)
        let ended = try readUntil(from: observer) { if case .event(.sessionCompleted) = $0 { return true }; return false }
        guard case let .event(.sessionCompleted(completion)) = ended.last else { Issue.record("Missing completion"); return }
        #expect(completion.codexTurnID == "turn-A")
    }
    @Test(arguments: [false, true], [false, true])
    func permissionWithoutHelperPublishesCleanup(isPlaceholder: Bool, approved: Bool) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let observer = try connect(to: url)
        defer { close(observer) }
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        _ = try readUntil(from: observer) { if case .response = $0 { return true }; return false }

        let id = "permission-without-helper"
        let timestamp = Date(timeIntervalSince1970: 10_000)
        var receiver = SessionState(sessions: [AgentSession(
            id: id, title: "Approval", tool: isPlaceholder ? .codex : .hermes,
            phase: .running, summary: "Working", updatedAt: timestamp
        )])
        let permission: AgentEvent
        if isPlaceholder {
            let status = try JSONDecoder().decode(CodexThreadStatus.self, from: Data("""
            {"type":"active","activeFlags":["waitingOnApproval"]}
            """.utf8))
            permission = try #require(CodexAppServerStatusReducer.events(
                threadID: id, status: status, session: receiver.session(id: id), at: timestamp
            ).first)
        } else {
            let payload = HermesHookPayload(hookEventName: .preApprovalRequest, sessionID: id, cwd: "/tmp")
            permission = .permissionRequested(PermissionRequested(
                sessionID: id, request: try #require(payload.hitlPermissionRequest), timestamp: timestamp
            ))
        }
        receiver.apply(permission)
        let pending = try #require(receiver.session(id: id))
        let relay = WatchNotificationRelay(eventSink: { _ in })
        relay.notifyEvent(permission, session: pending)
        #expect(relay.pendingRequestCountForTests(sessionID: id) == 1)
        // AppModel retains this identity while dispatching the command.
        server.updateStateSnapshot(receiver)
        let resolution: PermissionResolution = approved ? .allowOnce() : .deny(message: nil, interrupt: false)
        #expect(try BridgeCommandClient(socketURL: url).send(
            .resolvePermission(sessionID: id, resolution: resolution, requestID: pending.actionableRequestID), timeout: 5
        ) == .acknowledged)
        let envelopes = try readUntil(from: observer) {
            if case .event(.actionableStateResolved) = $0 { return true }; return false
        }
        let event = try #require(envelopes.compactMap { envelope -> AgentEvent? in
            if case let .event(event) = envelope { return event }; return nil
        }.last)
        guard case let .actionableStateResolved(cleanup) = event else {
            Issue.record("Expected permission cleanup")
            return
        }
        #expect(cleanup.resolvedRequestID == pending.actionableRequestID)
        #expect(cleanup.resolvedRequestIssuedAt == pending.actionableRequestAt)
        receiver.apply(event)
        relay.notifyEvent(event, session: receiver.session(id: id))
        #expect(receiver.session(id: id)?.actionableRequestID == nil)
        #expect(receiver.session(id: id)?.summary == "Permission request is no longer active.")
        #expect(relay.pendingRequestCountForTests(sessionID: id) == 0)
    }

    @Test(arguments: ["codex-permission", "claude-permission", "claude-question", "opencode-permission", "opencode-question"], [false, true])
    func liveResolutionRetainsRequestIdentityAfterSnapshotLoss(kind: String, disconnected: Bool) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let observer = try connect(to: url)
        defer { close(observer) }
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        _ = try readUntil(from: observer) { if case .response = $0 { return true }; return false }

        let id = "live-resolution"
        let isQuestion = kind.hasSuffix("question")
        let hook: BridgeCommand
        if kind == "codex-permission" {
            hook = .processCodexHook(CodexHookPayload(
                cwd: "/tmp", hookEventName: .permissionRequest, model: "test",
                permissionMode: .default, sessionID: id, transcriptPath: nil
            ))
        } else if kind.hasPrefix("opencode") {
            hook = .processOpenCodeHook(OpenCodeHookPayload(
                hookEventName: isQuestion ? .questionAsked : .permissionRequest,
                sessionID: id, cwd: "/tmp", toolName: "Bash", questionText: "Choose"
            ))
        } else {
            hook = .processClaudeHook(ClaudeHookPayload(
                cwd: "/tmp", hookEventName: .permissionRequest, sessionID: id,
                toolName: isQuestion ? "AskUserQuestion" : "Bash",
                toolInput: isQuestion ? .object(["questions": .array([.object([
                    "question": .string("Choose"), "header": .string("Env"),
                    "options": .array([.object(["label": .string("Staging")])]),
                ])])]) : .object(["command": .string("pwd")])
            ))
        }
        let helper = try connect(to: url)
        defer { close(helper) }
        try writeAll(BridgeCodec.encodeLine(.command(hook)), to: helper)
        let initialEvents = try readUntil(from: observer) {
            if case .event(.permissionRequested) = $0 { return true }
            if case .event(.questionAsked) = $0 { return true }
            return false
        }
        var receiver = SessionState()
        for envelope in initialEvents {
            if case let .event(event) = envelope { receiver.apply(event) }
        }
        let pending = try #require(receiver.session(id: id))
        let requestID = try #require(pending.actionableRequestID)
        #expect(pending.phase == (isQuestion ? .waitingForAnswer : .waitingForApproval))
        // The app's next snapshot can lack the request even though the helper
        // is still waiting. The server's pending record owns its identity.
        server.updateStateSnapshot(SessionState())
        // Synchronize with the serial queue before disconnecting. Otherwise the
        // disconnect may be consumed inside the prior broadcast, before loss.
        #expect(server.sessionStateSnapshotForTests().session(id: id) == nil)
        if disconnected {
            try #require(shutdown(helper, SHUT_RDWR) == 0)
        } else {
            let command: BridgeCommand = isQuestion
                ? .answerQuestion(sessionID: id, response: QuestionPromptResponse(answer: "Staging"), requestID: requestID)
                : .resolvePermission(sessionID: id, resolution: .allowOnce(), requestID: requestID)
            #expect(try BridgeCommandClient(socketURL: url).send(command, timeout: 5) == .acknowledged)
            let replies = try readUntil(from: helper) { if case .response = $0 { return true }; return false }
            #expect(replies.contains { if case .response = $0 { return true }; return false })
        }
        let events = try readUntil(from: observer) {
            guard case let .event(event) = $0 else { return false }
            switch event.originalEvent {
            case .actionableStateResolved: return true
            case let .activityUpdated(payload): return payload.resolvedRequestID != nil
            default: return false
            }
        }.compactMap { envelope -> AgentEvent? in
            if case let .event(event) = envelope { return event }
            return nil
        }
        let resolution = try #require(events.last)
        let resolvedID: UUID?
        let issuedAt: Date?
        switch resolution.originalEvent {
        case let .actionableStateResolved(payload):
            resolvedID = payload.resolvedRequestID
            issuedAt = payload.resolvedRequestIssuedAt
        case let .activityUpdated(payload):
            resolvedID = payload.resolvedRequestID
            issuedAt = payload.resolvedRequestIssuedAt
        default:
            Issue.record("Expected a correlated live resolution")
            return
        }
        #expect(!resolution.isReplay)
        #expect(resolvedID == requestID)
        #expect(issuedAt == pending.actionableRequestAt)
        for event in events { receiver.apply(event) }
        #expect(receiver.session(id: id)?.actionableRequestID == nil)
        #expect(receiver.session(id: id)?.phase == .running)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.actionableRequestID == nil)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .running)

        var newer = pending
        if isQuestion { newer.questionPrompt?.id = UUID() }
        else { newer.permissionRequest?.id = UUID() }
        newer.actionableRequestAt = pending.updatedAt.addingTimeInterval(60)
        newer.lastActivityAt = newer.actionableRequestAt
        var newerReceiver = SessionState(sessions: [newer])
        newerReceiver.apply(resolution)
        #expect(newerReceiver.session(id: id) == newer)
    }
}

private func connect(to url: URL) throws -> Int32 {
    let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor != -1 else { throw BridgeTransportError.systemCallFailed("socket", errno) }
    do {
        try disableSocketSigPipe(descriptor)
        try withUnixSocketAddress(path: url.path) { address, length in
            guard Darwin.connect(descriptor, address, length) != -1 else {
                throw BridgeTransportError.systemCallFailed("connect", errno)
            }
        }
        return descriptor
    } catch {
        close(descriptor)
        throw error
    }
}

private func readUntil(from descriptor: Int32, matches: (BridgeEnvelope) -> Bool) throws -> [BridgeEnvelope] {
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    guard setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) != -1 else {
        throw BridgeTransportError.systemCallFailed("setsockopt", errno)
    }
    var buffer = Data()
    var cursor = 0
    var envelopes: [BridgeEnvelope] = []
    var bytes = [UInt8](repeating: 0, count: 8_192)
    while true {
        let count = read(descriptor, &bytes, bytes.count)
        guard count > 0 else { throw BridgeTransportError.systemCallFailed("read", errno) }
        buffer.append(bytes, count: count)
        let messages = try BridgeCodec.decodeLines(from: &buffer, scanCursor: &cursor)
        envelopes += messages
        if messages.contains(where: matches) { return envelopes }
    }
}
