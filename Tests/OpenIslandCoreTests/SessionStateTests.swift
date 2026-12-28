import Dispatch
import Foundation
import Testing
@testable import OpenIslandCore

/// Regression coverage for core session lifecycle and visibility behavior.
struct SessionStateTests {
    @Test(arguments: [false, true], [
        "old-cleanup", "old-running", "old-completion",
        "old-equal-cleanup", "old-equal-running", "old-equal-completion",
        "old-equal-unknown-cleanup", "old-equal-unknown-running", "old-equal-unknown-completion",
        "old-equal-no-boundary-cleanup", "old-equal-no-boundary-running", "old-equal-no-boundary-completion",
        "same-cleanup", "same-running", "same-completion",
        "exact-cleanup", "exact-running", "exact-completion",
        "stale-exact-cleanup", "stale-exact-running", "stale-exact-completion",
    ])
    func cleanupCannotResolveANewerTurnPlaceholder(isQuestion: Bool, scenario: String) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let id = "placeholder-turn"
        var state = SessionState(sessions: [AgentSession(id: id, title: "Codex", tool: .codex,
            phase: .running, summary: "A working", updatedAt: start)])
        let oldRequest = PermissionRequest(title: "A permission", summary: "A", affectedPath: "")
        let oldIssuedAt = start.addingTimeInterval(scenario.hasPrefix("old-equal") ? 12 : 10)
        state.apply(.permissionRequested(PermissionRequested(sessionID: id, request: oldRequest,
            timestamp: oldIssuedAt)))
        state.apply(.sessionCompleted(SessionCompleted(sessionID: id, summary: "A done",
            timestamp: start.addingTimeInterval(12), codexTurnID: "A")))
        if !scenario.contains("no-boundary") {
            state.apply(.activityUpdated(SessionActivityUpdated(sessionID: id, summary: "B started", phase: .running,
                timestamp: start.addingTimeInterval(12.5), codexTurnID: scenario.contains("unknown") ? nil : "B", startsNewTurn: true)))
        }
        if isQuestion {
            state.apply(.questionAsked(QuestionAsked(sessionID: id,
                prompt: QuestionPrompt(title: "B question", options: ["Yes"], isStatusPlaceholder: true),
                timestamp: start.addingTimeInterval(13))))
        } else {
            state.apply(.permissionRequested(PermissionRequested(sessionID: id,
                request: PermissionRequest(title: "B permission", summary: "B", affectedPath: "", isStatusPlaceholder: true),
                timestamp: start.addingTimeInterval(13))))
        }
        let before = try #require(state.session(id: id))
        let exact = scenario.contains("exact")
        let stale = scenario.hasPrefix("stale")
        let requestID = exact ? try #require(before.actionableRequestID) : oldRequest.id
        let issuedAt = scenario.hasPrefix("same") ? start.addingTimeInterval(12.75) : oldIssuedAt
        let deliveredAt = start.addingTimeInterval(stale ? 11 : 14)
        let event: AgentEvent
        if scenario.hasSuffix("running") {
            event = .activityUpdated(SessionActivityUpdated(sessionID: id, summary: "Resolved", phase: .running,
                timestamp: deliveredAt, resolvedRequestID: requestID, resolvedRequestIssuedAt: issuedAt))
        } else if scenario.hasSuffix("completion") {
            event = .sessionCompleted(SessionCompleted(sessionID: id, summary: "Resolved", timestamp: deliveredAt,
                resolvedRequestID: requestID, resolvedRequestIssuedAt: issuedAt))
        } else {
            event = .actionableStateResolved(ActionableStateResolved(sessionID: id, summary: "Resolved",
                timestamp: deliveredAt, resolvedRequestID: requestID, resolvedRequestIssuedAt: issuedAt))
        }
        state.apply(.replayed(event))
        let after = try #require(state.session(id: id))
        if scenario.hasPrefix("old") {
            #expect(after == before)
        } else {
            #expect(after.actionableRequestID == nil)
            #expect(after.phase == (!stale && scenario.hasSuffix("completion") ? .completed : .running))
            #expect(after.updatedAt == (stale ? before.updatedAt : deliveredAt))
            #expect(after.summary == (stale ? before.summary : "Resolved"))
            if stale {
                #expect(after.lastActivityAt == before.lastActivityAt)
                #expect(after.lastCompletionAt == before.lastCompletionAt)
            }
        }
    }

    @Test(arguments: [false, true])
    func lateAttributedEvidenceStillRejectsAnOlderBoundary(isCompletion: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "late-attribution", title: "Codex", tool: .codex,
                                   phase: .running, summary: "A working", updatedAt: start)
        session.completionEvidence = SessionCompletionEvidence(activity: start, codexTurnID: "A", codexTurnStartedAt: start)
        var state = SessionState(sessions: [session])
        state.apply(.permissionRequested(PermissionRequested(sessionID: session.id,
            request: PermissionRequest(title: "Tool", summary: "Approve", affectedPath: ""), timestamp: start.addingTimeInterval(3))))
        state.apply(.activityUpdated(SessionActivityUpdated(sessionID: session.id, summary: "Idle", phase: .completed,
            timestamp: start.addingTimeInterval(5), isStatusObservation: true)))
        let late: AgentEvent = isCompletion
            ? .sessionCompleted(SessionCompleted(sessionID: session.id, summary: "A done", timestamp: start.addingTimeInterval(2.5), codexTurnID: "A"))
            : .activityUpdated(SessionActivityUpdated(sessionID: session.id, summary: "A tool", phase: .running,
                                                       timestamp: start.addingTimeInterval(2.5), codexTurnID: "A"))
        #expect(!state.accepts(late))
        state.applyRejectedEvent(late)
        let boundary = AgentEvent.activityUpdated(SessionActivityUpdated(sessionID: session.id, summary: "Old B", phase: .running,
            timestamp: start.addingTimeInterval(4), codexTurnID: "B", startsNewTurn: true, codexTurnStartedAt: start.addingTimeInterval(2)))
        state.applyRejectedEvent(boundary)
        let after = try #require(state.session(id: session.id))
        #expect(after.completionEvidence?.codexTurnID == "A")
        let attributedSignal = isCompletion ? after.completionEvidence?.codexTurnCompletedAt : after.completionEvidence?.codexTurnActivityAt
        #expect(attributedSignal == start.addingTimeInterval(2.5).timeIntervalSince1970)
        #expect(after.completionEvidence?.activity == start.addingTimeInterval(3).timeIntervalSince1970)
        #expect(after.summary == "Idle")
        #expect(after.lastCompletionAt == start.addingTimeInterval(5))
    }

    @Test(arguments: ["request", "identified-activity", "unidentified-turn", "unidentified-activity"])
    func rejectedBoundarySeparatesTurnHistoryFromUnidentifiedActivity(kind: String) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let id = "attributed-activity"
        var state = SessionState(sessions: [AgentSession(id: id, title: "Codex", tool: .codex,
                                                       phase: .running, summary: "Working", updatedAt: start)])
        state.apply(.sessionCompleted(SessionCompleted(sessionID: id, summary: "A done", timestamp: start.addingTimeInterval(1), codexTurnID: "A")))
        if kind == "request" {
            state.apply(.permissionRequested(PermissionRequested(sessionID: id,
                request: PermissionRequest(title: "Tool", summary: "Approve", affectedPath: ""), timestamp: start.addingTimeInterval(3))))
        } else {
            state.apply(.activityUpdated(SessionActivityUpdated(sessionID: id, summary: "Activity", phase: .running,
                timestamp: start.addingTimeInterval(3), codexTurnID: kind == "identified-activity" ? "A" : nil,
                startsNewTurn: kind == "unidentified-turn")))
        }
        state.apply(.activityUpdated(SessionActivityUpdated(sessionID: id, summary: "Idle", phase: .completed,
                                                             timestamp: start.addingTimeInterval(5), isStatusObservation: true)))
        let before = try #require(state.session(id: id))
        let boundary = AgentEvent.activityUpdated(SessionActivityUpdated(sessionID: id, summary: "B started", phase: .running,
            timestamp: start.addingTimeInterval(4), codexTurnID: "B", startsNewTurn: true, codexTurnStartedAt: start.addingTimeInterval(2)))
        #expect(!state.accepts(boundary))
        state.applyRejectedEvent(boundary)
        let after = try #require(state.session(id: id))
        let recovers = kind == "request" || kind == "unidentified-activity"
        #expect(after.completionEvidence?.codexTurnID == (recovers ? "B" : before.completionEvidence?.codexTurnID))
        #expect(after.completionEvidence?.activity == start.addingTimeInterval(3).timeIntervalSince1970)
        #expect(after.phase == before.phase)
        #expect(after.lastCompletionAt == before.lastCompletionAt)
    }

    @Test(arguments: [false, true])
    func completionEvidencePreservesAttributionAndLegacyFreshness(knownActivity: Bool) throws {
        var evidence = SessionCompletionEvidence(activity: Date(timeIntervalSince1970: 1), codexTurnID: "A")
        evidence.activity = 3
        if !knownActivity { evidence.codexTurnActivityAt = nil }
        let decoded = try JSONDecoder().decode(SessionCompletionEvidence.self, from: JSONEncoder().encode(evidence))
        #expect(decoded == evidence)
        let legacy = try JSONDecoder().decode(SessionCompletionEvidence.self, from: Data(#"{"activity":3,"codexTurnID":"A"}"#.utf8))
        #expect(legacy.codexTurnActivityAt == 3)
    }

    @Test
    func replayedResolutionPreservesNewerPlaceholderDisplayTime() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "replayed-placeholder", title: "Codex", tool: .codex,
                                   phase: .waitingForApproval, summary: "Waiting", updatedAt: start.addingTimeInterval(5),
                                   permissionRequest: PermissionRequest(title: "Waiting", summary: "Status", affectedPath: "", isStatusPlaceholder: true))
        session.lastActivityAt = start
        var state = SessionState(sessions: [session])
        state.apply(.replayed(.activityUpdated(SessionActivityUpdated(
            sessionID: session.id, summary: "Hook disconnected", phase: .running,
            timestamp: start.addingTimeInterval(3), resolvedRequestID: UUID(), resolvedRequestIssuedAt: start.addingTimeInterval(2)
        ))))
        let resolved = try #require(state.session(id: session.id))
        #expect(resolved.phase == .running)
        #expect(resolved.actionableRequestID == nil)
        #expect(resolved.updatedAt == session.updatedAt)
        #expect(resolved.lastActivityAt == start.addingTimeInterval(3))
    }

    @Test(arguments: [false, true])
    func rejectedOldBoundaryCannotIdentifyANewerUnidentifiedTurn(replay: Bool) {
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "unidentified-current", title: "Codex", tool: .codex,
                                   phase: .running, summary: "Current turn", updatedAt: start.addingTimeInterval(5))
        session.completionEvidence = SessionCompletionEvidence(activity: start.addingTimeInterval(5))
        var state = SessionState(sessions: [session])
        let boundary = AgentEvent.activityUpdated(SessionActivityUpdated(sessionID: session.id, summary: "Old turn", phase: .running,
                                                                         timestamp: start.addingTimeInterval(4), codexTurnID: "old", startsNewTurn: true,
                                                                         codexTurnStartedAt: start.addingTimeInterval(2)))
        let delivered = replay ? AgentEvent.replayed(boundary) : boundary
        #expect(!state.accepts(delivered))
        state.apply(delivered)
        #expect(state.session(id: session.id) == session)
        let completion = AgentEvent.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "Current done",
                                                                       timestamp: start.addingTimeInterval(6), codexTurnID: "current"))
        #expect(state.accepts(completion))
        state.apply(completion)
        #expect(state.session(id: session.id)?.phase == .completed)
        #expect(state.session(id: session.id)?.completionEvidence?.codexTurnID == "current")
    }

    @Test(arguments: [false, true], [false, true])
    func acceptedBoundaryPreservesLaterRequestActivity(isQuestion: Bool, cleanupBeforeBoundary: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "request-before-boundary", title: "Codex", tool: .codex,
                                   phase: .completed, summary: "A done", updatedAt: start)
        session.completionEvidence = SessionCompletionEvidence(activity: start, codexTurnID: "A")
        var state = SessionState(sessions: [session])
        let requestID = UUID()
        let request: AgentEvent = isQuestion
            ? .questionAsked(QuestionAsked(sessionID: session.id, prompt: QuestionPrompt(id: requestID, title: "Choose", options: ["Yes"]), timestamp: start.addingTimeInterval(3)))
            : .permissionRequested(PermissionRequested(sessionID: session.id, request: PermissionRequest(id: requestID, title: "Approve", summary: "Tool", affectedPath: "/tmp"), timestamp: start.addingTimeInterval(3)))
        state.apply(request)
        if cleanupBeforeBoundary {
            state.apply(.actionableStateResolved(ActionableStateResolved(sessionID: session.id, summary: "Resolved", timestamp: start.addingTimeInterval(3.5), resolvedRequestID: requestID)))
        }
        let boundary = SessionActivityUpdated(sessionID: session.id, summary: "B running", phase: .running,
                                             timestamp: start.addingTimeInterval(4), codexTurnID: "B", startsNewTurn: true,
                                             codexTurnStartedAt: start.addingTimeInterval(2))
        #expect(state.accepts(.activityUpdated(boundary)))
        #expect(state.acceptsRolloutActivity(boundary))
        state.apply(.activityUpdated(boundary))
        let current = try #require(state.session(id: session.id))
        #expect(current.completionEvidence?.codexTurnID == "B")
        #expect(current.completionEvidence?.codexTurnStartedAt == start.addingTimeInterval(2).timeIntervalSince1970)
        #expect(current.completionEvidence?.activity == start.addingTimeInterval(3).timeIntervalSince1970)
        #expect(current.actionableRequestID == (cleanupBeforeBoundary ? nil : requestID))
        if !cleanupBeforeBoundary {
            state.apply(.actionableStateResolved(ActionableStateResolved(sessionID: session.id, summary: "Resolved", timestamp: start.addingTimeInterval(4.5), resolvedRequestID: requestID)))
        }
        let completion = AgentEvent.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "B done", timestamp: start.addingTimeInterval(5), codexTurnID: "B"))
        #expect(state.accepts(completion))
        state.apply(completion)
        #expect(state.session(id: session.id)?.phase == .completed)
        #expect(state.session(id: session.id)?.summary == "B done")
        let completed = state
        state.apply(.replayed(.activityUpdated(boundary)))
        state.apply(.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "Old A", timestamp: start.addingTimeInterval(6), codexTurnID: "A")))
        #expect(state == completed)
    }

    @Test(arguments: ["A", "B"])
    func rolloutBoundaryIsComparedWithReceiversCompletedTurn(receiverTurn: String) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "watcher-behind", title: "Codex", tool: .codex,
                                   phase: .completed, summary: "Receiver done", updatedAt: start.addingTimeInterval(3))
        session.completionEvidence = SessionCompletionEvidence(activity: start, codexTurnID: receiverTurn)
        var state = SessionState(sessions: [session])
        let oldSnapshot = CodexRolloutSnapshot(summary: "A done", phase: .completed, updatedAt: start, isCompleted: true, turnID: "A")
        let running = CodexRolloutSnapshot(summary: "B tool", phase: .running, updatedAt: start.addingTimeInterval(4),
                                          turnID: "B", turnStartedAt: start.addingTimeInterval(2))
        let event = try #require(CodexRolloutReducer.events(from: oldSnapshot, to: running, sessionID: session.id, transcriptPath: "/tmp/watcher-behind").last)
        guard case let .activityUpdated(payload) = event else { Issue.record("Expected rollout activity"); return }
        #expect(payload.startsNewTurn == true)
        #expect(state.accepts(event))
        let allowed = state.acceptsRolloutActivity(payload)
        #expect(allowed == (receiverTurn == "A"))
        if allowed { state.apply(event) }
        if receiverTurn == "B" {
            #expect(state.session(id: session.id) == session)
        } else {
            #expect(state.session(id: session.id)?.phase == .running)
            #expect(state.session(id: session.id)?.completionEvidence?.codexTurnID == "B")
        }
    }

    @Test
    func restoredActiveTurnCanReopenThePreviousCompletionCard() {
        let start = Date(timeIntervalSince1970: 10_000)
        var previous = AgentSession(id: "context-boundary", title: "Codex", tool: .codex,
                                    phase: .completed, summary: "A done", updatedAt: start)
        previous.completionEvidence = SessionCompletionEvidence(activity: nil, codexTurnID: "A")
        var state = SessionState(sessions: [previous])
        var context = AgentSession(id: previous.id, title: "Codex", tool: .codex,
                                   phase: .running, summary: "B running", updatedAt: start.addingTimeInterval(2))
        context.completionEvidence = SessionCompletionEvidence(activity: start.addingTimeInterval(2), codexTurnID: "B", codexTurnStartedAt: start.addingTimeInterval(1))
        state.apply(.sessionContextRestored(SessionContextRestored(session: context)))
        #expect(state.session(id: previous.id)?.phase == .completed)
        #expect(state.session(id: previous.id)?.completionEvidence?.codexTurnID == "B")
        let boundary = SessionActivityUpdated(sessionID: previous.id, summary: "B tool", phase: .running,
                                             timestamp: start.addingTimeInterval(3), codexTurnID: "B", startsNewTurn: true,
                                             codexTurnStartedAt: start.addingTimeInterval(1))
        #expect(state.acceptsRolloutActivity(boundary))
        state.apply(.activityUpdated(boundary))
        #expect(state.session(id: previous.id)?.phase == .running)
        #expect(state.session(id: previous.id)?.completionEvidence?.activity == start.addingTimeInterval(2).timeIntervalSince1970)
    }

    @Test(arguments: [false, true], [SessionPhase.running, .completed])
    func staleCleanupRetiresMatchingControlsWithoutApplyingItsLifecycle(isQuestion: Bool, latestPhase: SessionPhase) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        for kind in ["activity", "completion", "disconnect"] {
            var state = SessionState(sessions: [AgentSession(
                id: "late-request", title: "Codex", tool: .codex, phase: latestPhase,
                summary: "Newer lifecycle", updatedAt: start.addingTimeInterval(12)
            )])
            let id = UUID()
            let request: AgentEvent = isQuestion
                ? .questionAsked(QuestionAsked(sessionID: "late-request", prompt: QuestionPrompt(id: id, title: "Question", options: ["Yes"]), timestamp: start.addingTimeInterval(10)))
                : .permissionRequested(PermissionRequested(sessionID: "late-request", request: PermissionRequest(id: id, title: "Approve", summary: "Tool", affectedPath: "/tmp"), timestamp: start.addingTimeInterval(10)))
            state.apply(request)
            let pending = try #require(state.session(id: "late-request"))
            let cleanup: AgentEvent
            switch kind {
            case "activity": cleanup = .activityUpdated(SessionActivityUpdated(sessionID: pending.id, summary: "Stale cleanup", phase: .running, timestamp: start.addingTimeInterval(11), resolvedRequestID: id))
            case "completion": cleanup = .sessionCompleted(SessionCompleted(sessionID: pending.id, summary: "Stale cleanup", timestamp: start.addingTimeInterval(11), resolvedRequestID: id))
            default: cleanup = .actionableStateResolved(ActionableStateResolved(sessionID: pending.id, summary: "Stale cleanup", timestamp: start.addingTimeInterval(11), resolvedRequestID: id))
            }
            #expect(!state.accepts(cleanup))
            state.apply(cleanup)
            let retired = try #require(state.session(id: pending.id))
            #expect(retired.actionableRequestID == nil)
            #expect(retired.actionableRequestAt == nil)
            #expect(retired.phase == latestPhase)
            #expect(retired.summary == pending.summary)
            #expect(retired.updatedAt == pending.updatedAt)
            #expect(retired.lastActivityAt == pending.lastActivityAt)
            #expect(retired.lastCompletionAt == pending.lastCompletionAt)
            state.apply(.replayed(cleanup))
            #expect(state.session(id: pending.id) == retired)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func resolutionMatchesOnlyItsOwnRequest(isQuestion: Bool, denied: Bool) throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let requestID = UUID()
        let permission = PermissionRequest(id: requestID, title: "Approve", summary: "Tool", affectedPath: "/tmp")
        let question = QuestionPrompt(id: requestID, title: "Choose", options: ["Yes"])
        let pending = AgentSession(
            id: "resolution", title: "Pending", tool: .claudeCode,
            phase: isQuestion ? .waitingForAnswer : .waitingForApproval, summary: "Pending",
            updatedAt: now, permissionRequest: isQuestion ? nil : permission,
            questionPrompt: isQuestion ? question : nil
        )
        let event: AgentEvent = denied
            ? .sessionCompleted(SessionCompleted(
                sessionID: pending.id, summary: "Denied", timestamp: now.addingTimeInterval(1),
                resolvedRequestID: requestID
            ))
            : .activityUpdated(SessionActivityUpdated(
                sessionID: pending.id, summary: "Resolved", phase: .running, timestamp: now.addingTimeInterval(1),
                resolvedRequestID: requestID
            ))
        let decoded = try JSONDecoder().decode(AgentEvent.self, from: JSONEncoder().encode(event))
        #expect(decoded == event)
        var state = SessionState(sessions: [pending])
        state.apply(decoded)
        #expect(state.session(id: pending.id)?.phase == (denied ? .completed : .running))
        #expect(state.session(id: pending.id)?.actionableRequestID == nil)
        let resolved = state
        state.apply(decoded)
        #expect(state == resolved)

        // A different request is protected even when it predates the delivery.
        var different = pending
        if isQuestion { different.questionPrompt?.id = UUID() }
        else { different.permissionRequest?.id = UUID() }
        state = SessionState(sessions: [different])
        #expect(!state.accepts(decoded))
        state.apply(decoded)
        #expect(state.session(id: pending.id) == different)

        let disconnected = AgentEvent.actionableStateResolved(ActionableStateResolved(
            sessionID: pending.id, summary: "Disconnected", timestamp: now.addingTimeInterval(2),
            resolvedRequestID: requestID
        ))
        state.apply(disconnected)
        #expect(state.session(id: pending.id) == different)
        state = SessionState(sessions: [pending])
        state.apply(disconnected)
        #expect(state.session(id: pending.id)?.phase == .running)
        #expect(state.session(id: pending.id)?.actionableRequestID == nil)

        // A delayed resolution cannot overwrite a later turn without a card.
        state.apply(.activityUpdated(SessionActivityUpdated(
            sessionID: pending.id, summary: "New turn", phase: .running, timestamp: now.addingTimeInterval(3)
        )))
        let newer = state
        state.apply(decoded)
        #expect(state == newer)
        #expect(state.session(id: pending.id)?.actionableRequestID == nil)
    }

    @Test
    func completionProgressSurvivesMetadataPersistenceAndReplay() throws {
        let now = Date(timeIntervalSince1970: 10_000)
        let session = AgentSession(id: "turns", title: "Turn A", tool: .hermes,
                                   phase: .completed, summary: "A", updatedAt: now)
        var state = SessionState(sessions: [session])
        var baseline = AgentSession(id: session.id, title: "Turn B", tool: .hermes,
                                    phase: .running, summary: "B", updatedAt: now.addingTimeInterval(1))
        // Display metadata can be newer than the lifecycle it describes.
        baseline.updatedAt = now.addingTimeInterval(50)
        state.apply(.sessionContextRestored(SessionContextRestored(session: baseline)))
        #expect(state.session(id: session.id)?.phase == .completed)
        let completion = SessionCompleted(sessionID: session.id, summary: "B complete", timestamp: now.addingTimeInterval(2))
        #expect(state.isNewCompletion(completion))
        state.apply(.sessionCompleted(completion))
        #expect(!state.isNewCompletion(completion))
        var duplicate = completion
        duplicate.timestamp = now.addingTimeInterval(3)
        #expect(!state.isNewCompletion(duplicate))
        state.apply(.sessionCompleted(duplicate))
        state.apply(.sessionContextRestored(SessionContextRestored(session: baseline)))
        #expect(!state.isNewCompletion(completion))
        let saved = try #require(state.session(id: session.id))
        let decoded = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(saved))
        #expect(decoded.lastActivityAt == saved.lastActivityAt)
        #expect(decoded.lastCompletionAt == saved.lastCompletionAt)
        state = SessionState(sessions: [decoded])
        #expect(!state.isNewCompletion(duplicate))
        state.apply(.activityUpdated(SessionActivityUpdated(
            sessionID: session.id, summary: "Still completed", phase: .completed, timestamp: now.addingTimeInterval(3.5)
        )))
        #expect(!state.isNewCompletion(SessionCompleted(
            sessionID: session.id, summary: "Repeated stop", timestamp: now.addingTimeInterval(3.75)
        )))
        state.apply(.activityUpdated(SessionActivityUpdated(
            sessionID: session.id, summary: "Turn C", phase: .running, timestamp: now.addingTimeInterval(4)
        )))
        let beforeStaleCompletion = state
        #expect(!state.accepts(.sessionCompleted(duplicate)))
        state.apply(.sessionCompleted(duplicate))
        #expect(state == beforeStaleCompletion)
        #expect(state.isNewCompletion(SessionCompleted(
            sessionID: session.id, summary: "C complete", timestamp: now.addingTimeInterval(5)
        )))
    }

    @Test(arguments: [SessionPhase.running, .completed])
    func sessionCodecPreservesAbsentClocks(phase: SessionPhase) throws {
        var session = AgentSession(id: "absent-clocks", title: "Status", tool: .codex,
                                   phase: phase, summary: "Status", updatedAt: .now)
        session.lastActivityAt = nil
        session.lastCompletionAt = nil
        let restored = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(session))
        #expect(restored.lastActivityAt == nil)
        #expect(restored.lastCompletionAt == nil)
    }

    @Test(arguments: [SessionPhase.running, .completed])
    func legacySessionAndResolutionPayloadsStillDecode(phase: SessionPhase) throws {
        let data = Data("""
        {"id":"legacy","title":"Legacy","tool":"hermes","phase":"\(phase.rawValue)","summary":"Done","updatedAt":100}
        """.utf8)
        let session = try JSONDecoder().decode(AgentSession.self, from: data)
        #expect(session.lastActivityAt == (phase == .completed ? nil : session.updatedAt))
        #expect(session.lastCompletionAt == (phase == .completed ? session.updatedAt : nil))
        let resolution = try JSONDecoder().decode(SessionActivityUpdated.self, from: Data("""
        {"sessionID":"legacy","summary":"Working","phase":"running","timestamp":101}
        """.utf8))
        #expect(resolution.resolvedRequestID == nil)
        var state = SessionState(sessions: [session])
        state.apply(.activityUpdated(resolution))
        #expect(state.session(id: session.id)?.phase == .running)
    }

    @Test
    func registryDateStrategyPreservesSubsecondCompletionOrdering() throws {
        let baseline = AgentSession(
            id: "subsecond", title: "Fast turn", tool: .hermes,
            phase: .running, summary: "Working", updatedAt: Date(timeIntervalSince1970: 10_000.25)
        )
        let completion = SessionCompleted(
            sessionID: baseline.id, summary: "Done", timestamp: Date(timeIntervalSince1970: 10_000.75)
        )
        var state = SessionState(sessions: [baseline])
        state.apply(.sessionCompleted(completion))
        let saved = try #require(state.session(id: baseline.id))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let restored = try decoder.decode(AgentSession.self, from: encoder.encode(saved))
        #expect(restored.lastActivityAt == saved.lastActivityAt)
        #expect(restored.lastCompletionAt == saved.lastCompletionAt)
        state = SessionState(sessions: [restored])
        state.apply(.sessionContextRestored(SessionContextRestored(session: baseline)))
        #expect(!state.isNewCompletion(completion))
        var newTurn = baseline
        newTurn.lastActivityAt = Date(timeIntervalSince1970: 10_000.875)
        state.apply(.sessionContextRestored(SessionContextRestored(session: newTurn)))
        #expect(state.isNewCompletion(SessionCompleted(
            sessionID: baseline.id, summary: "Next", timestamp: Date(timeIntervalSince1970: 10_001)
        )))
    }

    @Test
    func contextRestorationRoundTripsRuntimeStateAndPreservesExistingDecisions() throws {
        let now = Date(timeIntervalSince1970: 5_000)
        var baseline = AgentSession(
            id: "restore-state", title: "Baseline", tool: .pi, origin: .live,
            attachmentState: .detached, phase: .waitingForAnswer, summary: "Question",
            updatedAt: now, firstSeenAt: now.addingTimeInterval(-100),
            questionPrompt: QuestionPrompt(title: "Old question", options: ["Yes"])
        )
        baseline.isRemote = true
        baseline.isHookManaged = true
        baseline.isSessionEnded = true
        baseline.isProcessAlive = false
        baseline.processNotSeenCount = 5
        baseline.lastHeartbeatAt = now.addingTimeInterval(-20)
        baseline.heartbeatReconnectStartedAt = now.addingTimeInterval(-10)
        let event = AgentEvent.sessionContextRestored(SessionContextRestored(session: baseline))
        let encoded = try JSONEncoder().encode(event)
        let decoded = try JSONDecoder().decode(AgentEvent.self, from: encoded)
        #expect(decoded == event)
        var absent = SessionState()
        absent.apply(decoded)
        #expect(absent.session(id: baseline.id) == baseline)

        var existing = baseline
        existing.title = "Newer title"
        existing.questionPrompt = nil
        existing.phase = .completed
        existing.updatedAt = now.addingTimeInterval(100)
        existing.processNotSeenCount = 8
        var state = SessionState(sessions: [existing])
        state.apply(decoded)
        state.apply(decoded)
        #expect(state.session(id: existing.id) == existing)

        state.apply(.sessionStarted(SessionStarted(
            sessionID: existing.id, title: "Real start", tool: .pi,
            summary: "New run", timestamp: now.addingTimeInterval(200)
        )))
        #expect(state.session(id: existing.id)?.isSessionEnded == false)
        #expect(state.session(id: existing.id)?.isProcessAlive == true)
        #expect(state.session(id: existing.id)?.phase == .running)
    }
    /// Completed Codex CLI sessions outside Codex.app should age out even while Codex.app is running.
    @Test
    func completedCodexCLISessionEndsEvenWhenCodexAppIsRunning() {
        let startedAt = Date(timeIntervalSince1970: 7_000)
        var state = SessionState()

        state.apply(
            .sessionStarted(
                SessionStarted(
                    sessionID: "codex-vscode-review",
                    title: "Codex · jobfeed",
                    tool: .codex,
                    origin: .live,
                    summary: "Reviewing code",
                    timestamp: startedAt,
                    jumpTarget: JumpTarget(
                        terminalApp: "VS Code",
                        workspaceName: "jobfeed",
                        paneTitle: "Codex 019e9716",
                        workingDirectory: "/Users/example/jobfeed"
                    )
                )
            )
        )
        state.apply(
            .sessionCompleted(
                SessionCompleted(
                    sessionID: "codex-vscode-review",
                    summary: "no issues found",
                    timestamp: startedAt.addingTimeInterval(10)
                )
            )
        )

        _ = state.markProcessLiveness(aliveSessionIDs: [], isCodexAppRunning: true)
        _ = state.markProcessLiveness(aliveSessionIDs: [], isCodexAppRunning: true)

        #expect(state.session(id: "codex-vscode-review")?.isSessionEnded == true)
        #expect(state.liveSessionCount == 0)
    }

    /// Verifies permission and question events update an already-tracked session.
    @Test
    func appliesPermissionAndQuestionEventsToExistingSessions() {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        var state = SessionState()

        state.apply(
            .sessionStarted(
                SessionStarted(
                    sessionID: "session-1",
                    title: "Fix auth bug",
                    tool: .codex,
                    summary: "Booting up",
                    timestamp: startedAt
                )
            )
        )

        state.apply(
            .permissionRequested(
                PermissionRequested(
                    sessionID: "session-1",
                    request: PermissionRequest(
                        title: "Edit file",
                        summary: "Wants to edit middleware",
                        affectedPath: "src/auth/middleware.ts"
                    ),
                    timestamp: startedAt.addingTimeInterval(5)
                )
            )
        )

        #expect(state.attentionCount == 1)
        #expect(state.activeActionableSession?.phase == .waitingForApproval)
        #expect(state.activeActionableSession?.permissionRequest?.affectedPath == "src/auth/middleware.ts")

        state.apply(
            .questionAsked(
                QuestionAsked(
                    sessionID: "session-1",
                    prompt: QuestionPrompt(
                        title: "Which environment?",
                        options: ["Production", "Staging"]
                    ),
                    timestamp: startedAt.addingTimeInterval(10)
                )
            )
        )

        #expect(state.activeActionableSession?.phase == .waitingForAnswer)
        #expect(state.activeActionableSession?.questionPrompt?.options == ["Production", "Staging"])
        #expect(state.activeActionableSession?.permissionRequest == nil)
    }

    /// Contract that the Claude Desktop fix (#510) relies on: a hook-managed
    /// Claude session stays visible for as long as its ID is reported in
    /// `aliveSessionIDs`, and is only evicted after two consecutive polls
    /// where it is absent. ProcessMonitoringCoordinator keeps Claude Desktop
    /// session IDs in that set while Claude.app is running (the desktop
    /// subprocess is TTY-less and invisible to ps/lsof discovery), so they no
    /// longer vanish ~6s after appearing.
    @Test
    func hookManagedClaudeSessionLivenessFollowsReportedAliveSet() {
        var session = AgentSession(
            id: "desktop-1",
            title: "Claude · demo",
            tool: .claudeCode,
            phase: .running,
            summary: "Working",
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        session.isHookManaged = true
        session.isProcessAlive = true
        var state = SessionState(sessions: [session])

        // Reported alive (Claude.app running): stays visible across polls.
        state.markProcessLiveness(aliveSessionIDs: ["desktop-1"])
        state.markProcessLiveness(aliveSessionIDs: ["desktop-1"])
        #expect(state.session(id: "desktop-1")?.isSessionEnded == false)
        #expect(state.session(id: "desktop-1")?.isVisibleInIsland == true)

        // First miss (e.g. Claude.app just quit): debounced, not yet evicted.
        state.markProcessLiveness(aliveSessionIDs: [])
        #expect(state.session(id: "desktop-1")?.isSessionEnded == false)
        #expect(state.session(id: "desktop-1")?.isVisibleInIsland == true)

        // Second consecutive miss: session ends and leaves the island.
        state.markProcessLiveness(aliveSessionIDs: [])
        #expect(state.session(id: "desktop-1")?.isSessionEnded == true)
        #expect(state.session(id: "desktop-1")?.isVisibleInIsland == false)
    }

    /// Regression for the Conductor host support: Conductor runs Claude Code as
    /// a headless, TTY-less subprocess, so ps/lsof discovery never sees it —
    /// exactly the #510 situation. ProcessMonitoringCoordinator therefore keeps
    /// a "Conductor"-tagged session's ID in `aliveSessionIDs` while Conductor is
    /// running; this pins the liveness contract that fallback relies on: the
    /// session stays visible while reported alive and is only evicted after two
    /// consecutive misses (e.g. Conductor quit).
    @Test
    func hookManagedConductorSessionLivenessFollowsReportedAliveSet() {
        var session = AgentSession(
            id: "conductor-1",
            title: "Claude · demo",
            tool: .claudeCode,
            phase: .running,
            summary: "Working",
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        session.isHookManaged = true
        session.isProcessAlive = true
        session.jumpTarget = JumpTarget(
            terminalApp: "Conductor",
            workspaceName: "demo",
            paneTitle: "Claude"
        )
        var state = SessionState(sessions: [session])

        // Reported alive (Conductor running): stays visible across polls.
        state.markProcessLiveness(aliveSessionIDs: ["conductor-1"])
        state.markProcessLiveness(aliveSessionIDs: ["conductor-1"])
        #expect(state.session(id: "conductor-1")?.isSessionEnded == false)
        #expect(state.session(id: "conductor-1")?.isVisibleInIsland == true)

        // First miss (e.g. Conductor just quit): debounced, not yet evicted.
        state.markProcessLiveness(aliveSessionIDs: [])
        #expect(state.session(id: "conductor-1")?.isSessionEnded == false)
        #expect(state.session(id: "conductor-1")?.isVisibleInIsland == true)

        // Second consecutive miss: session ends and leaves the island.
        state.markProcessLiveness(aliveSessionIDs: [])
        #expect(state.session(id: "conductor-1")?.isSessionEnded == true)
        #expect(state.session(id: "conductor-1")?.isVisibleInIsland == false)
    }

    @Test
    func piHeartbeatOwnsLivenessWithoutChangingTurnPresentation() {
        let startedAt = Date(timeIntervalSince1970: 1_000)
        let heartbeatAt = startedAt.addingTimeInterval(15)
        var state = SessionState()
        state.apply(
            .sessionStarted(
                SessionStarted(
                    sessionID: "pi-heartbeat",
                    title: "Pi · demo",
                    tool: .pi,
                    origin: .live,
                    initialPhase: .completed,
                    summary: "Ready",
                    timestamp: startedAt
                )
            )
        )

        state.apply(
            .sessionHeartbeat(
                SessionHeartbeat(
                    sessionID: "pi-heartbeat",
                    timestamp: heartbeatAt
                )
            )
        )
        state.markProcessLiveness(aliveSessionIDs: [])
        state.markProcessLiveness(aliveSessionIDs: [])

        let liveSession = state.session(id: "pi-heartbeat")
        #expect(liveSession?.isSessionEnded == false)
        #expect(liveSession?.phase == .completed)
        #expect(liveSession?.summary == "Ready")
        #expect(liveSession?.updatedAt == startedAt)
        #expect(liveSession?.lastHeartbeatAt == heartbeatAt)

        #expect(state.expireStalePiHeartbeats(before: heartbeatAt).isEmpty)
        #expect(state.expireStalePiHeartbeats(
            before: heartbeatAt.addingTimeInterval(1)
        ) == ["pi-heartbeat"])
        #expect(state.session(id: "pi-heartbeat")?.isVisibleInIsland == false)

        let removedExpiredSession = state.removeInvisibleSessions()
        #expect(removedExpiredSession)
        let recoveryAt = heartbeatAt.addingTimeInterval(2)
        state.apply(
            .sessionHeartbeat(
                SessionHeartbeat(
                    sessionID: "pi-heartbeat",
                    timestamp: recoveryAt,
                    recoverySession: SessionStarted(
                        sessionID: "pi-heartbeat",
                        title: "Pi · demo",
                        tool: .pi,
                        origin: .live,
                        initialPhase: .completed,
                        summary: "Ready",
                        timestamp: recoveryAt
                    )
                )
            )
        )
        #expect(state.session(id: "pi-heartbeat")?.isVisibleInIsland == true)
        #expect(state.session(id: "pi-heartbeat")?.lastHeartbeatAt == recoveryAt)
    }

    @Test
    func explicitPiSessionEndRejectsLateHeartbeat() {
        let startedAt = Date(timeIntervalSince1970: 2_000)
        var state = SessionState()
        state.apply(
            .sessionStarted(
                SessionStarted(
                    sessionID: "pi-ended",
                    title: "Pi · demo",
                    tool: .pi,
                    origin: .live,
                    summary: "Running",
                    timestamp: startedAt
                )
            )
        )
        state.apply(
            .sessionCompleted(
                SessionCompleted(
                    sessionID: "pi-ended",
                    summary: "Pi session ended.",
                    timestamp: startedAt.addingTimeInterval(1),
                    isSessionEnd: true
                )
            )
        )
        state.apply(
            .sessionHeartbeat(
                SessionHeartbeat(
                    sessionID: "pi-ended",
                    timestamp: startedAt.addingTimeInterval(2)
                )
            )
        )

        #expect(state.session(id: "pi-ended")?.isSessionEnded == true)
        #expect(state.session(id: "pi-ended")?.isVisibleInIsland == false)
        #expect(state.session(id: "pi-ended")?.lastHeartbeatAt == startedAt)
    }

    @Test(arguments: [AgentTool.pi, .ohMyPi])
    func restoredPiSessionUsesReconnectGraceUntilHeartbeat(tool: AgentTool) {
        let restoredAt = Date(timeIntervalSince1970: 50_000)
        let updatedAt = restoredAt.addingTimeInterval(-3_600)
        let firstSeenAt = restoredAt.addingTimeInterval(-7_200)
        let record = PiTrackedSessionRecord(
            session: AgentSession(
                id: "\(tool.rawValue)-restored",
                title: tool.displayName,
                tool: tool,
                origin: .live,
                attachmentState: .attached,
                phase: .running,
                summary: "Still working",
                updatedAt: updatedAt,
                firstSeenAt: firstSeenAt
            )
        )
        let restored = record.restorableSession(at: restoredAt)
        #expect(restored.isHookManaged)
        #expect(restored.isProcessAlive == false)
        #expect(restored.lastHeartbeatAt == nil)
        #expect(restored.heartbeatReconnectStartedAt == restoredAt)
        #expect(restored.attachmentState == .stale)
        #expect(restored.phase == .running)
        #expect(restored.firstSeenAt == firstSeenAt)

        var state = SessionState(sessions: [restored])

        // Within the reconnect window, stale updatedAt must not expire the session.
        // Production passes `now - 45s` as the deadline; at restoredAt + 45s that is
        // still equal to the reconnect anchor and therefore not expired.
        #expect(state.expireStalePiHeartbeats(before: restoredAt).isEmpty)
        #expect(state.session(id: restored.id)?.isVisibleInIsland == true)
        #expect(state.session(id: restored.id)?.phase == .running)
        #expect(state.session(id: restored.id)?.summary == "Still working")

        let heartbeatAt = restoredAt.addingTimeInterval(12)
        state.apply(
            .sessionHeartbeat(
                SessionHeartbeat(
                    sessionID: restored.id,
                    timestamp: heartbeatAt
                )
            )
        )

        let live = state.session(id: restored.id)
        #expect(live?.lastHeartbeatAt == heartbeatAt)
        #expect(live?.heartbeatReconnectStartedAt == nil)
        #expect(live?.isHookManaged == true)
        #expect(live?.isProcessAlive == true)
        #expect(live?.phase == .running)
        #expect(live?.summary == "Still working")
        #expect(live?.updatedAt == updatedAt)

        #expect(state.expireStalePiHeartbeats(before: heartbeatAt).isEmpty)
        #expect(state.expireStalePiHeartbeats(
            before: heartbeatAt.addingTimeInterval(1)
        ) == [restored.id])
    }

    @Test
    func restoredPiSessionExpiresAfterReconnectGraceWithoutHeartbeat() {
        let restoredAt = Date(timeIntervalSince1970: 60_000)
        let restored = PiTrackedSessionRecord(
            session: AgentSession(
                id: "pi-stale-restore",
                title: "Pi",
                tool: .pi,
                origin: .live,
                phase: .running,
                summary: "Orphaned",
                updatedAt: restoredAt.addingTimeInterval(-120)
            )
        ).restorableSession(at: restoredAt)

        var state = SessionState(sessions: [restored])
        #expect(state.expireStalePiHeartbeats(before: restoredAt).isEmpty)

        #expect(state.expireStalePiHeartbeats(
            before: restoredAt.addingTimeInterval(1)
        ) == ["pi-stale-restore"])

        let ended = state.session(id: "pi-stale-restore")
        #expect(ended?.isSessionEnded == true)
        #expect(ended?.isProcessAlive == false)
        #expect(ended?.phase == .completed)
        #expect(ended?.heartbeatReconnectStartedAt == nil)
        #expect(ended?.isVisibleInIsland == false)
    }

    @Test
    func markSingleSessionAliveClearsPiReconnectGrace() {
        let restoredAt = Date(timeIntervalSince1970: 70_000)
        let hookAt = restoredAt.addingTimeInterval(5)
        let restored = PiTrackedSessionRecord(
            session: AgentSession(
                id: "omp-hook-alive",
                title: "OMP",
                tool: .ohMyPi,
                origin: .live,
                phase: .completed,
                summary: "Ready",
                updatedAt: restoredAt.addingTimeInterval(-30)
            )
        ).restorableSession(at: restoredAt)

        var state = SessionState(sessions: [restored])
        state.markSingleSessionAlive(sessionID: "omp-hook-alive", at: hookAt)

        let live = state.session(id: "omp-hook-alive")
        #expect(live?.lastHeartbeatAt == hookAt)
        #expect(live?.heartbeatReconnectStartedAt == nil)
        #expect(live?.isHookManaged == true)
        #expect(live?.isProcessAlive == true)
        #expect(live?.phase == .completed)
    }



    @Test
    func resolvesUserActionsAndKeepsSessionsSortedByRecency() {
        let startedAt = Date(timeIntervalSince1970: 2_000)
        var state = SessionState(
            sessions: [
                AgentSession(
                    id: "older",
                    title: "Older session",
                    tool: .claudeCode,
                    phase: .running,
                    summary: "Working",
                    updatedAt: startedAt
                ),
                AgentSession(
                    id: "newer",
                    title: "Newer session",
                    tool: .codex,
                    phase: .waitingForApproval,
                    summary: "Needs approval",
                    updatedAt: startedAt.addingTimeInterval(5),
                    permissionRequest: PermissionRequest(
                        title: "Edit users.ts",
                        summary: "Needs access",
                        affectedPath: "src/routes/users.ts"
                    )
                ),
            ]
        )

        state.resolvePermission(
            sessionID: "newer",
            resolution: .allowOnce(),
            at: startedAt.addingTimeInterval(20)
        )

        #expect(state.sessions.first?.id == "newer")
        #expect(state.sessions.first?.phase == .running)
        #expect(state.sessions.first?.permissionRequest == nil)

        state.answerQuestion(
            sessionID: "older",
            response: QuestionPromptResponse(answer: "Production"),
            at: startedAt.addingTimeInterval(25)
        )

        #expect(state.sessions.first?.id == "older")
        #expect(state.sessions.first?.summary == "Answered: Production")
    }

    @Test
    func keepsQuestionStateWhileIncidentalRunningUpdatesArrive() {
        let startedAt = Date(timeIntervalSince1970: 2_500)
        var state = SessionState(
            sessions: [
                AgentSession(
                    id: "claude-question",
                    title: "Claude · repo",
                    tool: .claudeCode,
                    attachmentState: .attached,
                    phase: .waitingForAnswer,
                    summary: "Which environment?",
                    updatedAt: startedAt,
                    questionPrompt: QuestionPrompt(
                        title: "Which environment?",
                        questions: [
                            QuestionPromptItem(
                                question: "Which environment?",
                                header: "Env",
                                options: [
                                    QuestionOption(label: "Production"),
                                    QuestionOption(label: "Staging"),
                                ]
                            )
                        ]
                    )
                )
            ]
        )

        state.apply(
            .activityUpdated(
                SessionActivityUpdated(
                    sessionID: "claude-question",
                    summary: "Claude is still waiting for your answer.",
                    phase: .running,
                    timestamp: startedAt.addingTimeInterval(5)
                )
            )
        )

        #expect(state.session(id: "claude-question")?.phase == .waitingForAnswer)
        #expect(state.session(id: "claude-question")?.summary == "Which environment?")
        #expect(state.session(id: "claude-question")?.questionPrompt?.title == "Which environment?")
    }

    @Test
    func actionableStateResolvedClearsWaitingForApproval() {
        let startedAt = Date(timeIntervalSince1970: 5_000)
        var state = SessionState(
            sessions: [
                AgentSession(
                    id: "claude-approval",
                    title: "Claude · repo",
                    tool: .claudeCode,
                    attachmentState: .attached,
                    phase: .waitingForApproval,
                    summary: "Wants to edit file",
                    updatedAt: startedAt,
                    permissionRequest: PermissionRequest(
                        title: "Edit file",
                        summary: "Wants to edit file",
                        affectedPath: "src/main.ts"
                    )
                )
            ]
        )

        state.apply(
            .actionableStateResolved(
                ActionableStateResolved(
                    sessionID: "claude-approval",
                    summary: "Approval was handled outside Open Island.",
                    timestamp: startedAt.addingTimeInterval(10)
                )
            )
        )

        #expect(state.session(id: "claude-approval")?.phase == .running)
        #expect(state.session(id: "claude-approval")?.permissionRequest == nil)
        #expect(state.session(id: "claude-approval")?.summary == "Approval was handled outside Open Island.")
    }

    @Test
    func actionableStateResolvedClearsWaitingForAnswer() {
        let startedAt = Date(timeIntervalSince1970: 5_500)
        var state = SessionState(
            sessions: [
                AgentSession(
                    id: "claude-question",
                    title: "Claude · repo",
                    tool: .claudeCode,
                    attachmentState: .attached,
                    phase: .waitingForAnswer,
                    summary: "Which environment?",
                    updatedAt: startedAt,
                    questionPrompt: QuestionPrompt(
                        title: "Which environment?",
                        options: ["Production", "Staging"]
                    )
                )
            ]
        )

        state.apply(
            .actionableStateResolved(
                ActionableStateResolved(
                    sessionID: "claude-question",
                    summary: "Approval was handled outside Open Island.",
                    timestamp: startedAt.addingTimeInterval(10)
                )
            )
        )

        #expect(state.session(id: "claude-question")?.phase == .running)
        #expect(state.session(id: "claude-question")?.questionPrompt == nil)
    }

    @Test
    func actionableStateResolvedIsNoOpWhenAlreadyRunning() {
        let startedAt = Date(timeIntervalSince1970: 6_000)
        var state = SessionState(
            sessions: [
                AgentSession(
                    id: "claude-running",
                    title: "Claude · repo",
                    tool: .claudeCode,
                    phase: .running,
                    summary: "Working on it",
                    updatedAt: startedAt
                )
            ]
        )

        state.apply(
            .actionableStateResolved(
                ActionableStateResolved(
                    sessionID: "claude-running",
                    summary: "Should not change anything.",
                    timestamp: startedAt.addingTimeInterval(10)
                )
            )
        )

        #expect(state.session(id: "claude-running")?.phase == .running)
        #expect(state.session(id: "claude-running")?.summary == "Working on it")
    }

    @Test
    func preservesLiveSessionOriginFromStartEvent() {
        var state = SessionState()

        state.apply(
            .sessionStarted(
                SessionStarted(
                    sessionID: "live-session-1",
                    title: "Live session",
                    tool: .codex,
                    origin: .live,
                    summary: "Live data",
                    timestamp: .now
                )
            )
        )

        #expect(state.session(id: "live-session-1")?.origin == .live)
        #expect(state.session(id: "live-session-1")?.isDemoSession == false)
        #expect(state.session(id: "live-session-1")?.attachmentState == .attached)
    }

    @Test
    func reconcileAttachmentStatesUpdatesExistingSessionsOnly() {
        let startedAt = Date(timeIntervalSince1970: 4_000)
        var state = SessionState(
            sessions: [
                AgentSession(
                    id: "attached-session",
                    title: "Attached session",
                    tool: .codex,
                    attachmentState: .stale,
                    phase: .completed,
                    summary: "Turn completed",
                    updatedAt: startedAt
                ),
                AgentSession(
                    id: "untouched-session",
                    title: "Untouched session",
                    tool: .codex,
                    attachmentState: .attached,
                    phase: .running,
                    summary: "Still running",
                    updatedAt: startedAt.addingTimeInterval(5)
                ),
            ]
        )

        let changed = state.reconcileAttachmentStates([
            "attached-session": .attached,
            "missing-session": .detached,
        ])

        #expect(changed)
        #expect(state.session(id: "attached-session")?.attachmentState == .attached)
        #expect(state.session(id: "attached-session")?.summary == "Turn completed")
        #expect(state.session(id: "untouched-session")?.attachmentState == .attached)
    }

    @Test
    func liveCountsOnlyIncludeVisibleSessions() {
        var liveRunning = AgentSession(
            id: "live-running",
            title: "Live running",
            tool: .codex,
            attachmentState: .attached,
            phase: .running,
            summary: "Working",
            updatedAt: .now
        )
        liveRunning.isProcessAlive = true

        var liveAttention = AgentSession(
            id: "live-attention",
            title: "Live attention",
            tool: .codex,
            attachmentState: .attached,
            phase: .waitingForApproval,
            summary: "Needs approval",
            updatedAt: .now
        )
        liveAttention.isProcessAlive = true

        let state = SessionState(
            sessions: [
                liveRunning,
                liveAttention,
                AgentSession(
                    id: "detached-running",
                    title: "Detached running",
                    tool: .codex,
                    attachmentState: .detached,
                    phase: .running,
                    summary: "Old run",
                    updatedAt: .now
                ),
            ]
        )

        #expect(state.liveSessionCount == 2)
        #expect(state.liveRunningCount == 1)
        #expect(state.liveAttentionCount == 1)
        #expect(state.runningCount == 2)
    }

    @Test
    func bridgeEnvelopeRoundTripsThroughLineCodec() throws {
        let envelope = BridgeEnvelope.event(
            .permissionRequested(
                PermissionRequested(
                    sessionID: "session-42",
                    request: PermissionRequest(
                        title: "Edit middleware",
                        summary: "Needs to edit auth middleware.",
                        affectedPath: "src/auth/middleware.ts"
                    ),
                    timestamp: Date(timeIntervalSince1970: 3_000)
                )
            )
        )

        var buffer = try BridgeCodec.encodeLine(envelope)
        var scanCursor = 0
        let decoded = try BridgeCodec.decodeLines(from: &buffer, scanCursor: &scanCursor)

        #expect(decoded == [envelope])
        #expect(buffer.isEmpty)
        #expect(scanCursor == 0)
    }

    @Test
    func bridgeQuestionCommandEmitsQuestionEventForExistingSession() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        let startPayload = CodexHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .sessionStart,
            model: "gpt-5-codex",
            permissionMode: .default,
            sessionID: "codex-session-question",
            transcriptPath: nil
        )
        _ = try BridgeCommandClient(socketURL: socketURL).send(.processCodexHook(startPayload))

        let prompt = QuestionPrompt(
            title: "Which environment?",
            options: ["Production", "Staging", "Local"]
        )
        _ = try BridgeCommandClient(socketURL: socketURL).send(
            .requestQuestion(sessionID: "codex-session-question", prompt: prompt)
        )

        var iterator = stream.makeAsyncIterator()
        let startedEvent = try await nextEvent(from: &iterator)
        let questionEvent = try await nextEvent(from: &iterator)

        #expect(startedEvent.isSessionStarted)
        #expect(questionEvent.questionPrompt?.title == "Which environment?")
        #expect(questionEvent.questionPrompt?.options == ["Production", "Staging", "Local"])
    }

    @Test
    func openCodeQuestionAskedCarriesStructuredOptionsUntilAnswered() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        let payload = OpenCodeHookPayload(
            hookEventName: .questionAsked,
            sessionID: "opencode-question-1",
            cwd: "/tmp/worktree",
            questionID: "question-1",
            questionText: "Which notification treatment should this session use?",
            questions: [
                OpenCodeQuestionPayload(
                    question: "Which notification treatment should this session use?",
                    header: "Notification",
                    options: [
                        OpenCodeQuestionOptionPayload(
                            label: "Inline choices",
                            description: "Answer directly in the island"
                        ),
                        OpenCodeQuestionOptionPayload(
                            label: "Jump back",
                            description: "Return to the terminal first"
                        ),
                    ]
                ),
            ]
        )

        async let responseTask = sendOnGCDThread(.processOpenCodeHook(payload), socketURL: socketURL)

        var iterator = stream.makeAsyncIterator()
        let startedEvent = try await nextEvent(from: &iterator)
        let questionEvent = try await nextEvent(from: &iterator)

        #expect(startedEvent.isSessionStarted)
        #expect(questionEvent.questionPrompt?.questions.first?.question == "Which notification treatment should this session use?")
        #expect(questionEvent.questionPrompt?.questions.first?.options.map(\.label) == ["Inline choices", "Jump back"])
        #expect(questionEvent.questionPrompt?.questions.first?.options.first?.description == "Answer directly in the island")
        var receiver = SessionState()
        receiver.apply(startedEvent)
        receiver.apply(questionEvent)

        try await observer.send(
            .answerQuestion(
                sessionID: "opencode-question-1",
                response: QuestionPromptResponse(answer: "Inline choices"),
                requestID: questionEvent.questionPrompt?.id
            )
        )

        let activityEvent = try await nextEvent(from: &iterator)
        let response = try await responseTask

        #expect(activityEvent.activityUpdate?.summary == "Answered: Inline choices")
        #expect(activityEvent.activityUpdate?.resolvedRequestID == questionEvent.questionPrompt?.id)
        receiver.apply(activityEvent)
        #expect(receiver.session(id: payload.sessionID)?.phase == .running)
        #expect(receiver.session(id: payload.sessionID)?.questionPrompt == nil)
        #expect(response == .openCodeHookDirective(.answer(text: "Inline choices")))
    }

    @Test
    func openCodeDesktopEventReplacesUnknownHostWithoutLosingWorkspace() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        let sessionID = "opencode-desktop-existing"
        _ = try BridgeCommandClient(socketURL: socketURL).send(
            .processOpenCodeHook(
                OpenCodeHookPayload(
                    hookEventName: .sessionStart,
                    sessionID: sessionID,
                    cwd: "/tmp/worktree",
                    terminalApp: "Unknown",
                    terminalSessionID: "stale-terminal-id"
                )
            )
        )
        _ = try BridgeCommandClient(socketURL: socketURL).send(
            .processOpenCodeHook(
                OpenCodeHookPayload(
                    hookEventName: .sessionStart,
                    sessionID: sessionID,
                    cwd: ".",
                    terminalApp: "OpenCode.app"
                )
            )
        )

        var iterator = stream.makeAsyncIterator()
        _ = try await nextEvent(from: &iterator)
        let jumpEvent = try await nextEvent(from: &iterator)
        let activityEvent = try await nextEvent(from: &iterator)

        #expect(jumpEvent.jumpTargetUpdate?.jumpTarget.terminalApp == "OpenCode.app")
        #expect(jumpEvent.jumpTargetUpdate?.jumpTarget.workingDirectory == "/tmp/worktree")
        #expect(jumpEvent.jumpTargetUpdate?.jumpTarget.workspaceName == "worktree")
        #expect(jumpEvent.jumpTargetUpdate?.jumpTarget.terminalSessionID == nil)
        #expect(activityEvent.activityUpdate?.phase == .running)
        #expect(!activityEvent.isSessionStarted)
    }

    @Test
    func newOpenCodeDesktopSessionDropsInheritedTerminalLocators() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        _ = try BridgeCommandClient(socketURL: socketURL).send(
            .processOpenCodeHook(
                OpenCodeHookPayload(
                    hookEventName: .sessionStart,
                    sessionID: "opencode-desktop-new",
                    cwd: "/tmp/worktree",
                    terminalApp: "OpenCode.app",
                    terminalSessionID: "inherited-session",
                    terminalTTY: "/dev/ttys001"
                )
            )
        )

        var iterator = stream.makeAsyncIterator()
        let startEvent = try await nextEvent(from: &iterator)
        #expect(startEvent.startedSession?.jumpTarget?.terminalApp == "OpenCode.app")
        #expect(startEvent.startedSession?.jumpTarget?.terminalSessionID == nil)
        #expect(startEvent.startedSession?.jumpTarget?.terminalTTY == nil)
    }

    @Test
    func codexPreToolUseWaitsForApprovalAndReturnsDenyDirective() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        let payload = CodexHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .preToolUse,
            model: "gpt-5-codex",
            permissionMode: .default,
            sessionID: "codex-session-1",
            transcriptPath: nil,
            turnID: "turn-1",
            toolName: "Bash",
            toolUseID: "tool-use-1",
            toolInput: CodexHookToolInput(command: "rm -rf build")
        )

        async let responseTask = sendOnGCDThread(.processCodexHook(payload), socketURL: socketURL)

        var iterator = stream.makeAsyncIterator()
        let startedEvent = try await nextEvent(from: &iterator)
        let permissionEvent = try await nextEvent(from: &iterator)

        #expect(startedEvent.isSessionStarted)
        #expect(permissionEvent.isPermissionRequested)

        guard case let .permissionRequested(permission) = permissionEvent else { return }
        try await observer.send(
            .resolvePermission(
                sessionID: "codex-session-1",
                resolution: .deny(message: "Use the project cleanup script instead."),
                requestID: permission.request.id
            )
        )

        let response = try await responseTask
        #expect(response == .codexHookDirective(.deny(reason: "Use the project cleanup script instead.")))
    }

    @Test
    func codexPermissionRequestReturnsAllowDirectiveAfterApproval() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        let payload = CodexHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .permissionRequest,
            model: "gpt-5-codex",
            permissionMode: .default,
            sessionID: "codex-permission-allow",
            transcriptPath: nil,
            turnID: "turn-1",
            toolName: "apply_patch",
            toolUseID: "tool-use-1",
            toolInput: CodexHookToolInput(description: "Apply a focused patch to Sources/App.swift")
        )

        async let responseTask = sendOnGCDThread(.processCodexHook(payload), socketURL: socketURL)

        var iterator = stream.makeAsyncIterator()
        let startedEvent = try await nextEvent(from: &iterator)
        let permissionEvent = try await nextEvent(from: &iterator)

        #expect(startedEvent.isSessionStarted)
        guard case let .permissionRequested(permission) = permissionEvent else {
            Issue.record("Expected Codex permission request")
            return
        }
        #expect(permission.request.title == "Apply code patch")
        #expect(permission.request.summary == "Apply a focused patch to Sources/App.swift")
        #expect(permission.request.toolName == "apply_patch")
        #expect(permission.request.toolUseID == "tool-use-1")

        try await observer.send(.resolvePermission(sessionID: "codex-permission-allow", resolution: .allowOnce(), requestID: permission.request.id))

        let activityEvent = try await nextEvent(from: &iterator)
        let response = try await responseTask

        #expect(activityEvent.activityUpdate?.summary == "Permission approved. Codex continued the tool.")
        #expect(response == .codexHookDirective(.permissionRequest(.allow)))
    }

    @Test
    func codexPermissionRequestReturnsDenyDirectiveAfterRejection() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        let payload = CodexHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .permissionRequest,
            model: "gpt-5-codex",
            permissionMode: .default,
            sessionID: "codex-permission-deny",
            transcriptPath: nil,
            turnID: "turn-1",
            toolName: "Bash",
            toolUseID: "tool-use-2",
            toolInput: CodexHookToolInput(
                command: "rm -rf build",
                description: "Run a cleanup command"
            )
        )

        async let responseTask = sendOnGCDThread(.processCodexHook(payload), socketURL: socketURL)

        var iterator = stream.makeAsyncIterator()
        _ = try await nextEvent(from: &iterator)
        let permissionEvent = try await nextEvent(from: &iterator)

        guard case let .permissionRequested(permission) = permissionEvent else {
            Issue.record("Expected Codex permission request")
            return
        }
        #expect(permission.request.title == "Run Bash command")
        #expect(permission.request.summary == "Run a cleanup command")
        #expect(permission.request.affectedPath == "rm -rf build")

        try await observer.send(
            .resolvePermission(
                sessionID: "codex-permission-deny",
                resolution: .deny(message: "Use the project cleanup script instead."),
                requestID: permission.request.id
            )
        )

        let completedEvent = try await nextEvent(from: &iterator)
        let response = try await responseTask

        guard case let .sessionCompleted(completed) = completedEvent else {
            Issue.record("Expected Codex completion after denial")
            return
        }
        #expect(completed.summary == "Use the project cleanup script instead.")
        #expect(
            response == .codexHookDirective(
                .permissionRequest(.deny(message: "Use the project cleanup script instead."))
            )
        )
    }

    @Test
    func codexPreToolUseStillRequiresResolutionWhenHookArrivesInDontAskMode() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        let payload = CodexHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .preToolUse,
            model: "gpt-5-codex",
            permissionMode: .dontAsk,
            sessionID: "codex-session-no-ask",
            terminalApp: "Ghostty",
            terminalSessionID: "ghostty-session-1",
            transcriptPath: nil,
            turnID: "turn-1",
            toolName: "Bash",
            toolUseID: "tool-use-1",
            toolInput: CodexHookToolInput(command: "ls")
        )

        async let responseTask = sendOnGCDThread(.processCodexHook(payload), socketURL: socketURL)

        var iterator = stream.makeAsyncIterator()
        let startedEvent = try await nextEvent(from: &iterator)
        let permissionEvent = try await nextEvent(from: &iterator)

        #expect(startedEvent.isSessionStarted)
        #expect(permissionEvent.isPermissionRequested)

        guard case let .permissionRequested(permission) = permissionEvent else { return }
        try await observer.send(.resolvePermission(sessionID: "codex-session-no-ask", resolution: .allowOnce(), requestID: permission.request.id))

        let activityEvent = try await nextEvent(from: &iterator)
        let response = try await responseTask

        #expect(activityEvent.activityUpdate?.summary == "Permission approved. Codex continued the command.")
        #expect(response == .acknowledged)
    }

    @Test
    func codexHookUpdatesJumpTargetWhenLaterHooksLearnMoreAboutTheTerminal() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        let startedPayload = CodexHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .sessionStart,
            model: "gpt-5-codex",
            permissionMode: .default,
            sessionID: "codex-session-jump",
            terminalApp: "Terminal",
            transcriptPath: nil
        )
        _ = try BridgeCommandClient(socketURL: socketURL).send(.processCodexHook(startedPayload))

        let updatedPayload = CodexHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .userPromptSubmit,
            model: "gpt-5-codex",
            permissionMode: .default,
            sessionID: "codex-session-jump",
            terminalApp: "Ghostty",
            terminalSessionID: "ghostty-terminal-42",
            terminalTitle: "codex ~/tmp/worktree",
            transcriptPath: nil,
            prompt: "inspect the auth flow"
        )
        _ = try BridgeCommandClient(socketURL: socketURL).send(.processCodexHook(updatedPayload))

        var iterator = stream.makeAsyncIterator()
        let startedEvent = try await nextEvent(from: &iterator)
        let jumpTargetEvent = try await nextEvent(from: &iterator)
        let metadataEvent = try await nextEvent(from: &iterator)
        let activityEvent = try await nextEvent(from: &iterator)

        #expect(startedEvent.isSessionStarted)
        #expect(jumpTargetEvent.jumpTargetUpdate?.jumpTarget.terminalApp == "Ghostty")
        #expect(jumpTargetEvent.jumpTargetUpdate?.jumpTarget.terminalSessionID == "ghostty-terminal-42")
        #expect(metadataEvent.trackedMetadataUpdate?.codexMetadata.lastUserPrompt == "inspect the auth flow")
        #expect(activityEvent.activityUpdate?.summary == "Prompt: inspect the auth flow")
    }

    @Test
    func cursorHookPreservesToolMetadataAcrossNonStopEvents() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        _ = try BridgeCommandClient(socketURL: socketURL).send(.processCursorHook(CursorHookPayload(
            hookEventName: .beforeReadFile,
            conversationId: "cursor-preserve-metadata",
            generationId: "gen-read-1",
            workspaceRoots: ["/tmp/cursor-preserve-metadata"],
            toolName: "ReadFile",
            toolInput: "{\"path\":\"README.md\"}",
            filePath: "/tmp/cursor-preserve-metadata/README.md",
            model: "gpt-5-codex",
            transcriptPath: "/tmp/cursor-preserve-metadata/transcript.jsonl"
        )))

        _ = try BridgeCommandClient(socketURL: socketURL).send(.processCursorHook(CursorHookPayload(
            hookEventName: .beforeSubmitPrompt,
            conversationId: "cursor-preserve-metadata",
            generationId: "gen-prompt-2",
            workspaceRoots: ["/tmp/cursor-preserve-metadata"],
            prompt: "Please continue with test coverage."
        )))

        var iterator = stream.makeAsyncIterator()
        let e1 = try await nextEvent(from: &iterator)
        let e2 = try await nextEvent(from: &iterator)
        let e3 = try await nextEvent(from: &iterator)
        let e4 = try await nextEvent(from: &iterator)

        #expect(e1.isSessionStarted)
        #expect(e2.activityUpdate != nil)
        let metadata = e3.cursorMetadataUpdate
        #expect(metadata?.cursorMetadata.initialUserPrompt == "Please continue with test coverage.")
        #expect(metadata?.cursorMetadata.currentTool == "ReadFile")
        #expect(metadata?.cursorMetadata.model == "gpt-5-codex")
        #expect(metadata?.cursorMetadata.transcriptPath == "/tmp/cursor-preserve-metadata/transcript.jsonl")
        #expect(e4.activityUpdate != nil)
    }

    @Test
    func cursorStopClearsCurrentToolMetadata() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        _ = try BridgeCommandClient(socketURL: socketURL).send(.processCursorHook(CursorHookPayload(
            hookEventName: .beforeSubmitPrompt,
            conversationId: "cursor-stop-clear",
            generationId: "gen-shell-1",
            workspaceRoots: ["/tmp/cursor-stop-clear"],
            prompt: "Run lint and summarize warnings.",
            command: "swift test",
            toolName: "Bash",
            toolInput: "swift test",
            model: "gpt-5-codex",
            transcriptPath: "/tmp/cursor-stop-clear/transcript.jsonl"
        )))

        _ = try BridgeCommandClient(socketURL: socketURL).send(.processCursorHook(CursorHookPayload(
            hookEventName: .stop,
            conversationId: "cursor-stop-clear",
            generationId: "gen-stop-2",
            workspaceRoots: ["/tmp/cursor-stop-clear"],
            status: "completed"
        )))

        var iterator = stream.makeAsyncIterator()
        let e1 = try await nextEvent(from: &iterator)
        let e2 = try await nextEvent(from: &iterator)
        let e3 = try await nextEvent(from: &iterator)
        let e4 = try await nextEvent(from: &iterator)

        #expect(e1.isSessionStarted)
        #expect(e2.activityUpdate != nil)
        let metadata = e3.cursorMetadataUpdate
        #expect(metadata?.cursorMetadata.currentTool == nil)
        #expect(metadata?.cursorMetadata.currentToolInputPreview == nil)
        #expect(metadata?.cursorMetadata.currentCommandPreview == nil)
        #expect(metadata?.cursorMetadata.lastUserPrompt == "Run lint and summarize warnings.")
        #expect(metadata?.cursorMetadata.model == "gpt-5-codex")
        #expect(e4.sessionCompleted?.sessionID == "cursor-stop-clear")
        #expect(e4.sessionCompleted?.summary == "Cursor completed the turn.")
    }

    @Test
    func codexHookInstallerMergesManagedGroupsWithoutDroppingUnrelatedHooks() throws {
        let existing = """
        {
          "hooks": {
            "Stop": [
              {
                "hooks": [
                  {
                    "type": "command",
                    "command": "/usr/bin/true",
                    "statusMessage": "Other hook"
                  }
                ]
              }
            ]
          }
        }
        """.data(using: .utf8)

        let mutation = try CodexHookInstaller.installHooksJSON(
            existingData: existing,
            hookCommand: "'/tmp/OpenIslandHooks'"
        )

        #expect(mutation.changed)
        let root = try jsonObject(from: mutation.contents)
        let hooks = root["hooks"] as? [String: Any]
        let stopGroups = hooks?["Stop"] as? [[String: Any]]
        let stopCommands = stopGroups?
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["command"] as? String } ?? []
        let managedStopHook = stopGroups?
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .first(where: { $0["command"] as? String == "'/tmp/OpenIslandHooks'" })

        #expect(stopCommands.contains("/usr/bin/true"))
        #expect(stopCommands.contains("'/tmp/OpenIslandHooks'"))
        #expect(managedStopHook?["statusMessage"] == nil)

        let sessionStartGroups = hooks?["SessionStart"] as? [[String: Any]]
        let permissionGroups = hooks?["PermissionRequest"] as? [[String: Any]]
        let managedPermissionHook = permissionGroups?
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .first(where: { $0["command"] as? String == "'/tmp/OpenIslandHooks'" })
        #expect(sessionStartGroups?.contains(where: { $0["matcher"] as? String == "startup|resume" }) == true)
        #expect(managedPermissionHook?["timeout"] as? Int == CodexHookInstaller.managedInteractiveTimeout)
        #expect(hooks?["PreToolUse"] == nil)
        #expect(hooks?["PostToolUse"] == nil)
    }

    @Test
    func codexHookInstallerInstallReplacesLegacyOpenIslandCommands() throws {
        let existing = """
        {
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "Bash",
                "hooks": [
                  {
                    "type": "command",
                    "command": "'/Users/test/.open-island/bin/open-island-bridge' --source codex"
                  },
                  {
                    "type": "command",
                    "command": "/usr/bin/printf"
                  }
                ]
              }
            ],
            "Stop": [
              {
                "hooks": [
                  {
                    "type": "command",
                    "command": "'/Users/test/.open-island/bin/open-island-bridge' --source codex"
                  },
                  {
                    "type": "command",
                    "command": "'/tmp/old-debug/OpenIslandHooks'"
                  },
                  {
                    "type": "command",
                    "command": "/usr/bin/true"
                  }
                ]
              }
            ]
          }
        }
        """.data(using: .utf8)

        let mutation = try CodexHookInstaller.installHooksJSON(
            existingData: existing,
            hookCommand: "'/tmp/new-release/OpenIslandHooks'"
        )

        #expect(mutation.changed)

        let root = try jsonObject(from: mutation.contents)
        let hooks = root["hooks"] as? [String: Any]
        let preToolGroups = hooks?["PreToolUse"] as? [[String: Any]]
        let preToolCommands = preToolGroups?
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["command"] as? String } ?? []
        let stopGroups = hooks?["Stop"] as? [[String: Any]]
        let stopCommands = stopGroups?
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["command"] as? String } ?? []
        let permissionGroups = hooks?["PermissionRequest"] as? [[String: Any]]
        let permissionCommands = permissionGroups?
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["command"] as? String } ?? []

        #expect(preToolCommands == ["/usr/bin/printf"])
        #expect(permissionCommands == ["'/tmp/new-release/OpenIslandHooks'"])
        #expect(hooks?["PostToolUse"] == nil)
        #expect(stopCommands.contains("/usr/bin/true"))
        #expect(stopCommands.contains("'/tmp/new-release/OpenIslandHooks'"))
        #expect(!stopCommands.contains("'/Users/test/.open-island/bin/open-island-bridge' --source codex"))
        #expect(!stopCommands.contains("'/tmp/old-debug/OpenIslandHooks'"))
    }

    @Test
    func codexHookInstallerUninstallRemovesOnlyManagedHooks() throws {
        let existing = """
        {
          "hooks": {
            "Stop": [
              {
                "hooks": [
                  {
                    "type": "command",
                    "command": "'/tmp/OpenIslandHooks'",
                    "statusMessage": "Managed by Open Island"
                  },
                  {
                    "type": "command",
                    "command": "/usr/bin/true",
                    "statusMessage": "Other hook"
                  }
                ]
              }
            ]
          }
        }
        """.data(using: .utf8)

        let mutation = try CodexHookInstaller.uninstallHooksJSON(
            existingData: existing,
            managedCommand: "'/tmp/OpenIslandHooks'"
        )

        #expect(mutation.changed)
        #expect(mutation.hasRemainingHooks)

        let root = try jsonObject(from: mutation.contents)
        let hooks = root["hooks"] as? [String: Any]
        let stopGroups = hooks?["Stop"] as? [[String: Any]]
        let stopCommands = stopGroups?
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .compactMap { $0["command"] as? String } ?? []

        #expect(stopCommands == ["/usr/bin/true"])
    }

    @Test
    func codexHookInstallerEnablesAndRemovesFeatureFlag() {
        let initialConfig = """
        personality = "pragmatic"

        [projects."/tmp"]
        trust_level = "trusted"
        """

        let enabled = CodexHookInstaller.enableCodexHooksFeature(in: initialConfig)
        #expect(enabled.changed)
        #expect(enabled.featureEnabledByInstaller)
        #expect(enabled.contents.contains("[features]"))
        #expect(enabled.contents.contains("hooks = true"))
        #expect(!enabled.contents.contains("codex_hooks = true"))

        let removed = CodexHookInstaller.disableCodexHooksFeatureIfManaged(in: enabled.contents)
        #expect(removed.changed)
        #expect(!removed.contents.contains("hooks = true"))
    }

    @Test
    func codexHookInstallerMigratesLegacyFeatureFlag() {
        let legacyConfig = """
        [features]
        codex_hooks = true
        """

        let enabled = CodexHookInstaller.enableCodexHooksFeature(in: legacyConfig)
        #expect(enabled.changed)
        #expect(!enabled.featureEnabledByInstaller)
        #expect(enabled.contents.contains("hooks = true"))
        #expect(!enabled.contents.contains("codex_hooks = true"))
    }

    @Test
    func codexHookInstallerCanUseLegacyFeatureFlagForOlderCodex() {
        let initialConfig = """
        model = "gpt-5-codex"
        """

        let enabled = CodexHookInstaller.enableCodexHooksFeature(in: initialConfig, preferredKey: .legacy)
        #expect(enabled.changed)
        #expect(enabled.featureEnabledByInstaller)
        #expect(enabled.contents.contains("[features]"))
        let enabledLines = enabled.contents.components(separatedBy: "\n")
        #expect(enabledLines.contains("codex_hooks = true"))
        #expect(!enabledLines.contains("hooks = true"))
    }

    @Test
    func codexHookInstallerRemovesLegacyFlagWhenCurrentFlagExists() {
        let mixedConfig = """
        [features]
        hooks = true
        codex_hooks = true
        """

        let enabled = CodexHookInstaller.enableCodexHooksFeature(in: mixedConfig)
        #expect(enabled.changed)
        #expect(!enabled.featureEnabledByInstaller)
        #expect(enabled.contents.contains("hooks = true"))
        #expect(!enabled.contents.contains("codex_hooks = true"))
    }

    @Test
    func codexHookInstallerRecognizesCurrentAndLegacyFeatureFlags() {
        #expect(CodexHookInstaller.isCodexHooksFeatureEnabled(in: """
        [features]
        hooks = true
        """))

        #expect(CodexHookInstaller.isCodexHooksFeatureEnabled(in: """
        [features]
        hooks=true # enabled by user
        """))

        #expect(CodexHookInstaller.isCodexHooksFeatureEnabled(in: """
        [features]
        codex_hooks = true
        """))

        #expect(CodexHookInstaller.isCodexHooksFeatureEnabled(in: """
        [features]
        codex_hooks=true # legacy enabled by user
        """))

        #expect(!CodexHookInstaller.isCodexHooksFeatureEnabled(in: """
        [features]
        hooks=false # disabled by user
        """))
    }

    /// Verifies Codex hook feature detection across current, legacy, and invalid CLI output.
    @Test
    func codexHookInstallerDetectsPreferredFeatureFlagFromCodexOutput() {
        let currentFeatures = """
        plugin_hooks  under development  false
        hooks         stable             true
        """
        let legacyFeatures = """
        codex_hooks   stable             true
        shell_tool    stable             true
        """

        #expect(CodexHookInstaller.preferredCodexHooksFeatureKey(fromFeatureList: currentFeatures) == .current)
        #expect(CodexHookInstaller.preferredCodexHooksFeatureKey(fromFeatureList: legacyFeatures) == .legacy)
        #expect(CodexHookInstaller.preferredCodexHooksFeatureKey(fromVersionOutput: "codex-cli 0.130.0") == .current)
        #expect(CodexHookInstaller.preferredCodexHooksFeatureKey(fromVersionOutput: "codex-cli 0.129.0") == .legacy)
        #expect(CodexHookInstaller.preferredCodexHooksFeatureKey(fromFeatureList: "shell_tool stable true") == nil)
        #expect(CodexHookInstaller.preferredCodexHooksFeatureKey(fromVersionOutput: "not a version") == nil)
    }

    @Test
    func codexHookPayloadInfersTerminalAppFromRuntimeEnvironment() throws {
        let payload = CodexHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .sessionStart,
            model: "gpt-5-codex",
            permissionMode: .default,
            sessionID: "session-1",
            terminalSessionID: "ghostty-frontmost",
            terminalTitle: "codex ~/tmp/other-worktree",
            transcriptPath: nil
        )

        let inferredITerm = payload.withRuntimeContext(environment: [
            "TERM_PROGRAM": "iTerm.app",
            "ITERM_SESSION_ID": "w0t0p0",
        ])
        #expect(inferredITerm.terminalApp == "iTerm")

        let inferredGhostty = payload.withRuntimeContext(environment: [
            "TERM_PROGRAM": "ghostty",
        ])
        #expect(inferredGhostty.terminalApp == "Ghostty")
        #expect(inferredGhostty.defaultJumpTarget.workingDirectory == "/tmp/worktree")
    }

    @Test
    func codexGhosttyLocatorUsedForSessionStartAndPromptButNotToolUse() {
        let locator: (String) -> (sessionID: String?, tty: String?, title: String?) = { _ in
            (sessionID: "ghostty-frontmost", tty: nil, title: "codex ~/tmp/worktree")
        }
        let env = ["TERM_PROGRAM": "ghostty"]
        let ttyProvider: () -> String? = { "/dev/ttys022" }

        let atStart = CodexHookPayload(
            cwd: "/tmp/worktree", hookEventName: .sessionStart,
            model: "gpt-5-codex", permissionMode: .default, sessionID: "s1", transcriptPath: nil
        ).withRuntimeContext(environment: env, currentTTYProvider: ttyProvider, terminalLocatorProvider: locator)

        #expect(atStart.terminalSessionID == "ghostty-frontmost")
        #expect(atStart.terminalTitle == "codex ~/tmp/worktree")

        let atPrompt = CodexHookPayload(
            cwd: "/tmp/worktree", hookEventName: .userPromptSubmit,
            model: "gpt-5-codex", permissionMode: .default, sessionID: "s1", transcriptPath: nil
        ).withRuntimeContext(environment: env, currentTTYProvider: ttyProvider, terminalLocatorProvider: locator)

        #expect(atPrompt.terminalSessionID == "ghostty-frontmost")
        #expect(atPrompt.terminalTitle == "codex ~/tmp/worktree")

        let atTool = CodexHookPayload(
            cwd: "/tmp/worktree", hookEventName: .preToolUse,
            model: "gpt-5-codex", permissionMode: .default, sessionID: "s1", transcriptPath: nil
        ).withRuntimeContext(
            environment: env, currentTTYProvider: ttyProvider,
            terminalLocatorProvider: { _ in (sessionID: "ghostty-wrong", tty: nil, title: "wrong") }
        )

        #expect(atTool.terminalSessionID == nil)
        #expect(atTool.terminalTitle == nil)
    }

    @Test
    func codexHookPayloadCarriesSessionLocatorIntoJumpTarget() {
        let payload = CodexHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .sessionStart,
            model: "gpt-5-codex",
            permissionMode: .default,
            sessionID: "session-1",
            terminalApp: "iTerm",
            terminalSessionID: "A6C5F356-DEED-40F7-A787-AB9DADF27AD6",
            terminalTTY: "/dev/ttys022",
            terminalTitle: "codex ~/P/open-island",
            transcriptPath: nil
        )

        let jumpTarget = payload.defaultJumpTarget
        #expect(jumpTarget.terminalApp == "iTerm")
        #expect(jumpTarget.terminalSessionID == "A6C5F356-DEED-40F7-A787-AB9DADF27AD6")
        #expect(jumpTarget.terminalTTY == "/dev/ttys022")
        #expect(jumpTarget.paneTitle == "codex ~/P/open-island")
    }

    @Test
    func codexHookInstallationManagerRoundTripsInstallAndUninstall() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-tests-\(UUID().uuidString)", isDirectory: true)
        let codexDirectory = rootURL.appendingPathComponent(".codex", isDirectory: true)
        let managedHooksBinaryURL = rootURL
            .appendingPathComponent("managed", isDirectory: true)
            .appendingPathComponent("OpenIslandHooks")
        let manager = CodexHookInstallationManager(
            codexDirectory: codexDirectory,
            managedHooksBinaryURL: managedHooksBinaryURL
        )
        let hooksBinaryURL = rootURL
            .appendingPathComponent("build", isDirectory: true)
            .appendingPathComponent("VibeIslandHooks")

        try FileManager.default.createDirectory(at: codexDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: hooksBinaryURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("codex-hook".utf8).write(to: hooksBinaryURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooksBinaryURL.path)

        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let installed = try manager.install(hooksBinaryURL: hooksBinaryURL)
        #expect(installed.featureFlagEnabled)
        #expect(installed.managedHooksPresent)
        #expect(installed.hooksBinaryURL?.path == managedHooksBinaryURL.standardizedFileURL.path)
        #expect(installed.manifest?.hookCommand == CodexHookInstaller.hookCommand(for: managedHooksBinaryURL.path))
        #expect(FileManager.default.isExecutableFile(atPath: managedHooksBinaryURL.path))
        #expect(try Data(contentsOf: managedHooksBinaryURL) == Data("codex-hook".utf8))
        let hooksData = try Data(contentsOf: installed.hooksURL)
        let installedHooks = try jsonObject(from: hooksData)
        let installedStopGroups = (installedHooks["hooks"] as? [String: Any])?["Stop"] as? [[String: Any]]
        let installedManagedHook = installedStopGroups?
            .compactMap { $0["hooks"] as? [[String: Any]] }
            .flatMap { $0 }
            .first(where: { $0["command"] as? String == CodexHookInstaller.hookCommand(for: managedHooksBinaryURL.path) })
        #expect(installedManagedHook?["statusMessage"] == nil)

        try FileManager.default.removeItem(at: hooksBinaryURL)

        let reloaded = try manager.status()
        #expect(reloaded.managedHooksPresent)
        #expect(reloaded.featureFlagEnabled)
        #expect(reloaded.hooksBinaryURL?.path == managedHooksBinaryURL.standardizedFileURL.path)

        let uninstalled = try manager.uninstall()
        #expect(!uninstalled.managedHooksPresent)
        #expect(!FileManager.default.fileExists(atPath: uninstalled.manifestURL.path))
    }

    @Test
    func jumpTargetRoundTripsWarpPaneUUIDThroughCodable() throws {
        let target = JumpTarget(
            terminalApp: "Warp",
            workspaceName: "demo",
            paneTitle: "Claude demo",
            workingDirectory: "/tmp/demo",
            warpPaneUUID: "D1A5DF3027E44FC080FE2656FAF2BA2E"
        )
        let data = try JSONEncoder().encode(target)
        let decoded = try JSONDecoder().decode(JumpTarget.self, from: data)
        #expect(decoded.warpPaneUUID == "D1A5DF3027E44FC080FE2656FAF2BA2E")

        // And: legacy JSON without the field decodes to nil
        let legacyJSON = """
        {"terminalApp":"Warp","workspaceName":"demo","paneTitle":"Claude demo","workingDirectory":"/tmp/demo"}
        """.data(using: .utf8)!
        let legacy = try JSONDecoder().decode(JumpTarget.self, from: legacyJSON)
        #expect(legacy.warpPaneUUID == nil)
    }

    @Test
    func firstSeenAtIsWrittenOnceAndPreservedAcrossSubsequentEvents() {
        let t0 = Date(timeIntervalSince1970: 10_000)
        var state = SessionState()
        state.apply(.sessionStarted(SessionStarted(
            sessionID: "s-1",
            title: "First boot",
            tool: .claudeCode,
            summary: "Starting",
            timestamp: t0
        )))

        #expect(state.session(id: "s-1")?.firstSeenAt == t0)

        // A repeated sessionStarted (e.g. hook reconnect) must preserve the
        // original firstSeenAt even though the payload timestamp is later.
        state.apply(.sessionStarted(SessionStarted(
            sessionID: "s-1",
            title: "Re-attached",
            tool: .claudeCode,
            summary: "Reattached",
            timestamp: t0.addingTimeInterval(120)
        )))
        #expect(state.session(id: "s-1")?.firstSeenAt == t0)
        #expect(state.session(id: "s-1")?.updatedAt == t0.addingTimeInterval(120))

        // Activity updates leave firstSeenAt untouched.
        state.apply(.activityUpdated(SessionActivityUpdated(
            sessionID: "s-1",
            summary: "Working",
            phase: .running,
            timestamp: t0.addingTimeInterval(240)
        )))
        #expect(state.session(id: "s-1")?.firstSeenAt == t0)
    }

    @Test
    func firstSeenAtPersistsThroughRegistryRoundTrip() throws {
        let t0 = Date(timeIntervalSince1970: 20_000)
        let session = AgentSession(
            id: "claude-1",
            title: "Repo",
            tool: .claudeCode,
            phase: .running,
            summary: "Working",
            updatedAt: t0.addingTimeInterval(60),
            firstSeenAt: t0
        )
        let record = ClaudeTrackedSessionRecord(session: session)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(record)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ClaudeTrackedSessionRecord.self, from: data)

        #expect(decoded.firstSeenAt == t0)
        #expect(decoded.session.firstSeenAt == t0)

        // Legacy records without firstSeenAt decode cleanly and fall back to
        // updatedAt on the restored AgentSession.
        let legacyJSON = """
        {
          "attachmentState": "stale",
          "phase": "running",
          "sessionID": "claude-legacy",
          "summary": "Legacy",
          "title": "Legacy",
          "updatedAt": "2026-01-01T00:00:00Z"
        }
        """.data(using: .utf8)!
        let legacy = try decoder.decode(ClaudeTrackedSessionRecord.self, from: legacyJSON)
        #expect(legacy.firstSeenAt == nil)
        let legacyUpdated = ISO8601DateFormatter().date(from: "2026-01-01T00:00:00Z")
        #expect(legacy.session.firstSeenAt == legacyUpdated)
    }

    @Test
    func piHookPayloadDecodesExtensionEnvelopeAndClipsMetadata() throws {
        let longPrompt = String(repeating: "x", count: 180)
        let data = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "agent": "oh-my-pi",
            "session_id": "omp-session-1",
            "cwd": "/tmp/open-island",
            "prompt": longPrompt,
            "model": "gpt-5.6",
            "transcript_path": "/tmp/session.jsonl",
            "terminal_app": "Ghostty",
            "terminal_tty": "/dev/ttys002",
        ])

        let payload = try JSONDecoder().decode(PiHookPayload.self, from: data)

        #expect(payload.agent == .ohMyPi)
        #expect(payload.hookEventName == .userPromptSubmit)
        #expect(payload.defaultJumpTarget.terminalApp == "Ghostty")
        #expect(payload.defaultPiMetadata.lastUserPrompt?.count == 110)
        #expect(payload.defaultPiMetadata.model == "gpt-5.6")
    }

    @Test
    func piBridgeLifecycleEmitsTypedSessionMetadataAndCompletion() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        let start = PiHookPayload(
            hookEventName: .sessionStart,
            agent: .pi,
            sessionID: "pi-session-1",
            cwd: "/tmp/open-island",
            model: "claude-sonnet-4",
            terminalApp: "Ghostty",
            terminalTTY: "/dev/ttys003"
        )
        let startResponse = try BridgeCommandClient(socketURL: socketURL).send(.processPiHook(start))

        var iterator = stream.makeAsyncIterator()
        let startedEvent = try await nextEvent(from: &iterator)
        #expect(startResponse == .acknowledged)
        #expect(startedEvent.isSessionStarted)
        #expect(startedEvent.startedSession?.tool == .pi)
        #expect(startedEvent.startedSession?.piMetadata?.model == "claude-sonnet-4")
        #expect(startedEvent.startedSession?.initialPhase == .completed)

        let heartbeat = PiHookPayload(
            hookEventName: .heartbeat,
            agent: .pi,
            sessionID: "pi-session-1",
            cwd: "/tmp/open-island"
        )
        let heartbeatResponse = try BridgeCommandClient(socketURL: socketURL).send(.processPiHook(heartbeat))
        let heartbeatEvent = try await nextEvent(from: &iterator)
        #expect(heartbeatResponse == .acknowledged)
        #expect(heartbeatEvent.sessionHeartbeat?.sessionID == "pi-session-1")


        let stop = PiHookPayload(
            hookEventName: .stop,
            agent: .pi,
            sessionID: "pi-session-1",
            cwd: "/tmp/open-island",
            lastAssistantMessage: "Implemented Pi integration.",
            model: "claude-sonnet-4",
            terminalApp: "Ghostty",
            terminalTTY: "/dev/ttys003"
        )
        let stopResponse = try BridgeCommandClient(socketURL: socketURL).send(.processPiHook(stop))
        let metadataEvent = try await nextEvent(from: &iterator)
        let completedEvent = try await nextEvent(from: &iterator)

        #expect(stopResponse == .acknowledged)
        #expect(metadataEvent.piMetadataUpdate?.piMetadata.lastAssistantMessage == "Implemented Pi integration.")
        #expect(completedEvent.sessionCompleted?.summary == "Implemented Pi integration.")
    }
}

private enum SessionStateTestError: Error {
    case streamEnded
}

private func nextEvent(
    from iterator: inout AsyncThrowingStream<AgentEvent, Error>.AsyncIterator
) async throws -> AgentEvent {
    guard let event = try await iterator.next() else {
        throw SessionStateTestError.streamEnded
    }

    return event.originalEvent
}

private extension AgentEvent {
    var isSessionStarted: Bool {
        if case .sessionStarted = self {
            true
        } else {
            false
        }
    }

    var startedSession: SessionStarted? {
        if case let .sessionStarted(payload) = self {
            payload
        } else {
            nil
        }
    }

    var isPermissionRequested: Bool {
        if case .permissionRequested = self {
            true
        } else {
            false
        }
    }

    var questionPrompt: QuestionPrompt? {
        if case let .questionAsked(payload) = self {
            payload.prompt
        } else {
            nil
        }
    }

    var activityUpdate: SessionActivityUpdated? {
        if case let .activityUpdated(payload) = self {
            payload
        } else {
            nil
        }
    }

    var jumpTargetUpdate: JumpTargetUpdated? {
        if case let .jumpTargetUpdated(payload) = self {
            payload
        } else {
            nil
        }
    }

    var trackedMetadataUpdate: SessionMetadataUpdated? {
        if case let .sessionMetadataUpdated(payload) = self {
            payload
        } else {
            nil
        }
    }

    var cursorMetadataUpdate: CursorSessionMetadataUpdated? {
        if case let .cursorSessionMetadataUpdated(payload) = self {
            payload
        } else {
            nil
        }
    }

    var piMetadataUpdate: PiSessionMetadataUpdated? {
        if case let .piSessionMetadataUpdated(payload) = self {
            payload
        } else {
            nil
        }
    }

    var sessionHeartbeat: SessionHeartbeat? {
        if case let .sessionHeartbeat(payload) = self {
            payload
        } else {
            nil
        }
    }

    var sessionCompleted: SessionCompleted? {
        if case let .sessionCompleted(payload) = self {
            payload
        } else {
            nil
        }
    }
}

private func jsonObject(from data: Data?) throws -> [String: Any] {
    guard let data else {
        return [:]
    }

    let object = try JSONSerialization.jsonObject(with: data)
    return object as? [String: Any] ?? [:]
}

private func sendOnGCDThread(
    _ command: BridgeCommand,
    socketURL: URL
) async throws -> BridgeResponse? {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            do {
                let response = try BridgeCommandClient(socketURL: socketURL).send(command)
                continuation.resume(returning: response)
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}
