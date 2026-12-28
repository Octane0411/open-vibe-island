import Foundation
import Testing
@testable import OpenIslandApp
import OpenIslandCore

@MainActor
struct CodexAppServerCoordinatorTests {
    private func loadedThread(_ id: String) throws -> CodexThread {
        try JSONDecoder().decode(CodexThread.self, from: JSONSerialization.data(withJSONObject: [
            "id": id, "cwd": "/tmp/project", "preview": "Working", "modelProvider": "openai",
            "createdAt": 0, "updatedAt": 0, "ephemeral": false, "status": ["type": "active"]
        ]))
    }

    @Test(arguments: ["waitingOnApproval", "waitingOnUserInput"], [false, true])
    func delayedListingRetainsWaitingAcrossDeadline(flag: String, arrivesAfterExpiry: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "known", title: "Known", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        let coordinator = CodexAppServerCoordinator()
        var now = ContinuousClock.now
        coordinator.synchronizationNow = { now }
        coordinator.sessionLookup = { state.session(id: $0) }
        coordinator.onEvent = { state.apply($0) }
        let waiting = try JSONDecoder().decode(CodexThreadStatus.self,
            from: JSONSerialization.data(withJSONObject: ["type": "active", "activeFlags": [flag]]))
        coordinator.beginThreadSynchronization(at: start)
        coordinator.handleNotification(.threadClosed(threadId: "known"), at: start.addingTimeInterval(1))
        if !arrivesAfterExpiry {
            coordinator.handleNotification(.threadStatusChanged(threadId: "late", status: waiting), at: start.addingTimeInterval(2))
        }
        now = now.advanced(by: .seconds(5))
        coordinator.expireSynchronizationIfNeeded()
        #expect(state.session(id: "known")?.isSessionEnded == true)
        if arrivesAfterExpiry {
            coordinator.handleNotification(.threadStatusChanged(threadId: "late", status: waiting), at: start.addingTimeInterval(6))
        }
        #expect(state.session(id: "late") == nil)
        coordinator.applyLoadedThreads([try loadedThread("late")])
        let session = try #require(state.session(id: "late"))
        #expect(session.actionableRequestIsStatusPlaceholder)
        #expect(session.phase == (flag == "waitingOnApproval" ? .waitingForApproval : .waitingForAnswer))
        #expect(session.actionableRequestAt == start.addingTimeInterval(arrivesAfterExpiry ? 6 : 2))
        let expected = state
        coordinator.finishThreadSynchronization()
        #expect(state == expected)
    }

    @Test(arguments: [false, true])
    func delayedListingPreservesCloseAndNewerHook(hasNewHook: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState()
        let coordinator = CodexAppServerCoordinator()
        coordinator.sessionLookup = { state.session(id: $0) }
        coordinator.onEvent = { state.apply($0) }
        coordinator.beginThreadSynchronization(at: start)
        coordinator.handleNotification(.threadClosed(threadId: "late"), at: start.addingTimeInterval(2))
        coordinator.finishThreadSynchronization()
        if hasNewHook {
            state.apply(.sessionStarted(SessionStarted(sessionID: "late", title: "Codex", tool: .codex,
                summary: "Hook session", timestamp: start)))
            state.apply(.permissionRequested(PermissionRequested(sessionID: "late",
                request: PermissionRequest(title: "Approve", summary: "Tool", affectedPath: ""),
                timestamp: start.addingTimeInterval(1))))
        }
        let before = state.session(id: "late")
        coordinator.applyLoadedThreads([try loadedThread("late")])
        if hasNewHook { #expect(state.session(id: "late") == before) }
        else { #expect(state.session(id: "late")?.isSessionEnded == true) }
    }

    @Test(arguments: [false, true])
    func uncreatedObservationsAreDiscardedOnDisconnectOrOverflow(overflow: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState()
        let coordinator = CodexAppServerCoordinator()
        coordinator.sessionLookup = { state.session(id: $0) }
        coordinator.onEvent = { state.apply($0) }
        coordinator.beginThreadSynchronization(at: start)
        coordinator.finishThreadSynchronization()
        for _ in 0..<(overflow ? 1025 : 1) {
            coordinator.handleNotification(.threadClosed(threadId: "late"), at: start.addingTimeInterval(1))
        }
        if !overflow { coordinator.disconnect() }
        coordinator.beginThreadSynchronization(at: start.addingTimeInterval(2))
        coordinator.applyLoadedThreads([try loadedThread("late")])
        coordinator.finishThreadSynchronization()
        #expect(state.session(id: "late")?.phase == .running)
        #expect(state.session(id: "late")?.isSessionEnded == false)
    }

    @Test
    func queuedIdleCanFinishTheRequestItObserved() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let request = PermissionRequest(title: "Approve", summary: "Tool", affectedPath: "")
        var state = SessionState(sessions: [AgentSession(id: "observed-hook", title: "Codex", tool: .codex,
            phase: .waitingForApproval, summary: "Waiting", updatedAt: start, permissionRequest: request)])
        let coordinator = CodexAppServerCoordinator()
        coordinator.sessionLookup = { state.session(id: $0) }
        coordinator.onEvent = { state.apply($0) }
        let idle = try JSONDecoder().decode(CodexThreadStatus.self, from: Data(#"{"type":"idle"}"#.utf8))
        coordinator.beginThreadSynchronization(at: start)
        coordinator.handleNotification(.threadStatusChanged(threadId: "observed-hook", status: idle), at: start.addingTimeInterval(1))
        coordinator.finishThreadSynchronization()
        #expect(state.session(id: "observed-hook")?.actionableRequestID == nil)
        #expect(state.session(id: "observed-hook")?.phase == .completed)
    }

    @Test
    func synchronizationDeadlineFlushesOnceAndRejectsLateIdentity() async throws {
        let coordinator = CodexAppServerCoordinator()
        var now = ContinuousClock.now
        coordinator.synchronizationNow = { now }
        var events: [AgentEvent] = []
        var identities = 0
        coordinator.sessionLookup = { AgentSession(id: $0, title: "Known", tool: .codex,
            phase: .running, summary: "Working", updatedAt: .distantPast) }
        coordinator.onEvent = { events.append($0) }
        coordinator.onTurnIdentified = { _, _, _ in identities += 1 }
        coordinator.beginThreadSynchronization()
        var continuation: CheckedContinuation<CodexTurn?, Never>?
        let lookup = Task { try await coordinator.identifyLatestTurn(threadID: "slow") {
            await withCheckedContinuation { continuation = $0 }
        } }
        while continuation == nil { await Task.yield() }
        for index in 0..<10 { coordinator.handleNotification(.threadClosed(threadId: "other-\(index)")) }
        #expect(events.isEmpty)
        now = now.advanced(by: .seconds(5))
        coordinator.expireSynchronizationIfNeeded()
        #expect(events.count == 10)
        coordinator.expireSynchronizationIfNeeded()
        coordinator.finishThreadSynchronization()
        #expect(events.count == 10)
        continuation?.resume(returning: try JSONDecoder().decode(CodexTurn.self, from: Data(#"{"id":"late","status":"completed"}"#.utf8)))
        try await lookup.value
        #expect(identities == 0)
        coordinator.handleNotification(.threadClosed(threadId: "live"))
        #expect(events.count == 11)
    }

    @Test(arguments: [false, true], ["idle", "error", "completed", "closed"])
    func queuedIdleCannotClearLaterDeliveredHook(isQuestion: Bool, kind: String) async throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "delayed-hook", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        let coordinator = CodexAppServerCoordinator()
        coordinator.sessionLookup = { state.session(id: $0) }
        coordinator.onEvent = { state.apply($0) }
        let idle = try JSONDecoder().decode(CodexThreadStatus.self, from: Data("{\"type\":\"\(kind == "error" ? "systemError" : "idle")\"}".utf8))
        coordinator.beginThreadSynchronization(at: start)
        let observation: CodexAppServerNotification
        if kind == "closed" { observation = .threadClosed(threadId: "delayed-hook") }
        else if kind == "completed" {
            observation = .turnCompleted(threadId: "delayed-hook", turn: try JSONDecoder().decode(CodexTurn.self, from: Data(#"{"id":"A","status":"completed"}"#.utf8)))
        } else { observation = .threadStatusChanged(threadId: "delayed-hook", status: idle) }
        coordinator.handleNotification(observation, at: start.addingTimeInterval(2))
        state.apply(isQuestion
            ? .questionAsked(QuestionAsked(sessionID: "delayed-hook", prompt: QuestionPrompt(title: "Choose", options: ["Yes"]), timestamp: start.addingTimeInterval(1)))
            : .permissionRequested(PermissionRequested(sessionID: "delayed-hook", request: PermissionRequest(title: "Approve", summary: "Tool", affectedPath: ""), timestamp: start.addingTimeInterval(1))))
        let expected = state
        try await coordinator.identifyLatestTurn(threadID: "delayed-hook") { nil }
        coordinator.finishThreadSynchronization()
        #expect(state == expected)
        let requestID = try #require(state.session(id: "delayed-hook")?.actionableRequestID)
        state.apply(.actionableStateResolved(ActionableStateResolved(sessionID: "delayed-hook", summary: "Resolved",
            timestamp: start.addingTimeInterval(4), resolvedRequestID: requestID)))
        #expect(state.session(id: "delayed-hook")?.actionableRequestID == nil)
    }

    @Test(arguments: ["waitingOnApproval", "waitingOnUserInput"])
    func bufferedWaitingStatusCannotRestoreCompletedControls(flag: String) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "buffered-wait", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        let coordinator = CodexAppServerCoordinator()
        coordinator.sessionLookup = { state.session(id: $0) }
        coordinator.onEvent = { state.apply($0) }
        let status = try JSONDecoder().decode(CodexThreadStatus.self,
            from: JSONSerialization.data(withJSONObject: ["type": "active", "activeFlags": [flag]]))
        coordinator.beginThreadSynchronization(at: start)
        coordinator.handleNotification(.threadStatusChanged(threadId: "buffered-wait", status: status), at: start.addingTimeInterval(1))
        state.apply(.sessionCompleted(SessionCompleted(sessionID: "buffered-wait", summary: "Done", timestamp: start.addingTimeInterval(2))))
        let expected = state
        coordinator.finishThreadSynchronization()
        #expect(state == expected)
    }

    @Test(arguments: ["timeout", "rpc", "decoding", "disconnected"])
    func optionalLookupFailurePreservesOtherBufferedEvents(kind: String) async throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "other-thread", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        let coordinator = CodexAppServerCoordinator()
        coordinator.sessionLookup = { state.session(id: $0) }
        coordinator.onEvent = { state.apply($0) }
        let completed = try JSONDecoder().decode(CodexTurn.self, from: Data(#"{"id":"B","status":"completed"}"#.utf8))
        coordinator.beginThreadSynchronization(at: start)
        coordinator.handleNotification(.turnCompleted(threadId: "other-thread", turn: completed), at: start.addingTimeInterval(1))
        do {
            try await coordinator.identifyLatestTurn(threadID: "broken-thread") {
                switch kind {
                case "timeout": throw CodexAppServerError.timeout
                case "rpc": throw CodexAppServerError.rpcError("Thread unloaded")
                case "decoding": throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Malformed summary"))
                default: throw CodexAppServerError.disconnected
                }
            }
            #expect(kind != "disconnected")
        } catch CodexAppServerError.disconnected { #expect(kind == "disconnected") }
        coordinator.finishThreadSynchronization()
        #expect(state.session(id: "other-thread")?.phase == .completed)
        #expect(state.session(id: "other-thread")?.updatedAt == start.addingTimeInterval(1))
    }

    @Test(arguments: ["normal", "newer-request", "disconnect"])
    func attachmentOrdersIdentityBeforeBufferedCompletion(scenario: String) throws {
        let start = Date.now.addingTimeInterval(-10)
        var session = AgentSession(id: "attached", title: "Codex", tool: .codex,
            phase: .completed, summary: "A done", updatedAt: start)
        session.completionEvidence = SessionCompletionEvidence(activity: nil, codexTurnID: "A", codexTurnCompletedAt: start)
        var state = SessionState(sessions: [session])
        let coordinator = CodexAppServerCoordinator()
        coordinator.sessionLookup = { state.session(id: $0) }
        coordinator.onEvent = { state.apply($0) }
        let turn = try JSONDecoder().decode(CodexTurn.self, from: Data(#"{"id":"B","status":"completed"}"#.utf8))
        coordinator.beginThreadSynchronization(at: start.addingTimeInterval(1))
        coordinator.handleNotification(.turnCompleted(threadId: session.id, turn: turn), at: start.addingTimeInterval(2))
        #expect(state.session(id: session.id) == session)
        if scenario == "disconnect" {
            coordinator.disconnect()
            coordinator.finishThreadSynchronization()
            #expect(state.session(id: session.id) == session)
        } else {
            if scenario == "newer-request" {
                state.apply(.permissionRequested(PermissionRequested(
                    sessionID: session.id, request: PermissionRequest(title: "Approve", summary: "New request", affectedPath: ""),
                    timestamp: start.addingTimeInterval(3))))
            }
            let identified = state.identifyCodexTurn(sessionID: session.id, turnID: "B", replacing: session)
            #expect(identified == (scenario == "normal"))
            let beforeFlush = state.session(id: session.id)
            coordinator.finishThreadSynchronization()
            #expect(state.session(id: session.id)?.completionEvidence?.codexTurnID == (scenario == "normal" ? "B" : "A"))
            if scenario == "newer-request" {
                #expect(state.session(id: session.id) == beforeFlush)
                #expect(state.session(id: session.id)?.permissionRequest != nil)
            } else {
                #expect(state.session(id: session.id)?.summary == "Turn completed.")
                #expect(state.session(id: session.id)?.updatedAt == start.addingTimeInterval(2))
            }
            let old = try JSONDecoder().decode(CodexTurn.self, from: Data(#"{"id":"A","status":"completed"}"#.utf8))
            coordinator.handleNotification(.turnCompleted(threadId: session.id, turn: old), at: start.addingTimeInterval(1))
            #expect(state.session(id: session.id)?.completionEvidence?.codexTurnID == (scenario == "normal" ? "B" : "A"))
        }
    }

    @Test
    func retryCooldownAndDisconnect() {
        let coordinator = CodexAppServerCoordinator()
        let now = ContinuousClock.now
        coordinator.deferConnectionRetry(at: now)
        #expect(!coordinator.canAttemptConnection(at: now.advanced(by: .seconds(4))))
        #expect(coordinator.canAttemptConnection(at: now.advanced(by: .seconds(5))))
        coordinator.disconnect()
        #expect(coordinator.canAttemptConnection(at: now))
    }

    @Test(arguments: ["prompt", "permission", "completion", "disconnect"])
    func interveningEvidenceOrDisconnectRejectsPausedTurnRead(scenario: String) async throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "paused", title: "Codex", tool: .codex, phase: .running, summary: "Working", updatedAt: start)
        if scenario == "prompt" { session.completionEvidence = SessionCompletionEvidence(activity: start) }
        var state = SessionState(sessions: [session])
        let coordinator = CodexAppServerCoordinator()
        coordinator.sessionLookup = { state.session(id: $0) }
        coordinator.onTurnIdentified = { id, turn, expected in
            state.identifyCodexTurn(sessionID: id, turnID: turn, replacing: expected)
        }
        var continuation: CheckedContinuation<CodexTurn?, Never>?
        let task = Task { try await coordinator.identifyLatestTurn(threadID: session.id) {
            await withCheckedContinuation { continuation = $0 }
        } }
        while continuation == nil { await Task.yield() }
        switch scenario {
        case "disconnect": coordinator.disconnect()
        case "permission":
            state.apply(.permissionRequested(PermissionRequested(sessionID: session.id,
                request: PermissionRequest(title: "B request", summary: "Approve", affectedPath: ""), timestamp: start.addingTimeInterval(2))))
        case "completion":
            state.apply(.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "B done", timestamp: start.addingTimeInterval(2))))
        default:
            state.apply(.activityUpdated(SessionActivityUpdated(sessionID: session.id, summary: "B prompt", phase: .running,
                timestamp: start.addingTimeInterval(2), startsNewTurn: true)))
        }
        let expected = state
        let old = try JSONDecoder().decode(CodexTurn.self, from: Data(#"{"id":"A","status":"completed"}"#.utf8))
        continuation?.resume(returning: old)
        try await task.value
        #expect(state == expected)
    }
}
