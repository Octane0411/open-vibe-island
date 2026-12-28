import Darwin
import Dispatch
import Foundation
import Testing
@testable import OpenIslandCore

/// Pins the bridge against clients that stop reading (#777).
///
/// `BridgeServer` runs every client on one serial queue and writes with
/// `writeAll`, which retries until the peer reads. A hook helper writes its
/// whole command before it reads anything. When the server broadcast every
/// event to every client, a helper still writing a large command filled up
/// with events it never asked for, the server waited on it, the helper waited
/// on the server, and every other hook timed out.
///
/// 1. Events go only to clients registered as observers, so a connected client
///    that never registers and never reads does not block other hooks.
/// 2. An unregistered client receives `hello` and its own responses, nothing
///    else. A registered observer still receives events, which also pins that
///    the role set by `registerClient` survives the server's read loop.
/// 3. `BridgeCommandClient.send` gives up on a write the server never drains
///    and throws, instead of retrying past its timeout forever.
/// 4. A late observer recovers pending interactions and their session context,
///    without replaying resolved requests or duplicating existing cards.
/// 5. Response reads use the remaining command deadline, including time spent
///    writing, and non-response envelopes cannot renew that deadline.
struct BridgeSlowClientTests {
    @Test(arguments: [false, true], [false, true])
    func baselineCleanupScopesSharedRequestIDs(isQuestion: Bool, existingReceiver: Bool) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let pendingHelper = try connectRawClient(to: url)
        defer { close(pendingHelper) }
        try writeAll(BridgeCodec.encodeLine(.command(.processOpenCodeHook(OpenCodeHookPayload(
            hookEventName: .questionAsked, sessionID: "blocking", cwd: "/tmp", questionText: "Choose"
        )))), to: pendingHelper)
        let deadline = Date.now.addingTimeInterval(5)
        while server.sessionStateSnapshotForTests().session(id: "blocking")?.questionPrompt == nil,
              Date.now < deadline { usleep(1_000) }
        let blocking = try #require(server.sessionStateSnapshotForTests().session(id: "blocking"))
        let prompt = try #require(blocking.questionPrompt)
        var nonblocking = AgentSession(id: "nonblocking", title: "Other", tool: .hermes,
            phase: isQuestion ? .waitingForAnswer : .waitingForApproval, summary: "Retain controls", updatedAt: blocking.updatedAt)
        if isQuestion { nonblocking.questionPrompt = prompt }
        else { nonblocking.permissionRequest = PermissionRequest(id: prompt.id, title: "Approve", summary: "Retain controls", affectedPath: "") }
        nonblocking.actionableRequestAt = blocking.actionableRequestAt
        server.updateStateSnapshot(SessionState(sessions: [blocking, nonblocking]))
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        _ = try BridgeCommandClient(socketURL: url).send(.processHermesHook(HermesHookPayload(
            hookEventName: .preAPIRequest, sessionID: nonblocking.id, cwd: "/tmp",
            extra: .object(["user_message": .string("Metadata update")])
        )))
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        var receiver = SessionState(sessions: existingReceiver ? [nonblocking] : [])
        for envelope in try readThroughResponse(from: observer) {
            if case let .event(event) = envelope { receiver.apply(event) }
        }
        #expect(receiver.session(id: nonblocking.id)?.actionableRequestID == prompt.id)
        #expect(receiver.session(id: nonblocking.id)?.phase == nonblocking.phase)
        #expect(receiver.session(id: nonblocking.id)?.permissionRequest == nonblocking.permissionRequest)
        #expect(receiver.session(id: nonblocking.id)?.questionPrompt == nonblocking.questionPrompt)
        #expect(receiver.session(id: blocking.id)?.questionPrompt?.id == prompt.id)
    }

    @Test
    func largeRegistrationBacklogRetainsNonblockingQuestions() throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        server.updateStateSnapshot(SessionState(sessions: [AgentSession(id: "backlog", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: .now)]))
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        let helper = try connectRawClient(to: url)
        defer { close(helper) }
        _ = try readThroughEnvelope(from: helper) { if case .hello = $0 { return true }; return false }
        let count = 1_000
        for index in 0..<count {
            try writeAll(BridgeCodec.encodeLine(.command(.requestQuestion(sessionID: "backlog",
                prompt: QuestionPrompt(title: "Question \(index)", options: ["Yes"])))), to: helper)
            #expect(try readThroughResponse(from: helper).last == .response(.acknowledged))
        }
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        let replay = try readThroughResponse(from: observer)
        let questions = replay.compactMap { envelope -> QuestionPrompt? in
            guard case let .event(event) = envelope, case let .questionAsked(payload) = event.originalEvent else { return nil }
            return payload.prompt
        }
        #expect(questions.count == count)
        #expect(questions.map(\.title) == (0..<count).map { "Question \($0)" })
        // Reuse the drained connection after multiple queue compactions.
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        #expect(try readThroughResponse(from: observer).last == .response(.acknowledged))
    }

    @Test(arguments: [false, true])
    func writeHalfClosedClientReceivesQueuedReplies(largeReplay: Bool) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let client = try connectRawClient(to: url)
        defer { close(client) }
        _ = try readThroughEnvelope(from: client) { if case .hello = $0 { return true }; return false }
        let title = String(repeating: "reply", count: 40_000)
        let command: BridgeCommand
        if largeReplay {
            let session = AgentSession(id: "half-close", title: "Codex", tool: .codex,
                phase: .running, summary: "Working", updatedAt: .now)
            server.updateStateSnapshot(SessionState(sessions: [session]))
            #expect(try BridgeCommandClient(socketURL: url).send(.requestQuestion(sessionID: session.id,
                prompt: QuestionPrompt(title: title, options: ["Yes"]))) == .acknowledged)
            command = .registerClient(role: .observer)
        } else {
            command = .processOpenCodeHook(OpenCodeHookPayload(hookEventName: .sessionStart, sessionID: "half-close", cwd: "/tmp"))
        }
        try writeAll(BridgeCodec.encodeLine(.command(command)), to: client)
        try #require(shutdown(client, SHUT_WR) == 0)
        let replies = try readThroughResponse(from: client)
        #expect(replies.last == .response(.acknowledged))
        if largeReplay {
            #expect(replies.contains {
                if case let .event(event) = $0, case let .questionAsked(payload) = event.originalEvent {
                    return payload.prompt.title == title
                }
                return false
            })
        }
        var byte: UInt8 = 0
        #expect(read(client, &byte, 1) == 0)
        #expect(try BridgeCommandClient(socketURL: url).send(.registerClient(role: .observer)) == .acknowledged)
    }

    @Test
    func replayedDisconnectDoesNotResumeAnAlreadyCompletedSession() throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let helper = try connectRawClient(to: url)
        defer { close(helper) }
        try writeAll(BridgeCodec.encodeLine(.command(.processCodexHook(CodexHookPayload(
            cwd: "/tmp", hookEventName: .permissionRequest, model: "test",
            permissionMode: .default, sessionID: "completed-before-disconnect", transcriptPath: nil
        )))), to: helper)
        let deadline = Date.now.addingTimeInterval(5)
        while server.sessionStateSnapshotForTests().session(id: "completed-before-disconnect")?.actionableRequestID == nil,
              Date.now < deadline { usleep(1_000) }
        let pending = try #require(server.sessionStateSnapshotForTests().session(id: "completed-before-disconnect"))
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        let monitor = try connectRawClient(to: url)
        defer { close(monitor) }
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: monitor)
        _ = try readThroughResponse(from: monitor)
        var completed = pending
        completed.phase = .completed
        completed.permissionRequest = nil
        completed.actionableRequestAt = nil
        completed.summary = "Already completed"
        completed.updatedAt = .now
        completed.lastCompletionAt = completed.updatedAt
        // Exact snapshot comparison needs the wire format's date precision.
        // Converting Date to epoch milliseconds can round by one floating bit.
        var encoded = try BridgeCodec.encodeLine(.event(.sessionContextRestored(SessionContextRestored(session: completed))))
        var cursor = 0
        let envelope = try #require(BridgeCodec.decodeLines(from: &encoded, scanCursor: &cursor).first)
        guard case let .event(.sessionContextRestored(context)) = envelope else {
            Issue.record("Expected session context")
            return
        }
        completed = context.session
        server.updateStateSnapshot(SessionState(sessions: [completed]))
        #expect(server.sessionStateSnapshotForTests().session(id: completed.id) == completed)
        #expect(shutdown(helper, SHUT_RDWR) == 0)
        _ = try readThroughEnvelope(from: monitor) {
            if case .event(.actionableStateResolved) = $0 { return true }
            return false
        }
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        let replay = try readThroughResponse(from: observer)
        for initial in [[], [completed]] {
            var receiver = SessionState(sessions: initial)
            for envelope in replay {
                if case let .event(event) = envelope { receiver.apply(event) }
            }
            #expect(receiver.session(id: completed.id) == completed)
        }
    }

    @Test(arguments: [PiAgentVariant.pi, .ohMyPi])
    func registrationReplayReopensResumedSessionForLiveHeartbeats(agent: PiAgentVariant) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let id = "resumed-during-registration"
        let endedAt = Date.now.addingTimeInterval(-60)
        var ended = AgentSession(
            id: id, title: "Ended", tool: agent.tool, origin: .live,
            attachmentState: .detached, phase: .completed, summary: "Ended", updatedAt: endedAt
        )
        ended.isHookManaged = true
        ended.isSessionEnded = true
        ended.processNotSeenCount = 7
        ended.lastHeartbeatAt = endedAt.addingTimeInterval(-1)
        var receiver = SessionState(sessions: [ended])
        server.updateStateSnapshot(receiver)
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        let helper = BridgeCommandClient(socketURL: url)
        #expect(try helper.send(.processPiHook(PiHookPayload(
            hookEventName: .sessionStart, agent: agent, sessionID: id, cwd: "/tmp"
        ))) == .acknowledged)
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        let replay = try readThroughResponse(from: observer)
        for envelope in replay {
            if case let .event(event) = envelope {
                #expect(event.isReplay)
                receiver.apply(event)
            }
        }
        let resumed = try #require(receiver.session(id: id))
        try #require(!resumed.isSessionEnded)
        #expect(!resumed.isProcessAlive)
        #expect(resumed.processNotSeenCount == 7)
        #expect(resumed.attachmentState == .detached)
        #expect((resumed.lastHeartbeatAt ?? .distantPast) > endedAt)

        // AppModel publishes its replay result back to the server. A stale
        // ended flag here would make the server silently drop new heartbeats.
        server.updateStateSnapshot(receiver)
        #expect(try helper.send(.processPiHook(PiHookPayload(
            hookEventName: .heartbeat, agent: agent, sessionID: id, cwd: "/tmp"
        ))) == .acknowledged)
        let live = try readThroughEnvelope(from: observer) {
            if case .event(.sessionHeartbeat) = $0 { return true }; return false
        }
        for envelope in live {
            if case let .event(event) = envelope {
                #expect(!event.isReplay)
                receiver.apply(event)
            }
        }
        let active = try #require(receiver.session(id: id))
        #expect(!active.isSessionEnded)
        #expect(active.isProcessAlive)
        #expect(active.processNotSeenCount == 0)
        #expect(active.isVisibleInIsland)
    }

    @Test(arguments: ["ended", "hook", "process"])
    func registrationReplayPreservesStartAndHeartbeatMonitoring(monitoring: String) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        let helper = BridgeCommandClient(socketURL: url)
        let id = "replayed-pi-monitoring"
        for kind in [PiHookEventName.sessionStart, .heartbeat] {
            #expect(try helper.send(.processPiHook(PiHookPayload(
                hookEventName: kind, agent: .pi, sessionID: id, cwd: "/tmp"
            ))) == .acknowledged)
        }
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        let events = try readThroughResponse(from: observer).compactMap { envelope -> AgentEvent? in
            if case let .event(event) = envelope { return event }; return nil
        }
        let start = try #require(events.first { if case .sessionStarted = $0.originalEvent { return true }; return false })
        let heartbeat = try #require(events.compactMap { event -> SessionHeartbeat? in
            if case let .sessionHeartbeat(payload) = event.originalEvent { return payload }; return nil
        }.first)
        #expect(events.allSatisfy { $0.isReplay })

        var receiver = SessionState()
        receiver.apply(start.originalEvent)
        var existing = try #require(receiver.session(id: id))
        existing.isHookManaged = monitoring != "process"
        existing.isSessionEnded = monitoring == "ended"
        existing.isProcessAlive = false
        existing.attachmentState = .detached
        existing.processNotSeenCount = 7
        existing.lastHeartbeatAt = heartbeat.timestamp.addingTimeInterval(1)
        existing.heartbeatReconnectStartedAt = heartbeat.timestamp.addingTimeInterval(2)
        receiver = SessionState(sessions: [existing])
        for event in events { receiver.apply(event) }
        let restored = try #require(receiver.session(id: id))
        #expect(restored.isHookManaged == existing.isHookManaged)
        #expect(restored.isSessionEnded == existing.isSessionEnded)
        #expect(!restored.isProcessAlive)
        #expect(restored.attachmentState == .detached)
        #expect(restored.processNotSeenCount == 7)
        #expect(restored.lastHeartbeatAt == existing.lastHeartbeatAt)
        #expect(restored.heartbeatReconnectStartedAt == existing.heartbeatReconnectStartedAt)
        #expect(restored.isVisibleInIsland == existing.isVisibleInIsland)

        var empty = SessionState()
        for event in events { empty.apply(event) }
        let recovered = try #require(empty.session(id: id))
        #expect(recovered.title == existing.title)
        #expect(!recovered.isProcessAlive)
        #expect(recovered.attachmentState == .stale)
        #expect(recovered.lastHeartbeatAt == heartbeat.timestamp)
    }

    @Test(arguments: ["codex-permission", "claude-permission", "claude-question", "opencode-permission", "opencode-question"], [0, 1, 2, 3])
    func disconnectedRequestReplayPreservesCleanupDetails(kind: String, scenario: Int) throws {
        let connectsBeforeRequest = scenario % 2 == 1
        let restoresOlderCompletion = scenario >= 2
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        var observer: Int32 = -1
        defer { if observer != -1 { close(observer) } }
        if connectsBeforeRequest {
            observer = try connectRawClient(to: url)
            _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        }
        let id = "disconnect-baseline"
        let hook: BridgeCommand
        if kind == "codex-permission" {
            hook = .processCodexHook(CodexHookPayload(
                cwd: "/tmp", hookEventName: .permissionRequest, model: "test",
                permissionMode: .default, sessionID: id, transcriptPath: nil
            ))
        } else if kind.hasPrefix("opencode") {
            hook = .processOpenCodeHook(OpenCodeHookPayload(
                hookEventName: kind.hasSuffix("question") ? .questionAsked : .permissionRequest,
                sessionID: id, cwd: "/tmp", toolName: "Bash", questionText: "Which environment?"
            ))
        } else {
            let isQuestion = kind.hasSuffix("question")
            hook = .processClaudeHook(ClaudeHookPayload(
                cwd: "/tmp", hookEventName: .permissionRequest, sessionID: id,
                toolName: isQuestion ? "AskUserQuestion" : "Bash",
                toolInput: isQuestion
                    ? .object(["questions": .array([.object([
                        "question": .string("Which environment?"),
                        "header": .string("Env"),
                        "options": .array([.object(["label": .string("Staging")])]),
                    ])])])
                    : .object(["command": .string("pwd")])
            ))
        }
        let helper = try connectRawClient(to: url)
        defer { close(helper) }
        try writeAll(BridgeCodec.encodeLine(.command(hook)), to: helper)
        let deadline = Date.now.addingTimeInterval(5)
        while server.sessionStateSnapshotForTests().session(id: id)?.actionableRequestID == nil,
              Date.now < deadline { usleep(1_000) }
        let pending = try #require(server.sessionStateSnapshotForTests().session(id: id))
        let requestID = try #require(pending.actionableRequestID)
        #expect(pending.phase == (kind.hasSuffix("question") ? .waitingForAnswer : .waitingForApproval))

        // Exercise both an already-pending baseline and a request that is
        // skipped from the backlog before its disconnect cleanup is replayed.
        if !connectsBeforeRequest {
            observer = try connectRawClient(to: url)
            _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        }
        let previouslyCompleted = AgentSession(id: id, title: pending.title, tool: pending.tool,
                                              phase: .completed, summary: "Earlier turn", updatedAt: pending.updatedAt.addingTimeInterval(-10))
        if restoresOlderCompletion {
            server.updateStateSnapshot(SessionState(sessions: [previouslyCompleted]))
            #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .completed)
        }
        #expect(shutdown(helper, SHUT_RDWR) == 0)
        while server.sessionStateSnapshotForTests().session(id: id)?.phase != .running,
              Date.now < deadline { usleep(1_000) }
        try #require(server.sessionStateSnapshotForTests().session(id: id)?.phase == .running)
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        let events = try readThroughResponse(from: observer).compactMap { envelope -> AgentEvent? in
            if case let .event(event) = envelope { return event }
            return nil
        }
        let cleanup = try #require(events.compactMap { event -> ActionableStateResolved? in
            if case let .actionableStateResolved(payload) = event.originalEvent { return payload }
            if case let .activityUpdated(payload) = event.originalEvent, payload.resolvedRequestID != nil {
                return ActionableStateResolved(sessionID: payload.sessionID, summary: payload.summary,
                                               timestamp: payload.timestamp, resolvedRequestID: payload.resolvedRequestID,
                                               resolvedRequestIssuedAt: payload.resolvedRequestIssuedAt)
            }
            return nil
        }.first)
        #expect(cleanup.resolvedRequestID == requestID)
        #expect(cleanup.summary == (kind.hasPrefix("opencode") ? "Plugin process disconnected." : "Hook process disconnected."))
        for initial in [[], [pending], [previouslyCompleted]] {
            var receiver = SessionState(sessions: initial)
            for event in events {
                // Obsolete controls must never become actionable on an empty receiver.
                if initial.isEmpty, case let .sessionContextRestored(payload) = event {
                    #expect(payload.session.actionableRequestID == nil)
                }
                receiver.apply(event)
            }
            let resolved = try #require(receiver.session(id: id))
            #expect(resolved.phase == .running)
            #expect(resolved.permissionRequest == nil)
            #expect(resolved.questionPrompt == nil)
            #expect(resolved.actionableRequestAt == nil)
            #expect(resolved.summary == cleanup.summary)
            #expect(resolved.updatedAt == cleanup.timestamp)
            #expect(resolved.lastActivityAt == cleanup.timestamp)
        }
        let laterCompletion = AgentSession(id: id, title: pending.title, tool: pending.tool,
            phase: .completed, summary: "Request turn finished", updatedAt: cleanup.timestamp)
        var completedReceiver = SessionState(sessions: [laterCompletion])
        for event in events { completedReceiver.apply(event) }
        #expect(completedReceiver.session(id: id)?.phase == .completed)
        #expect(completedReceiver.session(id: id)?.summary == laterCompletion.summary)
        #expect(completedReceiver.session(id: id)?.updatedAt == laterCompletion.updatedAt)
    }

    @Test(arguments: ["waitingOnApproval", "waitingOnUserInput"], [false, true])
    func appServerStatusCannotPreventPendingHookDisconnectCleanup(flag: String, missedHook: Bool) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        let helper = try connectRawClient(to: url)
        defer { close(helper) }
        try writeAll(BridgeCodec.encodeLine(.command(.processCodexHook(CodexHookPayload(
            cwd: "/tmp", hookEventName: .permissionRequest, model: "test",
            permissionMode: .default, sessionID: "status-disconnect", transcriptPath: nil
        )))), to: helper)
        let deadline = Date.now.addingTimeInterval(5)
        while server.sessionStateSnapshotForTests().session(id: "status-disconnect")?.permissionRequest == nil,
              Date.now < deadline { usleep(1_000) }
        var appState = server.sessionStateSnapshotForTests()
        let pending = try #require(appState.session(id: "status-disconnect"))
        let requestID = try #require(pending.actionableRequestID)
        if missedHook {
            var beforeRequest = pending
            beforeRequest.permissionRequest = nil
            beforeRequest.actionableRequestAt = nil
            beforeRequest.phase = .running
            appState = SessionState(sessions: [beforeRequest])
        }
        for event in CodexAppServerStatusReducer.events(
            threadID: pending.id, status: CodexThreadStatus(type: .active, activeFlags: [flag]),
            session: appState.session(id: pending.id), at: .now
        ) { appState.apply(event) }
        #expect((appState.session(id: pending.id)?.actionableRequestID == requestID) == !missedHook)
        #expect(appState.session(id: pending.id)?.actionableRequestIsStatusPlaceholder == missedHook)
        server.updateStateSnapshot(appState)
        #expect(shutdown(helper, SHUT_RDWR) == 0)
        while server.sessionStateSnapshotForTests().session(id: pending.id)?.phase != .running,
              Date.now < deadline { usleep(1_000) }
        #expect(server.sessionStateSnapshotForTests().session(id: pending.id)?.actionableRequestID == nil)
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        for envelope in try readThroughResponse(from: observer) {
            if case let .event(event) = envelope { appState.apply(event) }
        }
        #expect(appState.session(id: pending.id)?.actionableRequestID == nil)
        #expect(appState.session(id: pending.id)?.phase == .running)
    }

    @Test
    func historicalQuestionReplayPreservesADismissedReceiver() throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let helper = BridgeCommandClient(socketURL: url)
        _ = try helper.send(.processHermesHook(HermesHookPayload(
            hookEventName: .onSessionStart, sessionID: "history", cwd: "/tmp"
        )))
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        let prompt = QuestionPrompt(title: "Old question", options: ["Yes"])
        _ = try helper.send(.requestQuestion(sessionID: "history", prompt: prompt))
        _ = try helper.send(.answerQuestion(sessionID: "history", response: QuestionPromptResponse(answer: "Yes"), requestID: prompt.id))
        let session = try #require(server.sessionStateSnapshotForTests().session(id: "history"))
        var dismissed = SessionState(sessions: [session])
        dismissed.dismissSession(id: session.id)
        let beforeReplay = dismissed
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        let replay = try readThroughResponse(from: observer)
        #expect(replay.contains { envelope in
            if case .event(.replayed(.questionAsked)) = envelope { return true }
            return false
        })
        var empty = SessionState()
        for envelope in replay {
            if case let .event(event) = envelope {
                dismissed.apply(event)
                empty.apply(event)
            }
        }
        #expect(dismissed == beforeReplay)
        #expect(empty.session(id: session.id)?.phase == .running)
        #expect(empty.session(id: session.id)?.questionPrompt == nil)
    }

    @Test(arguments: [AgentTool.codex, .claudeCode, .openCode], ["allow", "deny", "disconnect"])
    func permissionResolutionReplaysForExistingReceiver(tool: AgentTool, outcome: String) throws {
        for hasStaleAction in [false, true] {
            try verifyPermissionResolution(tool: tool, outcome: outcome, hasStaleAction: hasStaleAction)
        }
    }

    private func verifyPermissionResolution(tool: AgentTool, outcome: String, hasStaleAction: Bool) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let id = "resolution-matrix"
        let hook: BridgeCommand
        switch tool {
        case .codex:
            hook = .processCodexHook(CodexHookPayload(
                cwd: "/tmp", hookEventName: .permissionRequest, model: "test",
                permissionMode: .default, sessionID: id, transcriptPath: nil
            ))
        case .openCode:
            hook = .processOpenCodeHook(OpenCodeHookPayload(
                hookEventName: .permissionRequest, sessionID: id, cwd: "/tmp", toolName: "Bash"
            ))
        default:
            hook = .processClaudeHook(ClaudeHookPayload(
                cwd: "/tmp", hookEventName: .permissionRequest, sessionID: id,
                toolName: "Bash", toolInput: .object(["command": .string("pwd")])
            ))
        }
        let helper = try connectRawClient(to: url)
        defer { close(helper) }
        try writeAll(BridgeCodec.encodeLine(.command(hook)), to: helper)
        let deadline = Date.now.addingTimeInterval(5)
        while server.sessionStateSnapshotForTests().session(id: id)?.permissionRequest == nil,
              Date.now < deadline { usleep(1_000) }
        let pending = try #require(server.sessionStateSnapshotForTests().session(id: id))
        let requestID = try #require(pending.permissionRequest?.id)
        var stale = pending
        stale.permissionRequest?.id = UUID()
        stale.updatedAt = pending.updatedAt.addingTimeInterval(-10)
        stale.lastActivityAt = stale.updatedAt
        stale.actionableRequestAt = stale.updatedAt
        var newer = pending
        newer.permissionRequest?.id = UUID()
        newer.updatedAt = pending.updatedAt.addingTimeInterval(60)
        newer.lastActivityAt = newer.updatedAt
        newer.actionableRequestAt = newer.updatedAt
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        let client = BridgeCommandClient(socketURL: url)

        // A misrouted answer must not consume a pending permission.
        #expect(try client.send(.answerQuestion(sessionID: id, response: QuestionPromptResponse(answer: "Wrong command"), requestID: requestID)) == .acknowledged)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.permissionRequest?.id == requestID)
        server.updateStateSnapshot(SessionState(sessions: hasStaleAction ? [stale] : []))
        if outcome == "disconnect" {
            #expect(shutdown(helper, SHUT_RDWR) == 0)
            while server.sessionStateSnapshotForTests().session(id: id)?.phase != .running,
                  Date.now < deadline { usleep(1_000) }
        } else {
            #expect(try client.send(.resolvePermission(
                sessionID: id, resolution: outcome == "deny" ? .deny(message: nil, interrupt: false) : .allowOnce(), requestID: requestID
            )) == .acknowledged)
            _ = try readThroughResponse(from: helper)
        }
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.permissionRequest == nil)
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        let replay = try readThroughResponse(from: observer)
        var resolvedIDs: [UUID] = []
        for envelope in replay {
            guard case let .event(event) = envelope else { continue }
            switch event.originalEvent {
            case let .activityUpdated(p): if let id = p.resolvedRequestID { resolvedIDs.append(id) }
            case let .sessionCompleted(p): if let id = p.resolvedRequestID { resolvedIDs.append(id) }
            case let .actionableStateResolved(p): if let id = p.resolvedRequestID { resolvedIDs.append(id) }
            default: break
            }
        }
        #expect(resolvedIDs == [requestID])
        for initial in [[], [stale], [pending], [newer]] {
            var receiver = SessionState(sessions: initial)
            for envelope in replay {
                if case let .event(event) = envelope { receiver.apply(event) }
            }
            if initial == [newer] {
                #expect(receiver.session(id: id)?.permissionRequest == newer.permissionRequest)
                #expect(receiver.session(id: id)?.phase == .waitingForApproval)
            } else {
                #expect(receiver.session(id: id)?.actionableRequestID == nil)
                #expect(receiver.session(id: id)?.phase == (outcome == "deny" ? .completed : .running))
            }
        }
    }

    @Test(arguments: [false, true])
    func replayDoesNotEraseExistingQuestionOrLiveness(existingReceiver: Bool) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let helper = BridgeCommandClient(socketURL: url)
        _ = try helper.send(.processHermesHook(HermesHookPayload(
            hookEventName: .onSessionStart, sessionID: "restore-question", cwd: "/tmp"
        )))
        let prompt = QuestionPrompt(title: "Keep this question", options: ["Yes"])
        _ = try helper.send(.requestQuestion(sessionID: "restore-question", prompt: prompt))
        let baseline = try #require(server.sessionStateSnapshotForTests().session(id: "restore-question"))
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        _ = try helper.send(.processHermesHook(HermesHookPayload(
            hookEventName: .preAPIRequest, sessionID: "restore-question", cwd: "/tmp",
            extra: .object(["user_message": .string("Metadata update")])
        )))
        var existing = baseline
        existing.isSessionEnded = true
        existing.isProcessAlive = false
        existing.processNotSeenCount = 7
        existing.attachmentState = .detached
        var recovered = existingReceiver ? SessionState(sessions: [existing]) : SessionState()
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        for envelope in try readThroughResponse(from: observer) {
            if case let .event(event) = envelope { recovered.apply(event) }
        }
        let result = try #require(recovered.session(id: baseline.id))
        #expect(result.questionPrompt == prompt)
        #expect(result.phase == .waitingForAnswer)
        if existingReceiver {
            #expect(result.isSessionEnded)
            #expect(!result.isProcessAlive)
            #expect(result.processNotSeenCount == 7)
            #expect(result.attachmentState == .detached)
        }
    }

    @Test
    func orphanEventDoesNotSuppressLaterPermissionContext() throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        _ = try BridgeCommandClient(socketURL: url).send(.resolvePermission(
            sessionID: "late-context", resolution: .allowOnce(), requestID: nil
        ))
        var snapshot = SessionState()
        snapshot.apply(.sessionStarted(SessionStarted(
            sessionID: "late-context", title: "Discovered", tool: .codex,
            summary: "Discovered", timestamp: .now
        )))
        server.updateStateSnapshot(snapshot)
        let helper = try connectRawClient(to: url)
        defer { close(helper) }
        try writeAll(BridgeCodec.encodeLine(.command(.processCodexHook(CodexHookPayload(
            cwd: "/tmp", hookEventName: .permissionRequest, model: "test",
            permissionMode: .default, sessionID: "late-context", transcriptPath: nil
        )))), to: helper)
        let deadline = Date().addingTimeInterval(3)
        while server.sessionStateSnapshotForTests().session(id: "late-context")?.permissionRequest == nil,
              Date() < deadline { usleep(1_000) }
        let expected = try #require(server.sessionStateSnapshotForTests().session(id: "late-context")?.permissionRequest)
        server.updateStateSnapshot(SessionState())
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        var recovered = SessionState()
        for envelope in try readThroughResponse(from: observer) {
            if case let .event(event) = envelope { recovered.apply(event) }
        }
        #expect(recovered.session(id: "late-context")?.permissionRequest == expected)
    }

    @Test(arguments: [200_000, 9 * 1_024 * 1_024])
    func observerOutputPreservesPartialFramesOrDisconnectsOnOverflow(size: Int) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let helper = BridgeCommandClient(socketURL: url)
        _ = try helper.send(.processHermesHook(HermesHookPayload(
            hookEventName: .onSessionStart, sessionID: "output", cwd: "/tmp"
        )))
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        let registration = try BridgeCodec.encodeLine(.command(.registerClient(role: .observer)))
        try writeAll(registration, to: observer)
        _ = try readThroughResponse(from: observer)
        let prompt = QuestionPrompt(title: String(repeating: "x", count: size), options: ["Yes"])
        #expect(try helper.send(.requestQuestion(sessionID: "output", prompt: prompt), timeout: 5) == .acknowledged)
        if size > 8 * 1_024 * 1_024 {
            var byte: UInt8 = 0
            #expect(read(observer, &byte, 1) == 0)
        } else {
            try writeAll(registration, to: observer)
            let reply = try readThroughResponse(from: observer)
            #expect(reply.count == 2)
            if case let .event(.questionAsked(payload)) = reply.first {
                #expect(payload.prompt == prompt)
            } else { Issue.record("Missing intact question frame") }
            #expect(reply.last == .response(.acknowledged))
        }
        #expect(try helper.send(.processHermesHook(HermesHookPayload(
            hookEventName: .onSessionEnd, sessionID: "output", cwd: "/tmp"
        ))) == .acknowledged)
    }

    @Test(arguments: [false, true])
    func replayPreservesContextAcrossPartialSnapshotAndQueuedTargetUpdate(repaired: Bool) throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        let helper = BridgeCommandClient(socketURL: url)
        for (event, tty) in [(CodexHookEventName.sessionStart, "old"), (.userPromptSubmit, "new")] {
            _ = try helper.send(.processCodexHook(CodexHookPayload(
                cwd: "/tmp", hookEventName: event, model: "test", permissionMode: .default,
                sessionID: "context", terminalApp: "Unknown", terminalTTY: tty,
                transcriptPath: nil, prompt: "Retained prompt"
            )))
        }
        let expected = try #require(server.sessionStateSnapshotForTests().session(id: "context"))
        var partial = expected
        partial.codexMetadata = nil
        partial.jumpTarget = repaired ? JumpTarget(
            terminalApp: "Codex.app", workspaceName: "tmp", paneTitle: "thread",
            workingDirectory: "/tmp", codexThreadID: "repaired-thread"
        ) : nil
        server.updateStateSnapshot(SessionState(sessions: [partial]))
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        var recovered = SessionState()
        for envelope in try readThroughResponse(from: observer) {
            if case let .event(event) = envelope { recovered.apply(event) }
        }
        let session = try #require(recovered.session(id: "context"))
        #expect(session.codexMetadata == expected.codexMetadata)
        #expect(session.jumpTarget == (repaired ? partial.jumpTarget : expected.jumpTarget))
    }

    @Test
    func completionReplayIncludesSessionThatStartedBeforeConnection() throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        defer { server.stop() }
        let helper = BridgeCommandClient(socketURL: url)
        _ = try helper.send(.processHermesHook(HermesHookPayload(
            hookEventName: .onSessionStart, sessionID: "before-connect", cwd: "/tmp"
        )))
        let observer = try connectRawClient(to: url)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        _ = try helper.send(.processHermesHook(HermesHookPayload(
            hookEventName: .postLLMCall, sessionID: "before-connect", cwd: "/tmp",
            extra: .object(["assistant_response": .string("Recovered")])
        )))
        server.updateStateSnapshot(SessionState())
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        let replay = try readThroughResponse(from: observer)
        let oldCompletion = AgentSession(
            id: "before-connect", title: "Previous turn", tool: .hermes,
            phase: .completed, summary: "Already seen", updatedAt: .now.addingTimeInterval(-60)
        )
        let newerCompletion = AgentSession(
            id: oldCompletion.id, title: "Newer turn", tool: .hermes,
            phase: .completed, summary: "Newer result", updatedAt: .now.addingTimeInterval(60),
            hermesMetadata: HermesSessionMetadata(lastAssistantMessage: "Newer reply")
        )
        for initialSessions in [[], [oldCompletion], [newerCompletion]] {
            var state = SessionState(sessions: initialSessions)
            var notifications = 0
            for _ in 0..<2 {
                for envelope in replay {
                    if case let .event(event) = envelope {
                        if case let .sessionCompleted(payload) = event.originalEvent, state.isNewCompletion(payload) {
                            notifications += 1
                        }
                        state.apply(event)
                    }
                }
            }
            #expect(notifications == (initialSessions == [newerCompletion] ? 0 : 1))
            #expect(state.session(id: "before-connect")?.phase == .completed)
            #expect(state.session(id: "before-connect")?.summary == (initialSessions == [newerCompletion] ? "Newer result" : "Recovered"))
            #expect(state.session(id: "before-connect")?.hermesMetadata?.lastAssistantMessage == (initialSessions == [newerCompletion] ? "Newer reply" : "Recovered"))
        }
    }

    @Test
    func stalledRegisteredObserverDoesNotBlockHelpers() throws {
        let url = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: url)
        try server.start()
        let observer = try connectRawClient(to: url)
        defer { close(observer); server.stop() }
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        _ = try readThroughResponse(from: observer)
        for index in 0..<40 {
            #expect(try BridgeCommandClient(socketURL: url).send(.processHermesHook(HermesHookPayload(
                hookEventName: .postLLMCall, sessionID: "stalled", cwd: "/tmp",
                extra: .object(["assistant_response": .string(String(index) + String(repeating: "x", count: 20_000))])
            )), timeout: 0.5) == .acknowledged)
        }
        usleep(1_100_000)
        try makeSocketNonBlocking(observer)
        var bytes = [UInt8](repeating: 0, count: 8_192)
        var count = read(observer, &bytes, bytes.count)
        while count > 0 { count = read(observer, &bytes, bytes.count) }
        #expect(count == 0 || (count == -1 && errno == ECONNRESET))
    }
    @Test
    func slowlyDrainingPeerCannotExtendWriteDeadline() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let listener = try listenRaw(at: socketURL)
        defer { close(listener); unlink(socketURL.path) }
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { finished.signal() }
            var peer: Int32 = -1
            let end = Date().addingTimeInterval(4)
            while peer == -1 && Date() < end {
                peer = accept(listener, nil, nil)
                if peer == -1 { usleep(1_000) }
            }
            guard peer != -1 else { return }
            defer { close(peer) }
            try? makeSocketNonBlocking(peer)
            var bytes = [UInt8](repeating: 0, count: 4_096)
            while Date() < end {
                if read(peer, &bytes, bytes.count) == 0 { break }
                usleep(20_000)
            }
        }
        defer { #expect(finished.wait(timeout: .now() + 5) == .success) }
        let start = Date()
        do {
            _ = try BridgeCommandClient(socketURL: socketURL).send(
                .processClaudeHook(ClaudeHookPayload(
                    cwd: "/tmp", hookEventName: .userPromptSubmit,
                    sessionID: "draining", prompt: String(repeating: "x", count: 2_000_000)
                )), timeout: 0.5
            )
            Issue.record("Expected the slow write to time out")
        } catch {
            guard case .requestTimedOut = error as? BridgeTransportError else {
                Issue.record("Expected requestTimedOut, got \(error)")
                return
            }
        }
        #expect(Date().timeIntervalSince(start) < 1.2)
    }

    @Test
    func registrationRecoversHermesCompletionDespiteStaleSnapshot() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }
        let observer = try connectRawClient(to: socketURL)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        let client = BridgeCommandClient(socketURL: socketURL)
        for name: HermesHookEventName in [.onSessionStart, .preApprovalRequest, .postLLMCall, .onSessionEnd] {
            #expect(try client.send(.processHermesHook(HermesHookPayload(
                hookEventName: name, sessionID: "missed-hermes", cwd: "/tmp",
                extra: .object(["user_message": .string("Fix it"), "assistant_response": .string("Done"),
                                "command": .string("pwd")])
            ))) == .acknowledged)
        }
        server.updateStateSnapshot(SessionState())
        let registration = try BridgeCodec.encodeLine(.command(.registerClient(role: .observer)))
        try writeAll(registration, to: observer)
        let replay = try readThroughResponse(from: observer)
        var recovered = SessionState()
        var completions = 0
        var permissions = 0
        var sawMetadata = false
        for envelope in replay {
            guard case let .event(event) = envelope else { continue }
            if case .hermesSessionMetadataUpdated = event.originalEvent { sawMetadata = true }
            if case .permissionRequested = event.originalEvent { permissions += 1 }
            if case .sessionCompleted = event.originalEvent {
                #expect(sawMetadata)
                #expect(recovered.session(id: "missed-hermes")?.phase != .completed)
                completions += 1
            }
            recovered.apply(event)
        }
        #expect(completions == 1)
        #expect(permissions == 1)
        #expect(recovered.session(id: "missed-hermes")?.phase == .completed)
        #expect(recovered.session(id: "missed-hermes")?.hermesMetadata?.lastAssistantMessage == "Done")
        #expect(recovered.session(id: "missed-hermes")?.hermesMetadata?.lastUserPrompt == "Fix it")
        try writeAll(registration, to: observer)
        #expect(try readThroughResponse(from: observer) == [.response(.acknowledged)])
    }

    @Test(arguments: [0, 1, 2])
    func pendingReplayPreservesRepairedCodexTarget(snapshotKind: Int) throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }
        let helper = try connectRawClient(to: socketURL)
        defer { close(helper) }
        try writeAll(BridgeCodec.encodeLine(.command(.processCodexHook(CodexHookPayload(
            cwd: "/tmp", hookEventName: .permissionRequest, model: "test",
            permissionMode: .default, sessionID: "repaired",
            terminalApp: "Unknown", transcriptPath: nil
        )))), to: helper)
        let deadline = Date().addingTimeInterval(3)
        while server.sessionStateSnapshotForTests().session(id: "repaired")?.permissionRequest == nil,
              Date() < deadline { usleep(1_000) }
        let saved = try #require(server.sessionStateSnapshotForTests().session(id: "repaired"))
        let target = JumpTarget(terminalApp: "Codex.app", workspaceName: "tmp",
                                paneTitle: "repaired", workingDirectory: "/tmp", codexThreadID: "thread")
        var snapshot = SessionState()
        snapshot.apply(.sessionStarted(SessionStarted(
            sessionID: saved.id, title: saved.title, tool: .codex, summary: saved.summary,
            timestamp: .now, jumpTarget: target
        )))
        if snapshotKind != 0, var request = saved.permissionRequest {
            if snapshotKind == 2 { request.title = "Stale request A" }
            snapshot.apply(.permissionRequested(PermissionRequested(
                sessionID: saved.id, request: request, timestamp: .now
            )))
        }
        server.updateStateSnapshot(snapshot)
        let observer = try connectRawClient(to: socketURL)
        defer { close(observer) }
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        var recovered = SessionState()
        for envelope in try readThroughResponse(from: observer) {
            if case let .event(event) = envelope { recovered.apply(event) }
        }
        let session = try #require(recovered.session(id: saved.id))
        #expect(session.jumpTarget == target)
        #expect(session.isCodexAppSession)
        #expect(session.permissionRequest == saved.permissionRequest)
        #expect(session.phase == .waitingForApproval)
    }

    @Test
    func registrationBacklogOverflowDisconnectsOnlyUnregisteredClient() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }
        let observer = try connectRawClient(to: socketURL)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        let client = BridgeCommandClient(socketURL: socketURL)
        // Hermes caps each reply body at 20,000 characters. Send enough
        // distinct events to exceed the encoded backlog limit after that cap.
        for index in 0..<450 {
            #expect(try client.send(.processHermesHook(HermesHookPayload(
                hookEventName: .postLLMCall, sessionID: "overflow", cwd: "/tmp",
                extra: .object(["assistant_response": .string(String(index) + String(repeating: "x", count: 20_000))])
            )), timeout: 5) == .acknowledged)
        }
        var byte: UInt8 = 0
        #expect(read(observer, &byte, 1) == 0)
    }
    @Test
    func unregisteredClientThatStopsReadingDoesNotBlockOtherHooks() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        // Acts like a hook helper stopped partway through a large command:
        // it sends more than a socket buffer of an unfinished line, then
        // never reads. Closed before the server stops, which releases a
        // server stuck writing to it.
        let stalledClient = try connectRawClient(to: socketURL)
        defer { close(stalledClient) }
        let unfinishedCommand = Data(
            #"{"type":"command","command":{"type":"processClaudeHook","payload":{"prompt":""#.utf8
        ) + Data(repeating: UInt8(ascii: "x"), count: 16_384)
        try writeAll(unfinishedCommand, to: stalledClient)

        // Each prompt is far larger than the socket buffers and differs from
        // the last, so every hook broadcasts a large metadata update.
        let longPrompt = String(repeating: "p", count: 20_000)
        for index in 0..<3 {
            let response = try BridgeCommandClient(socketURL: socketURL).send(
                .processClaudeHook(
                    ClaudeHookPayload(
                        cwd: "/tmp/worktree",
                        hookEventName: .userPromptSubmit,
                        sessionID: "slow-client-session",
                        transcriptPath: "/tmp/slow-client-session.jsonl",
                        prompt: "\(longPrompt) \(index)"
                    )
                ),
                timeout: 5
            )
            #expect(response != nil)
        }
    }

    @Test
    func eventsReachObserversButNotUnregisteredClients() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }

        let collector = ObservedEvents()
        let collectionTask = Task {
            do {
                for try await event in stream {
                    await collector.append(event)
                }
            } catch {}
        }
        defer { collectionTask.cancel() }

        try await observer.send(.registerClient(role: .observer))

        let bystander = try connectRawClient(to: socketURL)
        defer { close(bystander) }

        for sessionID in ["observed-session-1", "observed-session-2"] {
            _ = try BridgeCommandClient(socketURL: socketURL).send(
                .processClaudeHook(
                    ClaudeHookPayload(
                        cwd: "/tmp/worktree",
                        hookEventName: .userPromptSubmit,
                        sessionID: sessionID,
                        transcriptPath: "/tmp/\(sessionID).jsonl",
                        prompt: "Reply with exactly OK."
                    )
                ),
                timeout: 5
            )
        }

        // The server handles hooks in order, so once the observer sees the
        // second session start, every event of the first hook has been sent
        // to every client it was going to reach.
        var sawSecondSession = false
        for _ in 0..<100 {
            sawSecondSession = await collector.snapshot().contains { event in
                if case let .sessionStarted(payload) = event {
                    return payload.sessionID == "observed-session-2"
                }
                return false
            }
            if sawSecondSession {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(sawSecondSession, "the registered observer did not receive the second session's start")

        let received = try drainEnvelopes(from: bystander)
        let events = received.filter { envelope in
            if case .event = envelope {
                return true
            }
            return false
        }
        #expect(received.contains(.hello(BridgeHello())))
        #expect(events.isEmpty)
    }

    @Test(arguments: [false, true])
    func lateObserverRecoversPendingInteraction(isQuestion: Bool) throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let existingObserver = try connectRawClient(to: socketURL)
        defer { close(existingObserver) }
        let registration = try BridgeCodec.encodeLine(.command(.registerClient(role: .observer)))
        try writeAll(registration, to: existingObserver)
        _ = try readThroughResponse(from: existingObserver)

        // Connect before the hook, but deliberately delay registration until
        // the server has stored the interaction. This pins the startup race.
        let lateObserver = try connectRawClient(to: socketURL)
        defer { close(lateObserver) }
        let resolvedObserver = try connectRawClient(to: socketURL)
        defer { close(resolvedObserver) }
        _ = try readThroughEnvelope(from: resolvedObserver) {
            if case .hello = $0 { return true }
            return false
        }
        let helper = try connectRawClient(to: socketURL)
        defer { close(helper) }
        let sessionID = "late-observer-session"
        for event in [ClaudeHookEventName.userPromptSubmit, .stop] {
            _ = try BridgeCommandClient(socketURL: socketURL).send(.processClaudeHook(ClaudeHookPayload(
                cwd: "/tmp/worktree", hookEventName: event, sessionID: sessionID,
                prompt: "Earlier turn"
            )))
        }
        let toolInput: ClaudeHookJSONValue = isQuestion
            ? .object(["questions": .array([.object([
                "question": .string("Which environment?"),
                "header": .string("Env"),
                "options": .array([.object([
                    "label": .string("Staging"),
                    "description": .string("Use staging"),
                ])]),
                "multiSelect": .boolean(false),
            ])])])
            : .object(["command": .string("pwd")])
        let payload = ClaudeHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .permissionRequest,
            sessionID: sessionID,
            toolName: isQuestion ? "AskUserQuestion" : "Bash",
            toolInput: toolInput,
            toolUseID: "late-tool-use"
        )
        try writeAll(BridgeCodec.encodeLine(.command(.processClaudeHook(payload))), to: helper)
        let phase: SessionPhase = isQuestion ? .waitingForAnswer : .waitingForApproval
        let deadline = Date().addingTimeInterval(5)
        while server.sessionStateSnapshotForTests().session(id: sessionID)?.phase != phase,
              Date() < deadline {
            usleep(10_000)
        }
        let expected = try #require(server.sessionStateSnapshotForTests().session(id: sessionID))
        try #require(expected.phase == phase)

        // AppModel can push a snapshot that has not seen the missed event.
        // Pending hook records must retain enough context to recover it.
        var stale = SessionState()
        if isQuestion {
            var session = expected
            session.questionPrompt = nil
            session.permissionRequest = PermissionRequest(
                title: "Old permission", summary: "Do not replay", affectedPath: "/old",
                primaryActionTitle: "Allow", secondaryActionTitle: "Deny"
            )
            stale = SessionState(sessions: [session])
        }
        server.updateStateSnapshot(stale)

        try writeAll(registration, to: lateObserver)
        let replay = try readThroughResponse(from: lateObserver)
        var recovered = SessionState()
        let events = replay.compactMap { envelope -> AgentEvent? in
            if case let .event(event) = envelope { return event }
            return nil
        }
        #expect(events.filter {
            if case .permissionRequested = $0 { return true }
            if case .questionAsked = $0 { return true }
            return false
        }.count == 1)
        #expect(events.contains { if case .sessionCompleted = $0.originalEvent { return true }; return false })
        for event in events { recovered.apply(event) }
        let session = try #require(recovered.session(id: sessionID))
        #expect(session.phase == phase)
        #expect(session.title == expected.title)
        #expect(session.tool == expected.tool)
        #expect(session.jumpTarget == expected.jumpTarget)
        #expect(session.claudeMetadata == expected.claudeMetadata)
        #expect(session.permissionRequest == expected.permissionRequest)
        #expect(session.questionPrompt == expected.questionPrompt)

        // Re-registering is a barrier for all prior events on this socket.
        // Catch-up must neither rebroadcast to existing observers nor repeat.
        try writeAll(registration, to: existingObserver)
        let existing = try readThroughResponse(from: existingObserver)
        #expect(existing.filter { envelope in
            if case .event(.permissionRequested) = envelope { return true }
            if case .event(.questionAsked) = envelope { return true }
            return false
        }.count == 1)
        try writeAll(registration, to: lateObserver)
        #expect(try readThroughResponse(from: lateObserver) == [.response(.acknowledged)])

        let resolution: BridgeCommand = isQuestion
            ? .answerQuestion(sessionID: sessionID, response: QuestionPromptResponse(
                answers: ["Which environment?": "Staging"]
            ), requestID: session.questionPrompt?.id)
            : .resolvePermission(sessionID: sessionID, resolution: .allowOnce(), requestID: session.permissionRequest?.id)
        let baselineObserver = try connectRawClient(to: socketURL)
        defer { close(baselineObserver) }
        _ = try readThroughEnvelope(from: baselineObserver) {
            if case .hello = $0 { return true }
            return false
        }
        var superseded = expected
        superseded.updatedAt = expected.updatedAt.addingTimeInterval(-10)
        superseded.lastActivityAt = superseded.updatedAt
        superseded.actionableRequestAt = superseded.updatedAt
        superseded.phase = isQuestion ? .waitingForApproval : .waitingForAnswer
        superseded.permissionRequest = isQuestion ? PermissionRequest(
            title: "Superseded", summary: "Old permission", affectedPath: "/tmp"
        ) : nil
        superseded.questionPrompt = isQuestion ? nil : QuestionPrompt(title: "Old question", options: ["Yes"])
        server.updateStateSnapshot(SessionState(sessions: [superseded]))
        #expect(try BridgeCommandClient(socketURL: socketURL).send(resolution, timeout: 5) == .acknowledged)
        let reply = try readThroughResponse(from: helper)
        #expect(reply.count == 2)
        #expect(reply.first == .hello(BridgeHello()))
        guard case let .response(.claudeHookDirective(.permissionRequest(.allow(updatedInput, _)))) = reply.last else {
            Issue.record("Expected the recovered interaction to return an allow directive")
            return
        }
        if isQuestion {
            guard case let .object(input)? = updatedInput else {
                Issue.record("Expected updated question input")
                return
            }
            #expect(input["answers"] == .object(["Which environment?": .string("Staging")]))
        } else {
            #expect(updatedInput == toolInput)
        }

        // A reconnect after resolution must not resurrect the old card, even
        // if the app has not yet pushed its updated session snapshot.
        try writeAll(registration, to: baselineObserver)
        let baselineReplay = try readThroughResponse(from: baselineObserver)
        for initialSessions in [[], [expected], [superseded]] {
            var baselineRecovery = SessionState(sessions: initialSessions)
            for envelope in baselineReplay {
                if case let .event(event) = envelope { baselineRecovery.apply(event) }
            }
            let resolved = try #require(baselineRecovery.session(id: sessionID))
            #expect(resolved.phase == .running)
            #expect(resolved.permissionRequest == nil)
            #expect(resolved.questionPrompt == nil)
        }
        try writeAll(registration, to: resolvedObserver)
        let resolvedReplay = try readThroughResponse(from: resolvedObserver)
        #expect(!resolvedReplay.contains { envelope in
            if case .event(.permissionRequested) = envelope { return true }
            if case .event(.questionAsked) = envelope { return true }
            return false
        })
        let reconnect = try connectRawClient(to: socketURL)
        defer { close(reconnect) }
        try writeAll(registration, to: reconnect)
        #expect(try readThroughResponse(from: reconnect) == [
            .hello(BridgeHello()), .response(.acknowledged),
        ])
    }

    @Test(arguments: [false, true])
    func commandClientBoundsResponsePhase(afterSlowWrite: Bool) throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let listener = try listenRaw(at: socketURL)
        defer {
            close(listener)
            unlink(socketURL.path)
        }

        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { finished.signal() }
            var accepted: Int32 = -1
            let deadline = Date().addingTimeInterval(5)
            while accepted == -1, Date() < deadline {
                accepted = accept(listener, nil, nil)
                if accepted == -1 { usleep(1_000) }
            }
            guard accepted != -1 else {
                Issue.record("The fake server did not accept the command client")
                return
            }
            defer { close(accepted) }

            do {
                try disableSocketSigPipe(accepted)
                let flags = fcntl(accepted, F_GETFL)
                guard flags != -1, fcntl(accepted, F_SETFL, flags & ~O_NONBLOCK) != -1 else {
                    throw BridgeTransportError.systemCallFailed("fcntl", errno)
                }
                if afterSlowWrite {
                    // Consume most of the deadline before draining the large
                    // command, then leave the response read with little time.
                    usleep(1_250_000)
                }
                _ = try readThroughEnvelope(from: accepted) {
                    if case .command = $0 { return true }
                    return false
                }
                if afterSlowWrite {
                    usleep(2_500_000)
                } else {
                    // Non-response envelopes must not renew the read budget.
                    let greeting = try BridgeCodec.encodeLine(.hello(BridgeHello()))
                    for _ in 0..<25 {
                        do {
                            try writeAll(greeting, to: accepted)
                        } catch {
                            return // The timed-out client has closed its socket.
                        }
                        usleep(100_000)
                    }
                }
            } catch {
                Issue.record("Fake server failed: \(error)")
            }
        }
        defer {
            #expect(finished.wait(timeout: .now() + 6) == .success)
        }

        let command: BridgeCommand = afterSlowWrite
            ? .processClaudeHook(ClaudeHookPayload(
                cwd: "/tmp/worktree",
                hookEventName: .userPromptSubmit,
                sessionID: "slow-write-response",
                prompt: String(repeating: "x", count: 1_000_000)
            ))
            : .registerClient(role: .observer)
        let start = Date()
        do {
            _ = try BridgeCommandClient(socketURL: socketURL).send(command, timeout: afterSlowWrite ? 2 : 1)
            Issue.record("Expected the response phase to time out")
        } catch {
            guard case .responseTimedOut = error as? BridgeTransportError else {
                Issue.record("Expected responseTimedOut, got \(error)")
                return
            }
        }
        let elapsed = Date().timeIntervalSince(start)
        // A renewed two-second read timeout would take at least 3.25 s.
        // Leave enough scheduling margin for the parallel core suite.
        #expect(elapsed < (afterSlowWrite ? 2.8 : 1.4), "send exceeded its remaining response budget: \(elapsed) s")
    }

    @Test
    func commandClientGivesUpOnAWriteTheServerNeverReads() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let listener = try listenRaw(at: socketURL)
        defer {
            close(listener)
            unlink(socketURL.path)
        }

        // A command far larger than the socket buffers, to a server that
        // accepts nothing and reads nothing.
        let command = BridgeCommand.processClaudeHook(
            ClaudeHookPayload(
                cwd: "/tmp/worktree",
                hookEventName: .userPromptSubmit,
                sessionID: "unread-session",
                prompt: String(repeating: "x", count: 1_000_000)
            )
        )

        let outcome = SendOutcome()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let start = Date()
            do {
                _ = try BridgeCommandClient(socketURL: socketURL).send(command, timeout: 1)
                outcome.record(nil, elapsed: Date().timeIntervalSince(start))
            } catch {
                outcome.record(error, elapsed: Date().timeIntervalSince(start))
            }
            finished.signal()
        }

        let gaveUp = finished.wait(timeout: .now() + 10) == .success
        if !gaveUp {
            // Release the stuck client so it does not spin after the test.
            let accepted = accept(listener, nil, nil)
            if accepted != -1 {
                close(accepted)
            }
            _ = finished.wait(timeout: .now() + 5)
        }

        #expect(gaveUp, "send kept writing long past its 1 second timeout")
        #expect(outcome.elapsed < 1.5, "send took \(outcome.elapsed) s against a 1 s timeout")
        guard case .requestTimedOut? = outcome.error as? BridgeTransportError else {
            Issue.record("Expected requestTimedOut, got \(String(describing: outcome.error))")
            return
        }
    }
}

/// Reads through the command acknowledgement with a bounded blocking read.
/// Registration acknowledges after catch-up, so it also acts as a barrier.
private func readThroughResponse(from fileDescriptor: Int32) throws -> [BridgeEnvelope] {
    try readThroughEnvelope(from: fileDescriptor) {
        if case .response = $0 { return true }
        return false
    }
}

private func readThroughEnvelope(
    from fileDescriptor: Int32,
    matching isComplete: (BridgeEnvelope) -> Bool
) throws -> [BridgeEnvelope] {
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    guard setsockopt(fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                     socklen_t(MemoryLayout<timeval>.size)) != -1 else {
        throw BridgeTransportError.systemCallFailed("setsockopt", errno)
    }
    var buffer = Data()
    var scanCursor = 0
    var envelopes: [BridgeEnvelope] = []
    var bytes = [UInt8](repeating: 0, count: 8_192)
    while true {
        let count = read(fileDescriptor, &bytes, bytes.count)
        guard count > 0 else {
            throw BridgeTransportError.systemCallFailed("read", errno)
        }
        buffer.append(bytes, count: count)
        let messages = try BridgeCodec.decodeLines(from: &buffer, scanCursor: &scanCursor)
        envelopes += messages
        if messages.contains(where: isComplete) {
            return envelopes
        }
    }
}

private actor ObservedEvents {
    private var events: [AgentEvent] = []

    func append(_ event: AgentEvent) {
        events.append(event)
    }

    func snapshot() -> [AgentEvent] {
        events
    }
}

private final class SendOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var storedError: Error?
    private var storedElapsed: TimeInterval = .infinity

    func record(_ error: Error?, elapsed: TimeInterval) {
        lock.withLock {
            storedError = error
            storedElapsed = elapsed
        }
    }

    var error: Error? {
        lock.withLock { storedError }
    }

    var elapsed: TimeInterval {
        lock.withLock { storedElapsed }
    }
}

private func connectRawClient(to socketURL: URL) throws -> Int32 {
    let fileDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fileDescriptor != -1 else {
        throw BridgeTransportError.systemCallFailed("socket", errno)
    }

    do {
        try disableSocketSigPipe(fileDescriptor)
        try withUnixSocketAddress(path: socketURL.path) { address, length in
            guard Darwin.connect(fileDescriptor, address, length) != -1 else {
                throw BridgeTransportError.systemCallFailed("connect", errno)
            }
        }
    } catch {
        close(fileDescriptor)
        throw error
    }

    return fileDescriptor
}

/// A listening socket that never accepts on its own. Non-blocking, so a
/// cleanup `accept` returns at once when nothing is waiting.
private func listenRaw(at socketURL: URL) throws -> Int32 {
    let fileDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fileDescriptor != -1 else {
        throw BridgeTransportError.systemCallFailed("socket", errno)
    }

    do {
        unlink(socketURL.path)
        try withUnixSocketAddress(path: socketURL.path) { address, length in
            guard bind(fileDescriptor, address, length) != -1 else {
                throw BridgeTransportError.systemCallFailed("bind", errno)
            }
        }
        guard listen(fileDescriptor, 4) != -1 else {
            throw BridgeTransportError.systemCallFailed("listen", errno)
        }
        try makeSocketNonBlocking(fileDescriptor)
    } catch {
        close(fileDescriptor)
        throw error
    }

    return fileDescriptor
}

/// Reads whatever is already waiting on the socket, without blocking.
private func drainEnvelopes(from fileDescriptor: Int32) throws -> [BridgeEnvelope] {
    try makeSocketNonBlocking(fileDescriptor)

    var buffer = Data()
    var scanCursor = 0
    var envelopes: [BridgeEnvelope] = []
    var localBuffer = [UInt8](repeating: 0, count: 8_192)

    while true {
        let bytesRead = read(fileDescriptor, &localBuffer, localBuffer.count)
        if bytesRead > 0 {
            buffer.append(localBuffer, count: bytesRead)
            envelopes += try BridgeCodec.decodeLines(from: &buffer, scanCursor: &scanCursor)
            continue
        }
        if bytesRead == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) {
            return envelopes
        }
        if bytesRead == 0 {
            return envelopes
        }
        throw BridgeTransportError.systemCallFailed("read", errno)
    }
}
