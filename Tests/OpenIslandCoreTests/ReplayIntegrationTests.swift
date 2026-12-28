import Foundation
import Testing
@testable import OpenIslandCore

struct ReplayIntegrationTests {
    @Test(arguments: ["permission", "question", "resolution"], [false, true])
    func replayActionsPreserveNewerMetadataDisplay(kind: String, isReplay: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "action-clock", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        let request = PermissionRequest(title: "Approve", summary: "Tool", affectedPath: "")
        if kind == "resolution" {
            state.apply(.permissionRequested(PermissionRequested(sessionID: "action-clock", request: request, timestamp: start.addingTimeInterval(1))))
        }
        state.apply(.sessionMetadataUpdated(SessionMetadataUpdated(sessionID: "action-clock",
            codexMetadata: CodexSessionMetadata(lastAssistantMessage: "New display"), timestamp: start.addingTimeInterval(5))))
        let event: AgentEvent
        switch kind {
        case "permission": event = .permissionRequested(PermissionRequested(sessionID: "action-clock", request: request, timestamp: start.addingTimeInterval(3)))
        case "question": event = .questionAsked(QuestionAsked(sessionID: "action-clock", prompt: QuestionPrompt(title: "Choose", options: []), timestamp: start.addingTimeInterval(3)))
        default: event = .actionableStateResolved(ActionableStateResolved(sessionID: "action-clock", summary: "Resolved", timestamp: start.addingTimeInterval(3), resolvedRequestID: request.id))
        }
        #expect(state.accepts(isReplay ? .replayed(event) : event))
        state.apply(isReplay ? .replayed(event) : event)
        #expect(state.session(id: "action-clock")?.updatedAt == start.addingTimeInterval(isReplay ? 5 : 3))
        #expect(state.session(id: "action-clock")?.lastActivityAt == start.addingTimeInterval(3))
        #expect(state.session(id: "action-clock")?.codexMetadata?.lastAssistantMessage == "New display")
    }

    @Test(arguments: [false, true], [false, true])
    func replayActivityPreservesDisplayOrder(isQuestion: Bool, isReplay: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "waiting", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        state.apply(isQuestion
            ? .questionAsked(QuestionAsked(sessionID: "waiting", prompt: QuestionPrompt(title: "Choose", options: [], isStatusPlaceholder: true), timestamp: start.addingTimeInterval(5)))
            : .permissionRequested(PermissionRequested(sessionID: "waiting", request: PermissionRequest(title: "Approve", summary: "Waiting", affectedPath: "", isStatusPlaceholder: true), timestamp: start.addingTimeInterval(5))))
        let waiting = try #require(state.session(id: "waiting"))
        var other = waiting
        other.id = "other"
        other.updatedAt = start.addingTimeInterval(4)
        state = SessionState(sessions: [waiting, other])
        let activity = AgentEvent.activityUpdated(SessionActivityUpdated(sessionID: "waiting", summary: "Running", phase: .running, timestamp: start.addingTimeInterval(3)))
        #expect(state.accepts(isReplay ? .replayed(activity) : activity))
        state.apply(isReplay ? .replayed(activity) : activity)
        #expect(state.session(id: "waiting")?.updatedAt == start.addingTimeInterval(isReplay ? 5 : 3))
        #expect(state.session(id: "waiting")?.actionableRequestID == waiting.actionableRequestID)
        #expect(state.session(id: "waiting")?.lastActivityAt == waiting.lastActivityAt)
        #expect(state.activeActionableSession?.id == (isReplay ? "waiting" : "other"))
    }

    @Test(arguments: [false, true])
    func replayedStartPreservesEqualClockMetadata(cleared: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let newest = cleared ? CodexSessionMetadata() : CodexSessionMetadata(lastAssistantMessage: "B")
        var state = SessionState(sessions: [AgentSession(id: "start-metadata", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        state.apply(.sessionMetadataUpdated(SessionMetadataUpdated(sessionID: "start-metadata",
            codexMetadata: newest, timestamp: start.addingTimeInterval(2))))
        let retained = state.session(id: "start-metadata")?.codexMetadata
        if cleared { #expect(retained == nil) }
        state.apply(.replayed(.sessionStarted(SessionStarted(sessionID: "start-metadata", title: "Codex", tool: .codex,
            summary: "Old snapshot", timestamp: start.addingTimeInterval(2),
            codexMetadata: CodexSessionMetadata(lastAssistantMessage: "A")))))
        #expect(state.session(id: "start-metadata")?.codexMetadata == retained)
        #expect(state.session(id: "start-metadata")?.codexMetadataUpdatedAt == start.addingTimeInterval(2))
        state.apply(.replayed(.sessionStarted(SessionStarted(sessionID: "start-metadata", title: "Codex", tool: .codex,
            summary: "New snapshot", timestamp: start.addingTimeInterval(3),
            codexMetadata: CodexSessionMetadata(lastAssistantMessage: "C")))))
        #expect(state.session(id: "start-metadata")?.codexMetadata?.lastAssistantMessage == "C")
    }

    @Test(arguments: [false, true])
    func replayCannotRestoreSupersededEqualClock(cleared: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "equal-metadata", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        let a = AgentEvent.sessionMetadataUpdated(SessionMetadataUpdated(sessionID: "equal-metadata",
            codexMetadata: CodexSessionMetadata(lastAssistantMessage: "A"), timestamp: start.addingTimeInterval(2)))
        state.apply(a)
        state.apply(.sessionMetadataUpdated(SessionMetadataUpdated(sessionID: "equal-metadata",
            codexMetadata: cleared ? CodexSessionMetadata() : CodexSessionMetadata(lastAssistantMessage: "B"), timestamp: start.addingTimeInterval(1))))
        let expected = state
        state.apply(.replayed(a))
        #expect(state == expected)
        let record = CodexTrackedSessionRecord(session: try #require(state.session(id: "equal-metadata")))
        state = SessionState(sessions: [try JSONDecoder().decode(CodexTrackedSessionRecord.self, from: JSONEncoder().encode(record)).session])
        let restored = state
        state.apply(.replayed(a))
        #expect(state == restored)
        state.apply(.replayed(.sessionMetadataUpdated(SessionMetadataUpdated(sessionID: "equal-metadata",
            codexMetadata: CodexSessionMetadata(lastAssistantMessage: "C"), timestamp: start.addingTimeInterval(3)))))
        #expect(state.session(id: "equal-metadata")?.codexMetadata?.lastAssistantMessage == "C")
    }

    @Test(arguments: [false, true])
    func replayMetadataCannotReplaceANewerValueOrClear(cleared: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "metadata-clock", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        let newest = cleared ? CodexSessionMetadata() : CodexSessionMetadata(lastAssistantMessage: "New preview")
        state.apply(.sessionMetadataUpdated(SessionMetadataUpdated(sessionID: "metadata-clock", codexMetadata: newest, timestamp: start.addingTimeInterval(2))))
        let record = CodexTrackedSessionRecord(session: try #require(state.session(id: "metadata-clock")))
        state = SessionState(sessions: [try JSONDecoder().decode(CodexTrackedSessionRecord.self, from: JSONEncoder().encode(record)).session])
        let expected = state.session(id: "metadata-clock")?.codexMetadata
        state.apply(.replayed(.sessionMetadataUpdated(SessionMetadataUpdated(sessionID: "metadata-clock",
            codexMetadata: CodexSessionMetadata(lastAssistantMessage: "Old preview"), timestamp: start.addingTimeInterval(1)))))
        #expect(state.session(id: "metadata-clock")?.codexMetadata == expected)
        #expect(state.session(id: "metadata-clock")?.lastActivityAt == start)
        state.apply(.sessionMetadataUpdated(SessionMetadataUpdated(sessionID: "metadata-clock",
            codexMetadata: CodexSessionMetadata(lastAssistantMessage: "Live receipt"), timestamp: start.addingTimeInterval(1))))
        #expect(state.session(id: "metadata-clock")?.codexMetadata?.lastAssistantMessage == "Live receipt")
    }

    @Test
    func remoteContextRestoresIdentityWithoutRestoringLiveness() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var local = AgentSession(id: "remote-context", title: "Claude", tool: .claudeCode, attachmentState: .detached,
            phase: .completed, summary: "Restored", updatedAt: start)
        local.processNotSeenCount = 7
        var remote = local
        remote.isRemote = true
        remote.isProcessAlive = true
        remote.attachmentState = .attached
        remote.processNotSeenCount = 0
        let decoded = try JSONDecoder().decode(SessionContextRestored.self, from: JSONEncoder().encode(SessionContextRestored(session: remote)))
        var state = SessionState(sessions: [local])
        state.apply(.sessionContextRestored(decoded))
        let restored = try #require(state.session(id: local.id))
        #expect(restored.isRemote)
        #expect(!restored.isProcessAlive)
        #expect(restored.attachmentState == .detached)
        #expect(restored.processNotSeenCount == 7)
    }

    @Test(arguments: [false, true], [-1.0, 0.0, 1.0])
    func replayedStartPreservesOnlyNewerWaitingState(isQuestion: Bool, requestOffset: Double) throws {
        let startedAt = Date(timeIntervalSince1970: 10_000)
        var ended = AgentSession(id: "replayed-start", title: "Codex", tool: .codex,
            origin: .live, attachmentState: .detached, phase: .completed,
            summary: "Ended", updatedAt: startedAt.addingTimeInterval(-2))
        ended.isSessionEnded = true
        ended.isHookManaged = true
        ended.isProcessAlive = false
        ended.processNotSeenCount = 7
        var state = SessionState(sessions: [ended])
        let requestAt = startedAt.addingTimeInterval(requestOffset)
        let request: AgentEvent = isQuestion
            ? .questionAsked(QuestionAsked(sessionID: ended.id,
                prompt: QuestionPrompt(title: "Choose", options: ["Yes"], isStatusPlaceholder: true), timestamp: requestAt))
            : .permissionRequested(PermissionRequested(sessionID: ended.id,
                request: PermissionRequest(title: "Approve", summary: "Current tool", affectedPath: "", isStatusPlaceholder: true), timestamp: requestAt))
        state.apply(request)
        let waiting = try #require(state.session(id: ended.id))
        let start = AgentEvent.replayed(.sessionStarted(SessionStarted(sessionID: ended.id,
            title: "Restored", tool: .codex, origin: .live, initialPhase: .running,
            summary: "Started", timestamp: startedAt)))
        #expect(state.accepts(start))
        state.apply(start)
        let restored = try #require(state.session(id: ended.id))
        if requestOffset > 0 {
            #expect(restored.phase == waiting.phase)
            #expect(restored.summary == waiting.summary)
            #expect(restored.permissionRequest == waiting.permissionRequest)
            #expect(restored.questionPrompt == waiting.questionPrompt)
            #expect(restored.actionableRequestAt == requestAt)
        } else {
            #expect(restored.phase == .running)
            #expect(restored.summary == "Started")
            #expect(restored.actionableRequestID == nil)
            #expect(restored.actionableRequestAt == nil)
        }
        #expect(restored.updatedAt == max(startedAt, requestAt))
        #expect(restored.lastActivityAt == startedAt)
        #expect(restored.lastCompletionAt == ended.lastCompletionAt)
        #expect(!restored.isSessionEnded)
        #expect(!restored.isProcessAlive)
        #expect(restored.attachmentState == .detached)
        #expect(restored.processNotSeenCount == 7)
        #expect(restored.isHookManaged)
    }

    @Test(arguments: [false, true])
    func unidentifiedBoundarySurvivesPartialContextAndWire(isStatus: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let session = AgentSession(id: "unknown-boundary", title: "Codex", tool: .codex,
            phase: .completed, summary: "Done", updatedAt: start)
        var state = SessionState(sessions: [session])
        state.apply(.activityUpdated(SessionActivityUpdated(sessionID: session.id, summary: "New turn", phase: .running,
            timestamp: start.addingTimeInterval(1), isStatusObservation: isStatus, startsNewTurn: true)))
        var context = try #require(state.session(id: session.id))
        #expect(context.completionEvidence?.codexTurnStartedAt == start.addingTimeInterval(1).timeIntervalSince1970)
        #expect(context.completionEvidence?.codexTurnID == nil)
        context.lastActivityAt = start.addingTimeInterval(2)
        context.completionEvidence?.codexTurnStartedAt = nil
        state.apply(.sessionContextRestored(SessionContextRestored(session: context)))
        let retained = try #require(state.session(id: session.id))
        var data = try BridgeCodec.encodeLine(.event(.sessionContextRestored(SessionContextRestored(session: retained))))
        var cursor = 0
        var receiver = SessionState()
        for envelope in try BridgeCodec.decodeLines(from: &data, scanCursor: &cursor) {
            if case let .event(event) = envelope { receiver.apply(event) }
        }
        #expect(receiver.session(id: session.id)?.completionEvidence?.codexTurnStartedAt == start.addingTimeInterval(1).timeIntervalSince1970)
        receiver.apply(.activityUpdated(SessionActivityUpdated(sessionID: session.id, summary: "Another turn", phase: .running,
            timestamp: start.addingTimeInterval(3), isStatusObservation: isStatus, startsNewTurn: true)))
        #expect(receiver.session(id: session.id)?.completionEvidence?.codexTurnStartedAt == start.addingTimeInterval(3).timeIntervalSince1970)
    }

    @Test(arguments: ["A", "B", ""])
    func partialEvidencePreservesOnlyTheSameIdentifiedTurn(turnID: String) {
        let start = Date(timeIntervalSince1970: 10_000)
        let known = SessionCompletionEvidence(activity: start.addingTimeInterval(3), codexTurnID: "A",
            codexTurnStartedAt: start, codexTurnCompletedAt: start.addingTimeInterval(4))
        let incoming = SessionCompletionEvidence(activity: start.addingTimeInterval(2),
            codexTurnID: turnID.isEmpty ? nil : turnID)
        let merged = incoming.preservingKnownEvidence(from: known)
        if turnID == "A" {
            #expect(merged == known)
        } else {
            #expect(merged == incoming)
        }
    }

    @Test(arguments: [4.0, 5.0, 6.0])
    func restoredContextCannotReplaceANewerCompletedTurn(activityOffset: Double) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var current = AgentSession(id: "context-turn", title: "Codex", tool: .codex,
            phase: .completed, summary: "B done", updatedAt: start.addingTimeInterval(5))
        current.lastActivityAt = start
        current.completionEvidence = SessionCompletionEvidence(activity: start, codexTurnID: "B")
        var context = current
        context.phase = .running
        context.lastActivityAt = start.addingTimeInterval(activityOffset)
        context.lastCompletionAt = nil
        context.completionEvidence = SessionCompletionEvidence(activity: context.lastActivityAt, codexTurnID: "C")
        var state = SessionState(sessions: [current])
        state.apply(.sessionContextRestored(SessionContextRestored(session: context)))
        let restored = try #require(state.session(id: current.id))
        let expectedTurn = activityOffset > 5 ? "C" : "B"
        #expect(restored.completionEvidence?.codexTurnID == expectedTurn)
        #expect(restored.lastCompletionAt == current.lastCompletionAt)
        #expect(restored.phase == .completed)
        #expect(state.accepts(.sessionCompleted(SessionCompleted(sessionID: current.id, summary: "Done",
            timestamp: start.addingTimeInterval(7), codexTurnID: expectedTurn))))
    }

    @Test(arguments: [-1.0, 0.0, 1.0], [0, 1, 2, 3])
    func missedRequestCleanupUsesIssueTimeAgainstCompletion(completionOffset: Double, scenario: Int) throws {
        let restoresContext = scenario % 2 == 1
        let usesActivity = scenario >= 2
        let issuedAt = Date(timeIntervalSince1970: 10_000)
        let completed = AgentSession(id: "missed-cleanup", title: "Codex", tool: .codex,
            phase: .completed, summary: "Done", updatedAt: issuedAt.addingTimeInterval(completionOffset))
        var state = SessionState(sessions: [completed])
        let requestID = UUID()
        if restoresContext {
            var context = completed
            context.phase = .waitingForApproval
            context.lastActivityAt = issuedAt
            state.apply(.sessionContextRestored(SessionContextRestored(session: context)))
        }
        let before = try #require(state.session(id: completed.id))
        let cleanup = AgentEvent.actionableStateResolved(ActionableStateResolved(sessionID: completed.id,
            summary: "Hook process disconnected.", timestamp: issuedAt.addingTimeInterval(2),
            resolvedRequestID: requestID, resolvedRequestIssuedAt: issuedAt))
        let activity = AgentEvent.activityUpdated(SessionActivityUpdated(sessionID: completed.id,
            summary: "Hook process disconnected.", phase: .running, timestamp: issuedAt.addingTimeInterval(2),
            resolvedRequestID: requestID, resolvedRequestIssuedAt: issuedAt))
        state.apply(.replayed(usesActivity ? activity : cleanup))
        let after = try #require(state.session(id: completed.id))
        if completionOffset < 0 {
            #expect(after.phase == .running)
            #expect(after.summary == "Hook process disconnected.")
            #expect(after.updatedAt == issuedAt.addingTimeInterval(2))
            #expect(after.lastActivityAt == after.updatedAt)
        } else {
            #expect(after == before)
        }
    }

    @Test(arguments: [AgentTool.pi, .ohMyPi], [-1.0, 0.0, 1.0, 12.0])
    func onlyNewerReplayedStartReopensEndedSession(tool: AgentTool, offset: Double) throws {
        let endedAt = Date(timeIntervalSince1970: 20_000)
        var ended = AgentSession(
            id: "resumed-session", title: "Ended", tool: tool, origin: .live,
            attachmentState: .detached, phase: .completed, summary: "Ended", updatedAt: endedAt
        )
        ended.isHookManaged = true
        ended.isSessionEnded = true
        ended.processNotSeenCount = 7
        ended.lastHeartbeatAt = endedAt.addingTimeInterval(-1)
        // Display-only updates must not prevent a new lifecycle start.
        ended.updatedAt = endedAt.addingTimeInterval(10)
        let startAt = endedAt.addingTimeInterval(offset)
        let start = AgentEvent.replayed(.sessionStarted(SessionStarted(
            sessionID: ended.id, title: "Resumed", tool: tool, origin: .live,
            initialPhase: .completed, summary: "Ready", timestamp: startAt
        )))
        let other = AgentSession(
            id: "other", title: "Other", tool: tool, phase: .completed,
            summary: "Done", updatedAt: endedAt.addingTimeInterval(5)
        )
        var receiver = SessionState(sessions: [ended, other])
        receiver.apply(start)
        let resumed = try #require(receiver.session(id: ended.id))
        let shouldReopen = offset > 0
        #expect(resumed.isSessionEnded == !shouldReopen)
        #expect(!resumed.isProcessAlive)
        #expect(resumed.attachmentState == .detached)
        #expect(resumed.processNotSeenCount == 7)
        #expect(resumed.lastHeartbeatAt == (shouldReopen ? startAt : ended.lastHeartbeatAt))
        #expect(resumed.updatedAt == max(ended.updatedAt, startAt))
        #expect(receiver.sessions.first?.id == ended.id)
        #expect(resumed.lastCompletionAt == (offset >= 0 ? startAt : endedAt))

        // The replayed start's original time is the expiry anchor. The old
        // heartbeat must not immediately end a newly resumed session.
        #expect(receiver.expireStalePiHeartbeats(before: startAt).isEmpty)
        let heartbeatAt = endedAt.addingTimeInterval(max(2, offset + 1))
        receiver.apply(.sessionHeartbeat(SessionHeartbeat(sessionID: ended.id, timestamp: heartbeatAt)))
        let live = try #require(receiver.session(id: ended.id))
        #expect(live.isSessionEnded == !shouldReopen)
        #expect(live.isProcessAlive == shouldReopen)
        #expect(live.processNotSeenCount == (shouldReopen ? 0 : 7))
        #expect(live.isVisibleInIsland == shouldReopen)
        if shouldReopen {
            #expect(live.lastHeartbeatAt == heartbeatAt)
            // After this lifecycle expires, its duplicate start is still old
            // even though the latest activity was only a heartbeat.
            #expect(receiver.expireStalePiHeartbeats(before: heartbeatAt.addingTimeInterval(1)) == [ended.id])
            let expired = try #require(receiver.session(id: ended.id))
            receiver.apply(start)
            #expect(receiver.session(id: ended.id)?.isSessionEnded == true)
            #expect(receiver.session(id: ended.id)?.lastHeartbeatAt == expired.lastHeartbeatAt)
        }
    }

    @Test(arguments: [AgentTool.codex, .pi, .ohMyPi], ["ended", "hook", "process"])
    func replayedStartPreservesMonitoringDecisions(tool: AgentTool, monitoring: String) throws {
        let timestamp = Date(timeIntervalSince1970: 10_000)
        let ended = monitoring == "ended"
        var previous = AgentSession(
            id: "replayed-start", title: "Previous", tool: tool, origin: .live,
            attachmentState: .detached, phase: ended ? .completed : .running,
            summary: "Previous", updatedAt: timestamp
        )
        previous.isHookManaged = monitoring != "process"
        previous.isSessionEnded = ended
        previous.isProcessAlive = false
        previous.processNotSeenCount = 7
        previous.lastHeartbeatAt = timestamp.addingTimeInterval(1)
        previous.heartbeatReconnectStartedAt = timestamp.addingTimeInterval(2)
        let start = AgentEvent.sessionStarted(SessionStarted(
            sessionID: previous.id, title: "Restored", tool: tool, origin: .live,
            initialPhase: .running, summary: "Start", timestamp: timestamp
        ))
        var receiver = SessionState(sessions: [previous])
        receiver.apply(.replayed(start))
        let restored = try #require(receiver.session(id: previous.id))
        #expect(restored.title == "Restored")
        #expect(restored.attachmentState == previous.attachmentState)
        #expect(restored.isSessionEnded == ended)
        #expect(!restored.isProcessAlive)
        #expect(restored.processNotSeenCount == 7)
        #expect(restored.isHookManaged == previous.isHookManaged)
        #expect(restored.isVisibleInIsland == previous.isVisibleInIsland)
        #expect(restored.lastHeartbeatAt == previous.lastHeartbeatAt)
        #expect(restored.heartbeatReconnectStartedAt == previous.heartbeatReconnectStartedAt)

        // A real start still supplies fresh liveness and reopens the session.
        receiver.apply(start)
        let live = try #require(receiver.session(id: previous.id))
        #expect(live.attachmentState == .attached)
        #expect(!live.isSessionEnded)
        #expect(live.isProcessAlive)
        #expect(live.processNotSeenCount == 0)

        var empty = SessionState()
        empty.apply(.replayed(start))
        let recovered = try #require(empty.session(id: previous.id))
        #expect(recovered.title == "Restored")
        #expect(!recovered.isProcessAlive)
        #expect(recovered.attachmentState == .stale)
    }

    @Test(arguments: [AgentTool.pi, .ohMyPi], [false, true])
    func historicalHeartbeatRecoversMissingContextWithoutFreshLiveness(tool: AgentTool, isReplay: Bool) throws {
        let timestamp = Date(timeIntervalSince1970: 10_000)
        let start = SessionStarted(
            sessionID: "heartbeat-recovery", title: "Recovered", tool: tool, origin: .live,
            initialPhase: .running, summary: "Working", timestamp: timestamp
        )
        let heartbeat = AgentEvent.sessionHeartbeat(SessionHeartbeat(
            sessionID: start.sessionID, timestamp: timestamp.addingTimeInterval(1), recoverySession: start
        ))
        var receiver = SessionState()
        receiver.apply(isReplay ? .replayed(heartbeat) : heartbeat)
        let recovered = try #require(receiver.session(id: start.sessionID))
        #expect(recovered.title == start.title)
        #expect(recovered.isProcessAlive == !isReplay)
        #expect(recovered.attachmentState == (isReplay ? .stale : .attached))
        #expect(recovered.lastHeartbeatAt == timestamp.addingTimeInterval(1))
        #expect(receiver.expireStalePiHeartbeats(before: timestamp.addingTimeInterval(2)) == [start.sessionID])
    }

    @Test(arguments: [false, true], [-1.0, 0.0, 1.0])
    func heartbeatOrderingAndReplayPreserveMonitoring(isReplay: Bool, offset: Double) throws {
        let timestamp = Date(timeIntervalSince1970: 10_000)
        var previous = AgentSession(
            id: "heartbeat-order", title: "Pi", tool: .pi, origin: .live,
            attachmentState: .detached, phase: .running, summary: "Working", updatedAt: timestamp
        )
        previous.isHookManaged = false
        previous.processNotSeenCount = 7
        previous.lastHeartbeatAt = timestamp
        previous.heartbeatReconnectStartedAt = timestamp
        let heartbeat = AgentEvent.sessionHeartbeat(SessionHeartbeat(
            sessionID: previous.id, timestamp: timestamp.addingTimeInterval(offset)
        ))
        var receiver = SessionState(sessions: [previous])
        receiver.apply(isReplay ? .replayed(heartbeat) : heartbeat)
        let result = try #require(receiver.session(id: previous.id))
        let updatesLiveness = !isReplay && offset >= 0
        #expect(result.lastHeartbeatAt == timestamp.addingTimeInterval(max(0, offset)))
        #expect(result.isProcessAlive == updatesLiveness)
        #expect(result.isHookManaged == updatesLiveness)
        #expect(result.processNotSeenCount == (updatesLiveness ? 0 : 7))
        #expect(result.heartbeatReconnectStartedAt == (updatesLiveness ? nil : timestamp))
        #expect(result.attachmentState == .detached)

        previous.isSessionEnded = true
        receiver = SessionState(sessions: [previous])
        receiver.apply(isReplay ? .replayed(heartbeat) : heartbeat)
        #expect(receiver.session(id: previous.id) == previous)
    }

    @Test(arguments: [false, true])
    func historicalRequestsCannotResurrectNewerState(isQuestion: Bool) throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let completed = AgentSession(
            id: "history", title: "Finished", tool: .hermes, phase: .completed,
            summary: "Newer result", updatedAt: now.addingTimeInterval(2)
        )
        let requestID = UUID()
        let request: AgentEvent = isQuestion
            ? .questionAsked(QuestionAsked(sessionID: completed.id, prompt: QuestionPrompt(
                id: requestID, title: "Old question", options: ["Yes"]
            ), timestamp: now))
            : .permissionRequested(PermissionRequested(sessionID: completed.id, request: PermissionRequest(
                id: requestID, title: "Old permission", summary: "Old", affectedPath: "/tmp"
            ), timestamp: now))
        let replay = AgentEvent.replayed(request)
        let wire = try BridgeCodec.encodeLine(.event(replay))
        var buffer = wire
        var cursor = 0
        #expect(try BridgeCodec.decodeLines(from: &buffer, scanCursor: &cursor) == [.event(replay)])
        var state = SessionState(sessions: [completed])
        state.apply(replay)
        state.apply(.replayed(.actionableStateResolved(ActionableStateResolved(
            sessionID: completed.id, summary: "Old resolution", timestamp: now.addingTimeInterval(1),
            resolvedRequestID: requestID, resolvedRequestIssuedAt: now
        ))))
        #expect(state.session(id: completed.id) == completed)
        // The separate current-pending path is still authoritative, even when
        // its issue time predates a more recent local completion or dismissal.
        state.apply(request)
        #expect(state.session(id: completed.id)?.actionableRequestID == requestID)
    }

    @Test(arguments: [false, true], [false, true])
    func resolutionOrdersActionsByIssueTimeRatherThanDeliveryTime(newerReceiver: Bool, isQuestion: Bool) {
        let now = Date(timeIntervalSince1970: 10_000)
        let current = AgentSession(
            id: "ordered", title: "Pending", tool: .claudeCode,
            phase: isQuestion ? .waitingForAnswer : .waitingForApproval,
            summary: "Current", updatedAt: now.addingTimeInterval(newerReceiver ? 3 : 1),
            permissionRequest: isQuestion ? nil : PermissionRequest(title: "Current", summary: "Current", affectedPath: "/tmp"),
            questionPrompt: isQuestion ? QuestionPrompt(title: "Current", options: ["Yes"]) : nil
        )
        let event = AgentEvent.activityUpdated(SessionActivityUpdated(
            sessionID: current.id, summary: "Resolved", phase: .running, timestamp: now.addingTimeInterval(4),
            resolvedRequestID: UUID(), resolvedRequestIssuedAt: now.addingTimeInterval(2)
        ))
        var state = SessionState(sessions: [current])
        // Context may advance the session's activity clock, but must retain
        // the issue time of an existing request for the identity comparison.
        var context = current
        context.lastActivityAt = now.addingTimeInterval(3)
        state.apply(.sessionContextRestored(SessionContextRestored(session: context)))
        state.apply(event)
        #expect(state.session(id: current.id)?.phase == (newerReceiver ? current.phase : .running))
        #expect((state.session(id: current.id)?.actionableRequestID != nil) == newerReceiver)
    }

    @Test
    func rolloutReplyArrivingAfterAppServerCompletionStillUpdatesContent() {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(
            id: "codex", title: "Codex", tool: .codex, phase: .running,
            summary: "Working", updatedAt: start,
            codexMetadata: CodexSessionMetadata(lastAssistantMessage: "Previous reply")
        )])
        state.apply(.activityUpdated(SessionActivityUpdated(
            sessionID: "codex", summary: "Turn completed.", phase: .completed,
            timestamp: start.addingTimeInterval(3)
        )))
        let events = CodexRolloutReducer.events(
            from: nil,
            to: CodexRolloutSnapshot(
                summary: "Final reply", phase: .completed, updatedAt: start.addingTimeInterval(2),
                lastAssistantMessage: "Final reply", isCompleted: true
            ),
            sessionID: "codex", transcriptPath: "/tmp/rollout.jsonl"
        )
        for event in events { state.apply(event) }
        #expect(state.session(id: "codex")?.codexMetadata?.lastAssistantMessage == "Final reply")
        #expect(state.session(id: "codex")?.phase == .completed)
        #expect(state.session(id: "codex")?.lastCompletionAt == start.addingTimeInterval(3))
        #expect(state.session(id: "codex")?.updatedAt == start.addingTimeInterval(3))
    }

    @Test
    func historicalMetadataStillRequiresLifecycleFreshness() throws {
        let timestamp = Date(timeIntervalSince1970: 10_000)
        let session = AgentSession(
            id: "metadata", title: "Completed", tool: .codex, phase: .completed,
            summary: "Current result", updatedAt: timestamp,
            codexMetadata: CodexSessionMetadata(lastAssistantMessage: "Current reply")
        )
        let metadata = SessionMetadataUpdated(
            sessionID: session.id, codexMetadata: CodexSessionMetadata(lastAssistantMessage: "Old reply"),
            timestamp: timestamp.addingTimeInterval(-1)
        )
        // Older wire payloads omit the optional source. Replay still guards them.
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(SessionMetadataUpdated.self, from: encoder.encode(metadata))
        #expect(legacy.source == nil)
        var rollout = metadata
        rollout.source = .rollout
        let events: [AgentEvent] = [
            .replayed(.sessionMetadataUpdated(legacy)),
            .replayed(.sessionMetadataUpdated(rollout)),
            .replayed(.hermesSessionMetadataUpdated(HermesSessionMetadataUpdated(
                sessionID: session.id, hermesMetadata: HermesSessionMetadata(),
                timestamp: metadata.timestamp
            )))
        ]
        for event in events {
            var state = SessionState(sessions: [session])
            #expect(!state.accepts(event))
            state.apply(event)
            #expect(state.session(id: session.id) == session)
        }
    }

    @Test(arguments: SessionPhase.allCases, [false, true])
    func delayedLiveContextPreservesLifecycleButHistoricalContextIsRejected(
        phase: SessionPhase, isReplay: Bool
    ) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let producedAt = start.addingTimeInterval(1)
        let receivedStatusAt = start.addingTimeInterval(2)
        let target = JumpTarget(
            terminalApp: "Codex.app", workspaceName: "Workspace", paneTitle: "Thread", codexThreadID: "context"
        )
        let events: [(AgentTool, AgentEvent)] = [
            (.codex, .jumpTargetUpdated(JumpTargetUpdated(
                sessionID: "context", jumpTarget: target, timestamp: producedAt
            ))),
            (.codex, .sessionMetadataUpdated(SessionMetadataUpdated(
                sessionID: "context", codexMetadata: CodexSessionMetadata(lastAssistantMessage: "Latest reply"),
                timestamp: producedAt
            ))),
            (.codex, .sessionMetadataUpdated(SessionMetadataUpdated(
                sessionID: "context", codexMetadata: CodexSessionMetadata(lastAssistantMessage: "Latest reply"),
                timestamp: producedAt, source: .rollout
            ))),
            (.claudeCode, .claudeSessionMetadataUpdated(ClaudeSessionMetadataUpdated(
                sessionID: "context", claudeMetadata: ClaudeSessionMetadata(lastAssistantMessage: "Latest reply"),
                timestamp: producedAt
            ))),
            (.geminiCLI, .geminiSessionMetadataUpdated(GeminiSessionMetadataUpdated(
                sessionID: "context", geminiMetadata: GeminiSessionMetadata(lastAssistantMessage: "Latest reply"),
                timestamp: producedAt
            ))),
            (.openCode, .openCodeSessionMetadataUpdated(OpenCodeSessionMetadataUpdated(
                sessionID: "context", openCodeMetadata: OpenCodeSessionMetadata(lastAssistantMessage: "Latest reply"),
                timestamp: producedAt
            ))),
            (.cursor, .cursorSessionMetadataUpdated(CursorSessionMetadataUpdated(
                sessionID: "context", cursorMetadata: CursorSessionMetadata(lastAssistantMessage: "Latest reply"),
                timestamp: producedAt
            ))),
            (.pi, .piSessionMetadataUpdated(PiSessionMetadataUpdated(
                sessionID: "context", piMetadata: PiSessionMetadata(lastAssistantMessage: "Latest reply"),
                timestamp: producedAt
            ))),
            (.hermes, .hermesSessionMetadataUpdated(HermesSessionMetadataUpdated(
                sessionID: "context", hermesMetadata: HermesSessionMetadata(lastAssistantMessage: "Latest reply"),
                jumpTarget: target, timestamp: producedAt
            )))
        ]
        for (tool, contextEvent) in events {
            var state = SessionState(sessions: [AgentSession(
                id: "context", title: "Session", tool: tool, phase: .running,
                summary: "Working", updatedAt: start
            )])
            // Another source delivers lifecycle evidence before the already
            // produced metadata reaches the receiver over the bridge stream.
            switch phase {
            case .running, .completed:
                state.apply(.activityUpdated(SessionActivityUpdated(
                    sessionID: "context", summary: "Current status", phase: phase, timestamp: receivedStatusAt
                )))
            case .waitingForApproval:
                state.apply(.permissionRequested(PermissionRequested(
                    sessionID: "context", request: PermissionRequest(
                        title: "Approve", summary: "Current request", affectedPath: "/tmp"
                    ), timestamp: receivedStatusAt
                )))
            case .waitingForAnswer:
                state.apply(.questionAsked(QuestionAsked(
                    sessionID: "context", prompt: QuestionPrompt(title: "Choose", options: ["Yes"]),
                    timestamp: receivedStatusAt
                )))
            }
            let previous = try #require(state.session(id: "context"))
            let event = isReplay ? AgentEvent.replayed(contextEvent) : contextEvent
            var wire = try BridgeCodec.encodeLine(.event(event))
            var cursor = 0
            let envelope = try #require(BridgeCodec.decodeLines(from: &wire, scanCursor: &cursor).first)
            guard case let .event(decoded) = envelope else {
                Issue.record("Expected a bridge event")
                continue
            }
            #expect(state.accepts(decoded) == !isReplay)
            state.apply(decoded)
            let result = try #require(state.session(id: "context"))
            if isReplay {
                #expect(result == previous)
                continue
            }
            if case .jumpTargetUpdated = contextEvent {
                #expect(result.jumpTarget == target)
                #expect(result.isCodexAppSession)
            } else {
                #expect(result.lastAssistantMessageText == "Latest reply")
                if tool == .hermes { #expect(result.jumpTarget == target) }
            }
            #expect(result.phase == previous.phase)
            #expect(result.summary == previous.summary)
            #expect(result.permissionRequest == previous.permissionRequest)
            #expect(result.questionPrompt == previous.questionPrompt)
            #expect(result.actionableRequestAt == previous.actionableRequestAt)
            #expect(result.lastActivityAt == previous.lastActivityAt)
            #expect(result.lastCompletionAt == previous.lastCompletionAt)
            #expect(result.updatedAt == receivedStatusAt)
        }
    }

    @Test(arguments: [AgentTool.codex, .claudeCode, .openCode, .cursor, .pi])
    func actualRegistryRoundTripsLifecycleHistory(tool: AgentTool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = root.appendingPathComponent("sessions.json")
        defer { try? FileManager.default.removeItem(at: root) }
        var session = AgentSession(
            id: "persisted", title: "Persisted", tool: tool, phase: .running,
            summary: "Next turn", updatedAt: Date(timeIntervalSince1970: 10_000.875)
        )
        session.lastActivityAt = Date(timeIntervalSince1970: 10_000.625)
        session.lastCompletionAt = Date(timeIntervalSince1970: 10_000.125)
        session.completionEvidence = SessionCompletionEvidence(activity: Date(timeIntervalSince1970: 10_000.375), codexTurnID: "persisted-turn", codexTurnStartedAt: Date(timeIntervalSince1970: 10_000.25))
        let restored: AgentSession
        switch tool {
        case .codex:
            let store = CodexSessionStore(fileURL: file)
            try store.save([CodexTrackedSessionRecord(session: session)])
            restored = try #require(store.load().first).restorableSession
        case .claudeCode:
            let store = ClaudeSessionRegistry(fileURL: file)
            try store.save([ClaudeTrackedSessionRecord(session: session)])
            restored = try #require(store.load().first).restorableSession
        case .openCode:
            let store = OpenCodeSessionRegistry(fileURL: file)
            try store.save([OpenCodeTrackedSessionRecord(session: session)])
            restored = try #require(store.load().first).restorableSession
        case .cursor:
            let store = CursorSessionRegistry(fileURL: file)
            try store.save([CursorTrackedSessionRecord(session: session)])
            restored = try #require(store.load().first).restorableSession
        default:
            let store = PiSessionRegistry(fileURL: file)
            try store.save([PiTrackedSessionRecord(session: session)])
            restored = try #require(store.load().first).restorableSession(at: .now)
        }
        #expect(restored.lastActivityAt == session.lastActivityAt)
        #expect(restored.lastCompletionAt == session.lastCompletionAt)
        #expect(restored.completionEvidence == session.completionEvidence)

        // Load an actual old-format file, not a new record with nil clocks.
        let legacy = Data("""
        [{"sessionID":"legacy","title":"Legacy","tool":"pi","attachmentState":"stale",
          "summary":"Working","phase":"running","updatedAt":"1970-01-01T00:16:40Z"}]
        """.utf8)
        try legacy.write(to: file)
        let legacySession: AgentSession
        switch tool {
        case .codex: legacySession = try #require(CodexSessionStore(fileURL: file).load().first).restorableSession
        case .claudeCode: legacySession = try #require(ClaudeSessionRegistry(fileURL: file).load().first).restorableSession
        case .openCode: legacySession = try #require(OpenCodeSessionRegistry(fileURL: file).load().first).restorableSession
        case .cursor: legacySession = try #require(CursorSessionRegistry(fileURL: file).load().first).restorableSession
        default: legacySession = try #require(PiSessionRegistry(fileURL: file).load().first).restorableSession(at: .now)
        }
        #expect(legacySession.lastActivityAt == Date(timeIntervalSince1970: 1_000))
        #expect(legacySession.lastCompletionAt == nil)
        #expect(try Data(contentsOf: file) == legacy)
    }
}
