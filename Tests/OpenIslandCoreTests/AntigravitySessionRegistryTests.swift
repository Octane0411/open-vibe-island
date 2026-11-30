import Foundation
import Testing
@testable import OpenIslandCore

struct AntigravitySessionRegistryTests {
    @Test
    func completedReplySurvivesReloadWhileOldAndDismissedSessionsAreExcluded() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let registry = AntigravitySessionRegistry(fileURL: dir.appendingPathComponent("sessions.json"))
        var completed = session("recent", phase: .completed, summary: AntigravityDesktop.completedTurnSummary)
        completed.antigravityMetadata = AntigravitySessionMetadata(replyPreview: "Saved reply")
        var old = session("old")
        old.updatedAt = .now.addingTimeInterval(-90_000)
        var dismissed = session("dismissed")
        dismissed.isSessionEnded = true
        var demo = session("demo")
        demo.origin = .demo

        try registry.save([completed, old, dismissed, demo])
        let records = try registry.load()
        #expect(records.map(\.id) == ["recent"])
        let snapshot = try #require(records.first)
        let restored = AntigravitySessionRegistry.restorableSession(snapshot)
        #expect(restored.antigravityMetadata?.replyPreview == "Saved reply")
        #expect(restored.phase == .completed)
        #expect(restored.isVisibleInIsland)
        #expect(!restored.isProcessAlive)
    }

    @Test
    func quittingAntigravityKeepsTheCompletedCardUntilDismissed() throws {
        let completed = session("recent", phase: .completed, summary: AntigravityDesktop.completedTurnSummary)
        var state = SessionState(sessions: [completed])

        _ = state.markProcessLiveness(aliveSessionIDs: [])
        _ = state.markProcessLiveness(aliveSessionIDs: [])
        _ = state.removeInvisibleSessions()

        let disconnected = try #require(state.session(id: completed.id))
        #expect(!disconnected.isProcessAlive)
        #expect(disconnected.isVisibleInIsland)
        #expect(disconnected.summary == completed.summary)
        #expect(disconnected.updatedAt == completed.updatedAt)

        state.dismissSession(id: completed.id)
        #expect(AntigravitySessionRegistry.recentSessions(in: state.sessions).isEmpty)
        _ = state.removeInvisibleSessions()
        #expect(state.sessions.isEmpty)
    }

    @Test
    func restartedActiveSessionCanStillReceiveItsRealCompletion() throws {
        let socket = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socket)
        try server.start()
        defer { server.stop() }

        let conversationID = UUID()
        let id = "antigravity:\(conversationID.uuidString.lowercased())"
        let interrupted = AntigravitySessionRegistry.restorableSession(session(id))
        #expect(interrupted.summary == AntigravityDesktop.disconnectedSummary)
        #expect(interrupted.isVisibleInIsland)
        server.updateStateSnapshot(SessionState(sessions: [interrupted]))

        let data = try JSONSerialization.data(withJSONObject: [
            "conversationId": conversationID.uuidString,
            "fullyIdle": true,
            "terminationReason": "model_stop",
        ])
        let decoded = try AntigravityHookPayload.decodeDesktopEvent(
            .stop, from: data, bundleIdentifier: AntigravityDesktop.bundleIdentifier
        )
        let payload = try #require(decoded)
        let reply = try BridgeCommandClient(socketURL: socket).send(.processAntigravityHook(payload))
        #expect(reply == .acknowledged)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.summary == AntigravityDesktop.completedTurnSummary)
    }

    private func session(
        _ id: String, phase: SessionPhase = .running, summary: String = "Antigravity is working."
    ) -> AgentSession {
        var result = AgentSession(id: id, title: "Antigravity", tool: .antigravity, origin: .live,
                                  attachmentState: .attached, phase: phase, summary: summary, updatedAt: .now)
        result.isHookManaged = true
        result.isProcessAlive = true
        return result
    }
}
