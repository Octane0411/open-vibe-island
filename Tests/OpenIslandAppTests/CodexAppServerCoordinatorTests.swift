import Foundation
import Testing
@testable import OpenIslandApp
import OpenIslandCore

@MainActor
struct CodexAppServerCoordinatorTests {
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
