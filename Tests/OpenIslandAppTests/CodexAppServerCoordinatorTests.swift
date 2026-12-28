import Foundation
import Testing
@testable import OpenIslandApp
import OpenIslandCore

@MainActor
struct CodexAppServerCoordinatorTests {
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
            let identified = state.identifyCodexTurn(sessionID: session.id, turnID: "B", replacing: "A")
            #expect(identified)
            let beforeFlush = state.session(id: session.id)
            coordinator.finishThreadSynchronization()
            #expect(state.session(id: session.id)?.completionEvidence?.codexTurnID == "B")
            if scenario == "newer-request" {
                #expect(state.session(id: session.id) == beforeFlush)
                #expect(state.session(id: session.id)?.permissionRequest != nil)
            } else {
                #expect(state.session(id: session.id)?.summary == "Turn completed.")
                #expect(state.session(id: session.id)?.updatedAt == start.addingTimeInterval(2))
            }
            let old = try JSONDecoder().decode(CodexTurn.self, from: Data(#"{"id":"A","status":"completed"}"#.utf8))
            coordinator.handleNotification(.turnCompleted(threadId: session.id, turn: old))
            #expect(state.session(id: session.id)?.completionEvidence?.codexTurnID == "B")
        }
    }
}
