import Foundation
import Testing
@testable import OpenIslandCore

struct AntigravitySessionRegistryTests {
    @Test
    func completedReplySurvivesReloadWhileOldAndDismissedSessionsAreExcluded() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let registry = AntigravitySessionRegistry(fileURL: dir.appendingPathComponent("sessions.json"))

        var completed = makeSession("recent", phase: .completed, summary: AntigravityRuntime.completedTurnSummary)
        completed.antigravityMetadata = AntigravitySessionMetadata(
            surface: .desktop,
            lastAssistantMessage: "Saved reply",
            lastAssistantMessageBody: "Saved reply"
        )
        var old = makeSession("old")
        old.updatedAt = .now.addingTimeInterval(-90_000)
        var dismissed = makeSession("dismissed")
        dismissed.isSessionEnded = true
        var demo = makeSession("demo")
        demo.origin = .demo

        try registry.save([completed, old, dismissed, demo])
        let records = try registry.load()
        #expect(records.map(\.id) == ["recent"])

        let snapshot = try #require(records.first)
        let restored = AntigravitySessionRegistry.restorableSession(snapshot)
        #expect(restored.lastAssistantMessageText == "Saved reply")
        #expect(restored.phase == .completed)
        #expect(restored.isVisibleInIsland)
        #expect(!restored.isProcessAlive)
    }

    @Test
    func quittingAntigravityKeepsCompletedCardUntilDismissed() throws {
        let completed = makeSession("recent", phase: .completed, summary: AntigravityRuntime.completedTurnSummary)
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

        let conversationID = UUID().uuidString.lowercased()
        let id = "antigravity:\(conversationID)"
        let interrupted = AntigravitySessionRegistry.restorableSession(makeSession(id))
        #expect(interrupted.summary == AntigravityRuntime.disconnectedSummary)
        #expect(interrupted.isVisibleInIsland)
        server.updateStateSnapshot(SessionState(sessions: [interrupted]))

        let data = try JSONSerialization.data(withJSONObject: [
            "hookEventName": "Stop",
            "conversationId": conversationID,
            "fullyIdle": true,
            "terminationReason": "NO_TOOL_CALL",
        ])
        let payload = try #require(try AntigravityHookPayload.decode(
            from: data,
            bundleIdentifier: AntigravityRuntime.desktopBundleIdentifier
        ))
        let reply = try BridgeCommandClient(socketURL: socket).send(.processAntigravityHook(payload))
        #expect(reply == .acknowledged)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.summary == AntigravityRuntime.completedTurnSummary)
    }

    @Test
    func restorableDesktopSessionRepairsHijackedTerminalJumpTarget() {
        var session = makeSession("antigravity:e475e91f-5a2e-42ac-9697-a0e250803e3d", phase: .completed)
        session.antigravityMetadata = AntigravitySessionMetadata(surface: .desktop)
        session.jumpTarget = JumpTarget(
            terminalApp: "Ghostty",
            workspaceName: "personal",
            paneTitle: "unrelated tab",
            workingDirectory: "/tmp/personal",
            terminalSessionID: "ghostty-123"
        )

        let restored = AntigravitySessionRegistry.restorableSession(session)
        #expect(restored.jumpTarget?.terminalApp == AntigravityRuntime.desktopAppName)
        #expect(restored.jumpTarget?.terminalSessionID == nil)
        #expect(restored.jumpTarget?.workingDirectory == "/tmp/personal")
        #expect(restored.jumpTarget?.workspaceName == "personal")
    }

    private func makeSession(
        _ id: String,
        phase: SessionPhase = .running,
        summary: String = AntigravityRuntime.workingSummary
    ) -> AgentSession {
        var result = AgentSession(
            id: id,
            title: "Antigravity",
            tool: .antigravity,
            origin: .live,
            attachmentState: .attached,
            phase: phase,
            summary: summary,
            updatedAt: .now
        )
        result.isHookManaged = true
        result.isProcessAlive = true
        return result
    }
}
