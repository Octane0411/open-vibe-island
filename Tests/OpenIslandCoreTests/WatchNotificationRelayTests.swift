import Foundation
import Testing
@testable import OpenIslandCore

/// Pins the multi-pending cleanup contract for `WatchNotificationRelay`.
/// `removePendingRequestBySession` (the previous implementation) only ever
/// removed the first matching entry; concurrent permission/question prompts
/// for one session left every later entry pinned in `pendingRequests` and
/// the watch SSE stream stuck on stale "actionable" badges.
struct WatchNotificationRelayTests {
    @Test(arguments: [false, true])
    func attachmentPreservesUnattributedActivityOnlyWhenEvidenceIsAbsent(explicitUnknown: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "first-evidence", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)
        if explicitUnknown { session.completionEvidence = SessionCompletionEvidence(activity: nil) }
        var state = SessionState(sessions: [session])
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        let first = AgentEvent.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "A done", timestamp: start.addingTimeInterval(1)))
        state.apply(first)
        relay.notifyEvent(first, session: state.session(id: session.id))
        var pending = try #require(state.session(id: session.id))
        pending.lastActivityAt = start.addingTimeInterval(3)
        pending.phase = .running
        state = SessionState(sessions: [pending])
        let identified = state.identifyCodexTurn(sessionID: session.id, turnID: "B", replacing: pending)
        #expect(identified)
        #expect(state.session(id: session.id)?.completionEvidence?.activity == (explicitUnknown ? nil : start.addingTimeInterval(3).timeIntervalSince1970))
        #expect(state.session(id: session.id)?.completionEvidence?.codexTurnActivityAt == nil)
        for offset in [4.0, 5.0] {
            let event = AgentEvent.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "B done", timestamp: start.addingTimeInterval(offset), codexTurnID: "B"))
            state.apply(event)
            relay.notifyEvent(event, session: state.session(id: session.id))
        }
        #expect(recorder.completionCount == (explicitUnknown ? 1 : 2))
    }

    @Test(arguments: [false, true])
    func attachedIdentityThenSameIDStartDeliversAfterUnidentifiedCompletion(hasProductionActivity: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let id = "attached-start"
        var session = AgentSession(id: id, title: "Codex", tool: .codex,
            phase: .running, summary: "A working", updatedAt: start)
        session.completionEvidence = SessionCompletionEvidence(activity: start)
        var state = SessionState(sessions: [session])
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        func apply(_ event: AgentEvent) {
            #expect(state.accepts(event))
            state.apply(event)
            relay.notifyEvent(event, session: state.session(id: id))
        }
        apply(.sessionCompleted(SessionCompleted(sessionID: id, summary: "A done", timestamp: start.addingTimeInterval(1))))
        if hasProductionActivity {
            apply(.permissionRequested(PermissionRequested(sessionID: id,
                request: PermissionRequest(title: "B tool", summary: "Approve", affectedPath: ""), timestamp: start.addingTimeInterval(1.5))))
        }
        let attached = state.identifyCodexTurn(sessionID: id, turnID: "B", replacing: state.session(id: id))
        #expect(attached)
        let activity = state.session(id: id)?.completionEvidence?.activity
        for offset in [2.0, 2.5] {
            for event in CodexAppServerStatusReducer.resumedEvents(threadID: id, session: state.session(id: id), at: start.addingTimeInterval(offset), turnID: "B") { apply(event) }
        }
        #expect(state.session(id: id)?.completionEvidence?.codexTurnStartedAt == start.addingTimeInterval(2).timeIntervalSince1970)
        #expect(state.session(id: id)?.completionEvidence?.activity == activity)
        for offset in [3.0, 4.0] {
            apply(.sessionCompleted(SessionCompleted(sessionID: id, summary: "B done", timestamp: start.addingTimeInterval(offset), codexTurnID: "B")))
        }
        #expect(recorder.completionCount == 2)
    }

    @Test(arguments: [false, true])
    func productionCompletionCutoffAllowsDelayedNextRequest(hasSeparateClock: Bool) {
        let start = Date(timeIntervalSince1970: 10_000)
        let id = "production-cutoff"
        var state = SessionState(sessions: [AgentSession(id: id, title: "Codex", tool: .codex,
            phase: .running, summary: "A working", updatedAt: start)])
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        func apply(_ event: AgentEvent) {
            #expect(state.accepts(event))
            state.apply(event)
            relay.notifyEvent(event, session: state.session(id: id))
        }
        apply(.sessionCompleted(SessionCompleted(sessionID: id, summary: "A done",
            timestamp: start.addingTimeInterval(hasSeparateClock ? 5 : 2), codexTurnID: "A",
            codexTurnCompletedAt: hasSeparateClock ? start.addingTimeInterval(2) : nil)))
        let request = PermissionRequest(title: "B tool", summary: "Approve", affectedPath: "")
        apply(.permissionRequested(PermissionRequested(sessionID: id, request: request, timestamp: start.addingTimeInterval(4))))
        apply(.activityUpdated(SessionActivityUpdated(sessionID: id, summary: "Allowed", phase: .running,
            timestamp: start.addingTimeInterval(5.5), resolvedRequestID: request.id, resolvedRequestIssuedAt: start.addingTimeInterval(4))))
        for offset in [6.0, 7.0] {
            apply(.sessionCompleted(SessionCompleted(sessionID: id, summary: "B done", timestamp: start.addingTimeInterval(offset))))
        }
        #expect(recorder.completionCount == 2)
    }

    @Test
    func attachmentReadCannotOverwriteAnUnidentifiedPrompt() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "attachment-race", title: "Codex", tool: .codex, phase: .running, summary: "A", updatedAt: start)
        session.completionEvidence = SessionCompletionEvidence(activity: start)
        var state = SessionState(sessions: [session])
        state.apply(.activityUpdated(SessionActivityUpdated(sessionID: session.id, summary: "B prompt", phase: .running,
            timestamp: start.addingTimeInterval(2), startsNewTurn: true)))
        let beforeAttachment = state
        let attached = state.identifyCodexTurn(sessionID: session.id, turnID: "A", replacing: session)
        #expect(!attached)
        #expect(state == beforeAttachment)
        let old = SessionCompleted(sessionID: session.id, summary: "Old A completion", timestamp: start.addingTimeInterval(1), codexTurnID: "A")
        #expect(!state.accepts(.sessionCompleted(old)))
        state.applyRejectedEvent(.sessionCompleted(old))
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        relay.notifyLateCompletion(old, session: state.session(id: session.id))
        #expect(recorder.completionCount == 0)
    }

    @Test(arguments: [false, true], [false, true])
    func unidentifiedCompletionAfterNewRequestDoesNotInheritOldTurn(isQuestion: Bool, denied: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let id = "identified-then-unknown"
        var state = SessionState(sessions: [AgentSession(id: id, title: "Codex", tool: .codex,
            phase: .running, summary: "A working", updatedAt: start)])
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        func apply(_ event: AgentEvent) {
            #expect(state.accepts(event))
            state.apply(event)
            relay.notifyEvent(event, session: state.session(id: id))
        }
        apply(.sessionCompleted(SessionCompleted(sessionID: id, summary: "A done", timestamp: start.addingTimeInterval(1), codexTurnID: "A")))
        let requestID = UUID()
        let requestAt = start.addingTimeInterval(2)
        apply(isQuestion
            ? .questionAsked(QuestionAsked(sessionID: id, prompt: QuestionPrompt(id: requestID, title: "B question", options: []), timestamp: requestAt))
            : .permissionRequested(PermissionRequested(sessionID: id, request: PermissionRequest(id: requestID, title: "B tool", summary: "Approve", affectedPath: ""), timestamp: requestAt)))
        let resolvedAt = start.addingTimeInterval(3)
        if denied {
            apply(.sessionCompleted(SessionCompleted(sessionID: id, summary: "Denied", timestamp: resolvedAt,
                resolvedRequestID: requestID, resolvedRequestIssuedAt: requestAt)))
        } else {
            apply(.activityUpdated(SessionActivityUpdated(sessionID: id, summary: "Resolved", phase: .running, timestamp: resolvedAt,
                resolvedRequestID: requestID, resolvedRequestIssuedAt: requestAt)))
        }
        #expect(state.session(id: id)?.completionEvidence?.codexTurnID == "A")
        for offset in [4.0, 5.0] {
            apply(.sessionCompleted(SessionCompleted(sessionID: id, summary: "B done", timestamp: start.addingTimeInterval(offset))))
        }
        #expect(recorder.completionCount == 2)
        #expect(recorder.resolvedIDs == [requestID.uuidString])
        apply(.activityUpdated(SessionActivityUpdated(sessionID: id, summary: "B boundary", phase: .running,
            timestamp: start.addingTimeInterval(5), codexTurnID: "B", startsNewTurn: true,
            codexTurnStartedAt: start.addingTimeInterval(1.5))))
        apply(.sessionCompleted(SessionCompleted(sessionID: id, summary: "B identified", timestamp: start.addingTimeInterval(6), codexTurnID: "B")))
        #expect(recorder.completionCount == 2)
    }

    @Test(arguments: [false, true])
    func replayedRequestsDeliverOncePerUUID(isQuestion: Bool) {
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        let session = AgentSession(id: "repeat-request", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: .now)
        for id in [UUID(), UUID()] {
            let event: AgentEvent = isQuestion
                ? .questionAsked(QuestionAsked(sessionID: session.id, prompt: QuestionPrompt(id: id, title: "Choose", options: []), timestamp: .now))
                : .permissionRequested(PermissionRequested(sessionID: session.id,
                    request: PermissionRequest(id: id, title: "Approve", summary: "Tool", affectedPath: ""), timestamp: .now))
            relay.notifyEvent(event, session: session)
            relay.notifyEvent(.replayed(event), session: session)
            relay.resolvePendingRequest(sessionID: session.id, requestID: id)
            relay.notifyEvent(.replayed(event), session: session)
        }
        #expect(recorder.requestCount == 2)
        #expect(relay.pendingRequestCountForTests() == 0)
    }

    @Test(arguments: ["cleanup", "running", "completion"], [false, true])
    func acceptedAndRejectedResolutionsPreserveTheirCleanupScope(kind: String, newerRequest: Bool) {
        let start = Date(timeIntervalSince1970: 10_000)
        let first = PermissionRequest(title: "First", summary: "A", affectedPath: "")
        let second = PermissionRequest(title: "Second", summary: "B", affectedPath: "")
        let session = AgentSession(id: "accepted-cleanup", title: "Claude", tool: .claudeCode,
            phase: .waitingForApproval, summary: "Current", updatedAt: start.addingTimeInterval(newerRequest ? 1 : 0),
            permissionRequest: newerRequest ? second : first)
        var state = SessionState(sessions: [session])
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        for (request, offset) in [(first, 0.0), (second, newerRequest ? 1.0 : -1.0)] {
            relay.notifyEvent(.permissionRequested(PermissionRequested(sessionID: session.id,
                request: request, timestamp: start.addingTimeInterval(offset))), session: session)
        }
        let at = start.addingTimeInterval(2)
        let event: AgentEvent
        if kind == "completion" {
            event = .sessionCompleted(SessionCompleted(sessionID: session.id, summary: "Denied", timestamp: at,
                resolvedRequestID: first.id, resolvedRequestIssuedAt: start))
        } else if kind == "running" {
            event = .activityUpdated(SessionActivityUpdated(sessionID: session.id, summary: "Allowed", phase: .running, timestamp: at,
                resolvedRequestID: first.id, resolvedRequestIssuedAt: start))
        } else {
            event = .actionableStateResolved(ActionableStateResolved(sessionID: session.id, summary: "Resolved", timestamp: at,
                resolvedRequestID: first.id, resolvedRequestIssuedAt: start))
        }
        #expect(state.accepts(event) == !newerRequest)
        for _ in 0..<2 {
            if state.accepts(event) {
                state.apply(event)
                relay.notifyEvent(event, session: state.session(id: session.id))
            } else {
                state.applyRejectedEvent(event)
                relay.resolvePendingRequest(sessionID: session.id, requestID: first.id)
            }
        }
        let expectedIDs = newerRequest ? [first.id.uuidString] : [first.id.uuidString, second.id.uuidString]
        #expect(Set(recorder.resolvedIDs) == Set(expectedIDs))
        #expect(relay.pendingRequestCountForTests(sessionID: session.id) == (newerRequest ? 1 : 0))
        #expect(recorder.completionCount == 0)
    }

    @Test
    func acceptedDenialDoesNotSuppressTheFinalReply() {
        let start = Date(timeIntervalSince1970: 10_000)
        let request = PermissionRequest(title: "Tool", summary: "Approve", affectedPath: "")
        let session = AgentSession(id: "denial-stop", title: "Claude", tool: .claudeCode,
            phase: .waitingForApproval, summary: "Tool", updatedAt: start, permissionRequest: request)
        var state = SessionState(sessions: [session])
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        relay.notifyEvent(.permissionRequested(PermissionRequested(sessionID: session.id, request: request, timestamp: start)), session: session)
        let denial = AgentEvent.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "Denied",
            timestamp: start.addingTimeInterval(1), resolvedRequestID: request.id, resolvedRequestIssuedAt: start))
        #expect(state.accepts(denial))
        state.apply(denial)
        relay.notifyEvent(denial, session: state.session(id: session.id))
        #expect(recorder.completionCount == 0)
        let stop = AgentEvent.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "Final reply", timestamp: start.addingTimeInterval(2)))
        #expect(state.accepts(stop))
        state.apply(stop)
        relay.notifyEvent(stop, session: state.session(id: session.id))
        relay.notifyEvent(stop, session: state.session(id: session.id))
        #expect(recorder.completionCount == 1)
        #expect(recorder.resolvedIDs == [request.id.uuidString])
    }

    @Test(arguments: [SessionPhase.running, .completed])
    func rejectedActionCompletionCannotNotifyForANewerTurn(phase: SessionPhase) {
        let start = Date(timeIntervalSince1970: 10_000)
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        var session = AgentSession(id: "late-resolution", title: "Codex", tool: .codex,
            phase: phase, summary: "B", updatedAt: start.addingTimeInterval(phase == .completed ? 15 : 13))
        session.lastActivityAt = start.addingTimeInterval(13)
        session.lastCompletionAt = start.addingTimeInterval(phase == .completed ? 15 : 12)
        session.completionEvidence = SessionCompletionEvidence(activity: session.lastActivityAt,
            codexTurnID: "B", codexTurnStartedAt: start.addingTimeInterval(12.5))
        let request = PermissionRequest(title: "A", summary: "A permission", affectedPath: "")
        relay.notifyEvent(.permissionRequested(PermissionRequested(sessionID: session.id,
            request: request, timestamp: start.addingTimeInterval(10))), session: session)
        var state = SessionState(sessions: [session])
        let old = SessionCompleted(sessionID: session.id, summary: "A denied", timestamp: start.addingTimeInterval(14),
            resolvedRequestID: request.id, resolvedRequestIssuedAt: start.addingTimeInterval(10))
        #expect(!state.accepts(.sessionCompleted(old)))
        // The app retires the exact request independently of late notification.
        relay.resolvePendingRequest(sessionID: session.id, requestID: request.id)
        relay.notifyLateCompletion(old, session: session)
        #expect(recorder.resolvedIDs == [request.id.uuidString])
        #expect(recorder.completionCount == 0)
        let current = SessionCompleted(sessionID: session.id, summary: "B done",
            timestamp: start.addingTimeInterval(14), codexTurnID: "B")
        if state.accepts(.sessionCompleted(current)) {
            state.apply(.sessionCompleted(current))
            relay.notifyEvent(.sessionCompleted(current), session: state.session(id: session.id))
        } else {
            relay.notifyLateCompletion(current, session: session)
        }
        relay.notifyLateCompletion(current, session: state.session(id: session.id))
        #expect(recorder.completionCount == 1)
    }

    @Test(arguments: [false, true])
    func watchRetryRetainsRequestIdentityUntilResolution(isQuestion: Bool) {
        let session = AgentSession(id: "watch-action", title: "Waiting", tool: .codex,
                                   phase: .running, summary: "Working", updatedAt: .now)
        let requestID = UUID()
        let relay = WatchNotificationRelay(eventSink: { _ in })
        let recorder = WatchActionRecorder()
        relay.onResolvePermission = { sessionID, id, _ in recorder.append(sessionID: sessionID, requestID: id) }
        relay.onAnswerQuestion = { sessionID, id, _ in recorder.append(sessionID: sessionID, requestID: id) }
        let event: AgentEvent = isQuestion
            ? .questionAsked(QuestionAsked(sessionID: session.id, prompt: QuestionPrompt(id: requestID, title: "Choose", options: []), timestamp: .now))
            : .permissionRequested(PermissionRequested(sessionID: session.id, request: PermissionRequest(id: requestID, title: "Approve", summary: "Tool", affectedPath: ""), timestamp: .now))
        relay.notifyEvent(event, session: session)
        let action = WatchResolutionRequest(requestID: requestID.uuidString, action: "allow")
        relay.endpoint.onResolution?(action)
        relay.endpoint.onResolution?(action)
        #expect(recorder.requestIDs == [requestID, requestID])
        #expect(recorder.sessionIDs == [session.id, session.id])
        #expect(relay.pendingRequestCountForTests() == 1)
        relay.resolvePendingRequest(sessionID: session.id, requestID: requestID)
        relay.endpoint.onResolution?(action)
        #expect(recorder.requestIDs == [requestID, requestID])
        #expect(relay.pendingRequestCountForTests() == 0)
    }

    @Test(arguments: [false, true], ["resolved", "restored", "newer-unidentified", "newer-identified", "older-boundary"])
    func requestAndIdleBeforeFoldedBoundaryPreserveTurnOrdering(isQuestion: Bool, scenario: String) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let id = "request-and-idle"
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        var state = SessionState(sessions: [AgentSession(id: id, title: "Codex", tool: .codex,
                                                       phase: .running, summary: "A working", updatedAt: start)])
        let first = AgentEvent.sessionCompleted(SessionCompleted(sessionID: id, summary: "A done",
                                                                 timestamp: start.addingTimeInterval(1), codexTurnID: "A"))
        state.apply(first)
        relay.notifyEvent(first, session: state.session(id: id))
        let requestID = UUID()
        state.apply(isQuestion
            ? .questionAsked(QuestionAsked(sessionID: id, prompt: QuestionPrompt(id: requestID, title: "Choose", options: ["Yes"]), timestamp: start.addingTimeInterval(3)))
            : .permissionRequested(PermissionRequested(sessionID: id, request: PermissionRequest(id: requestID, title: "Approve", summary: "Tool", affectedPath: "/tmp"), timestamp: start.addingTimeInterval(3))))
        state.apply(.actionableStateResolved(ActionableStateResolved(sessionID: id, summary: "Resolved",
                                                                     timestamp: start.addingTimeInterval(3.5), resolvedRequestID: requestID)))
        if scenario.hasPrefix("newer-") {
            state.apply(.activityUpdated(SessionActivityUpdated(sessionID: id, summary: "C started", phase: .running,
                                                                 timestamp: start.addingTimeInterval(4.5),
                                                                 codexTurnID: scenario == "newer-identified" ? "C" : nil, startsNewTurn: true)))
        }
        for event in CodexAppServerStatusReducer.events(threadID: id, status: CodexThreadStatus(type: .idle, activeFlags: []),
                                                       session: state.session(id: id), at: start.addingTimeInterval(5)) {
            state.apply(event)
        }
        if scenario == "restored" {
            let record = CodexTrackedSessionRecord(session: try #require(state.session(id: id)))
            state = SessionState(sessions: [try JSONDecoder().decode(CodexTrackedSessionRecord.self, from: JSONEncoder().encode(record)).session])
        }
        let before = try #require(state.session(id: id))
        let old = CodexRolloutSnapshot(summary: "A done", phase: .completed, updatedAt: start.addingTimeInterval(1), isCompleted: true, turnID: "A")
        let next = CodexRolloutSnapshot(summary: "B done", phase: .completed, updatedAt: start.addingTimeInterval(4),
                                       isCompleted: true, turnID: "B", turnStartedAt: start.addingTimeInterval(scenario == "older-boundary" ? 0.5 : 2))
        for _ in 0..<2 {
            for event in CodexRolloutReducer.events(from: old, to: next, sessionID: id, transcriptPath: "/tmp/request-and-idle") {
                if state.accepts(event) { state.apply(event) }
                else {
                    state.applyRejectedEvent(event)
                    if case let .sessionCompleted(payload) = event {
                        relay.notifyLateCompletion(payload, session: state.session(id: id))
                    }
                }
            }
        }
        let recovers = scenario == "resolved" || scenario == "restored"
        let after = try #require(state.session(id: id))
        #expect(after.completionEvidence?.codexTurnID == (recovers ? "B" : before.completionEvidence?.codexTurnID))
        #expect(after.completionEvidence?.activity == before.completionEvidence?.activity)
        #expect(after.phase == before.phase)
        #expect(after.summary == before.summary)
        #expect(after.updatedAt == before.updatedAt)
        #expect(after.lastActivityAt == before.lastActivityAt)
        #expect(after.lastCompletionAt == before.lastCompletionAt)
        #expect(after.actionableRequestID == nil)
        #expect(recorder.completionCount == (recovers ? 2 : 1))
    }

    @Test(arguments: [0.5, 1.0, 2.0], ["live", "restored", "replay", "restored-replay"])
    func foldedTurnAfterUnidentifiedStatusUsesProductionHistory(boundaryOffset: Double, delivery: String) throws {
        let replay = delivery.contains("replay")
        let restore = delivery.hasPrefix("restored")
        let start = Date(timeIntervalSince1970: 10_000)
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        let id = "folded-after-idle"
        var state = SessionState(sessions: [AgentSession(id: id, title: "Codex", tool: .codex,
                                                       phase: .running, summary: "A running", updatedAt: start)])
        let first = AgentEvent.sessionCompleted(SessionCompleted(sessionID: id, summary: "A done",
                                                                 timestamp: start.addingTimeInterval(1), codexTurnID: "A"))
        state.apply(first)
        relay.notifyEvent(first, session: state.session(id: id))
        // Reconnection can miss turn/started but receive an anonymous idle status.
        for event in CodexAppServerStatusReducer.events(threadID: id, status: CodexThreadStatus(type: .idle, activeFlags: []),
                                                       session: state.session(id: id), at: start.addingTimeInterval(5)) {
            state.apply(event)
        }
        if restore {
            let session = try #require(state.session(id: id))
            let record = CodexTrackedSessionRecord(session: session)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            state = SessionState(sessions: [try decoder.decode(CodexTrackedSessionRecord.self, from: encoder.encode(record)).session])
        }
        let before = try #require(state.session(id: id))
        #expect(before.completionEvidence?.codexTurnCompletedAt == start.addingTimeInterval(1).timeIntervalSince1970)
        let old = CodexRolloutSnapshot(summary: "A done", phase: .completed, updatedAt: start.addingTimeInterval(1), isCompleted: true, turnID: "A")
        let next = CodexRolloutSnapshot(summary: "B done", phase: .completed, updatedAt: start.addingTimeInterval(4),
                                       isCompleted: true, turnID: "B", turnStartedAt: start.addingTimeInterval(boundaryOffset),
                                       turnCompletedAt: start.addingTimeInterval(4))
        let events = CodexRolloutReducer.events(from: old, to: next, sessionID: id, transcriptPath: "/tmp/folded-after-idle")
        for _ in 0..<2 {
            for event in events {
                let delivered = replay ? AgentEvent.replayed(event) : event
                if state.accepts(delivered) {
                    state.apply(delivered)
                } else {
                    state.applyRejectedEvent(delivered)
                    if case let .sessionCompleted(payload) = event {
                        relay.notifyLateCompletion(payload, session: state.session(id: id))
                    }
                }
            }
        }
        let advances = boundaryOffset > 1 && !replay
        let after = try #require(state.session(id: id))
        #expect(after.completionEvidence?.codexTurnID == (advances ? "B" : "A"))
        #expect(after.phase == before.phase)
        #expect(after.summary == before.summary)
        #expect(after.updatedAt == before.updatedAt)
        #expect(after.lastActivityAt == before.lastActivityAt)
        #expect(after.lastCompletionAt == before.lastCompletionAt)
        #expect(recorder.completionCount == (advances ? 2 : 1))
    }

    @Test(arguments: [2.0, 3.0, 5.0], [false, true])
    func receiptTimedStartCannotOverrideUnidentifiedCompletionOrder(completionOffset: Double, previousIdentified: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        var state = SessionState(sessions: [AgentSession(id: "delayed-start", title: "Codex", tool: .codex,
                                                       phase: .running, summary: "Working", updatedAt: start)])
        let previous = AgentEvent.sessionCompleted(SessionCompleted(sessionID: "delayed-start", summary: "Hook completion",
                                                                    timestamp: start.addingTimeInterval(3), codexTurnID: previousIdentified ? "A" : nil))
        state.apply(previous)
        relay.notifyEvent(previous, session: state.session(id: "delayed-start"))
        for event in CodexAppServerStatusReducer.resumedEvents(threadID: "delayed-start", session: state.session(id: "delayed-start"),
                                                             at: start.addingTimeInterval(4), turnID: "B") { state.apply(event) }
        for event in CodexAppServerStatusReducer.events(threadID: "delayed-start", status: CodexThreadStatus(type: .idle, activeFlags: []),
                                                       session: state.session(id: "delayed-start"), at: start.addingTimeInterval(6)) { state.apply(event) }
        // The rollout tail contains only the completion. No production start
        // is available to correct the delayed app-server receipt time.
        let snapshot = CodexRolloutSnapshot(summary: "Transcript reply", phase: .completed, updatedAt: start.addingTimeInterval(completionOffset),
                                           isCompleted: true, turnID: "B")
        let event = try #require(CodexRolloutReducer.events(from: nil, to: snapshot, sessionID: "delayed-start", transcriptPath: "/tmp/delayed-start").last)
        guard case let .sessionCompleted(completion) = event else { Issue.record("Expected completion"); return }
        #expect(!state.accepts(event))
        let current = try #require(state.session(id: "delayed-start"))
        #expect(current.completionEvidence?.activity == nil)
        relay.notifyLateCompletion(completion, session: current)
        relay.notifyLateCompletion(completion, session: current)
        #expect(recorder.completionCount == (previousIdentified || completionOffset > 3 ? 2 : 1))
        #expect(state.session(id: current.id) == current)
    }

    @Test(arguments: [false, true])
    func firstRolloutPollDistinguishesOldAndNewTurnStarts(isNewTurn: Bool) {
        let start = Date(timeIntervalSince1970: 1_793_581_200)
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        var state = SessionState(sessions: [AgentSession(id: "first-poll", title: "Codex", tool: .codex,
                                                       phase: .running, summary: "Working", updatedAt: start)])
        let first = AgentEvent.sessionCompleted(SessionCompleted(sessionID: "first-poll", summary: "Done", timestamp: start.addingTimeInterval(2)))
        state.apply(first)
        relay.notifyEvent(first, session: state.session(id: "first-poll"))
        let startedSecond = isNewTurn ? "03" : "01"
        let snapshot = CodexRolloutReducer.snapshot(for: [
            "{\"timestamp\":\"2026-11-02T01:00:\(startedSecond)Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":\"identified\"}}",
            #"{"timestamp":"2026-11-02T01:00:04Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"identified","last_agent_message":"Done"}}"#
        ])
        for event in CodexRolloutReducer.events(from: nil, to: snapshot, sessionID: "first-poll", transcriptPath: "/tmp/first-poll") {
            state.apply(event)
            relay.notifyEvent(event, session: state.session(id: "first-poll"))
        }
        #expect(recorder.completionCount == (isNewTurn ? 2 : 1))
    }

    @Test(arguments: [false, true], [false, true])
    func identifiedTurnAfterUnidentifiedCompletionDeliversOnce(restore: Bool, late: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        var state = SessionState(sessions: [AgentSession(id: "unknown-then-B", title: "Codex", tool: .codex,
                                                       phase: .running, summary: "Working", updatedAt: start)])
        let first = AgentEvent.sessionCompleted(SessionCompleted(sessionID: "unknown-then-B", summary: "Unknown done", timestamp: start.addingTimeInterval(2)))
        state.apply(first)
        relay.notifyEvent(first, session: state.session(id: "unknown-then-B"))
        for event in CodexAppServerStatusReducer.resumedEvents(threadID: "unknown-then-B", session: state.session(id: "unknown-then-B"),
                                                             at: start.addingTimeInterval(3), turnID: "B") { state.apply(event) }
        for event in CodexAppServerStatusReducer.events(threadID: "unknown-then-B", status: CodexThreadStatus(type: .idle, activeFlags: []),
                                                       session: state.session(id: "unknown-then-B"), at: start.addingTimeInterval(5)) { state.apply(event) }
        if restore {
            let context = AgentEvent.sessionContextRestored(SessionContextRestored(session: try #require(state.session(id: "unknown-then-B"))))
            state = SessionState()
            state.apply(try JSONDecoder().decode(AgentEvent.self, from: JSONEncoder().encode(context)))
        }
        #expect(state.session(id: "unknown-then-B")?.completionEvidence?.activity == nil)
        #expect(state.session(id: "unknown-then-B")?.completionEvidence?.codexTurnStartedAt == start.addingTimeInterval(3).timeIntervalSince1970)
        let completion = SessionCompleted(sessionID: "unknown-then-B", summary: "B done", timestamp: start.addingTimeInterval(late ? 4 : 6), codexTurnID: "B")
        if late {
            #expect(!state.accepts(.sessionCompleted(completion)))
            relay.notifyLateCompletion(completion, session: state.session(id: "unknown-then-B"))
        } else {
            state.apply(.sessionCompleted(completion))
            relay.notifyEvent(.sessionCompleted(completion), session: state.session(id: "unknown-then-B"))
        }
        #expect(recorder.completionCount == 2)
        var duplicate = completion
        duplicate.timestamp = start.addingTimeInterval(7)
        state.apply(.sessionCompleted(duplicate))
        relay.notifyEvent(.sessionCompleted(duplicate), session: state.session(id: "unknown-then-B"))
        relay.notifyLateCompletion(completion, session: state.session(id: "unknown-then-B"))
        #expect(recorder.completionCount == 2)
    }

    @Test(arguments: [false, true])
    func identifyingACompletionWithoutANewBoundaryDoesNotDeliverAgain(viaRollout: Bool) {
        let start = Date(timeIntervalSince1970: 10_000)
        let recorder = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { recorder.append($0) })
        var state = SessionState(sessions: [AgentSession(id: "enriched", title: "Codex", tool: .codex,
                                                       phase: .running, summary: "Working", updatedAt: start)])
        for (offset, turnID) in [(2.0, Optional<String>.none), (3.0, "A")] {
            if viaRollout, let turnID {
                let snapshot = CodexRolloutSnapshot(summary: "Done", phase: .completed, updatedAt: start.addingTimeInterval(offset),
                                                    isCompleted: true, turnID: turnID)
                for event in CodexRolloutReducer.events(from: nil, to: snapshot, sessionID: "enriched", transcriptPath: "/tmp/enriched") {
                    state.apply(event)
                    relay.notifyEvent(event, session: state.session(id: "enriched"))
                }
                continue
            }
            let event = AgentEvent.sessionCompleted(SessionCompleted(sessionID: "enriched", summary: "Done",
                                                                     timestamp: start.addingTimeInterval(offset), codexTurnID: turnID))
            state.apply(event)
            relay.notifyEvent(event, session: state.session(id: "enriched"))
        }
        #expect(recorder.completionCount == 1)
    }

    @Test
    func completionEvidenceWithoutStartStillDecodes() throws {
        let data = Data(#"{"activity":10000.5,"codexTurnID":"legacy"}"#.utf8)
        let evidence = try JSONDecoder().decode(SessionCompletionEvidence.self, from: data)
        #expect(evidence.codexTurnID == "legacy")
        #expect(evidence.activity == 10_000.5)
        #expect(evidence.codexTurnStartedAt == nil)
    }

    @Test
    func delayedStatusDoesNotHideProducedCompletionOrRepeatIt() throws {
        let events = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { events.append($0) })
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "status-clock", title: "Codex", tool: .codex,
                                                       phase: .running, summary: "Working", updatedAt: start)])
        let completion = SessionCompleted(sessionID: "status-clock", summary: "Done", timestamp: start.addingTimeInterval(2))
        for (offset, status) in [(3.0, CodexThreadStatusType.active), (4.0, .idle)] {
            for event in CodexAppServerStatusReducer.events(
                threadID: "status-clock", status: CodexThreadStatus(type: status, activeFlags: []),
                session: state.session(id: "status-clock"), at: start.addingTimeInterval(offset)
            ) { state.apply(event) }
            // A receipt-timed running observation also cannot suppress the
            // completion. Waiting for a subsequent idle observation is unsafe.
            let displayed = state
            relay.notifyLateCompletion(completion, session: state.session(id: "status-clock"))
            #expect(events.completionCount == 1)
            #expect(state == displayed)
        }
        let session = try #require(state.session(id: "status-clock"))
        relay.notifyLateCompletion(completion, session: session)
        relay.notifyLateCompletion(completion, session: session)
        var duplicate = completion
        duplicate.timestamp = start.addingTimeInterval(2.5)
        relay.notifyLateCompletion(duplicate, session: session)
        #expect(events.completionCount == 1)
        #expect(state.session(id: session.id) == session)
        state.apply(.activityUpdated(SessionActivityUpdated(
            sessionID: session.id, summary: "Next turn", phase: .running, timestamp: start.addingTimeInterval(5)
        )))
        for event in CodexAppServerStatusReducer.events(
            threadID: session.id, status: CodexThreadStatus(type: .idle, activeFlags: []),
            session: state.session(id: session.id), at: start.addingTimeInterval(7)
        ) { state.apply(event) }
        relay.notifyLateCompletion(completion, session: state.session(id: session.id))
        #expect(events.completionCount == 1)
        let next = SessionCompleted(sessionID: session.id, summary: "Next done", timestamp: start.addingTimeInterval(6))
        relay.notifyLateCompletion(next, session: state.session(id: session.id))
        relay.notifyLateCompletion(next, session: state.session(id: session.id))
        #expect(events.completionCount == 2)
    }

    @Test(arguments: [false, true])
    func turnIdentitySurvivesStatusDelayAndRestoration(restore: Bool) throws {
        let events = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { events.append($0) })
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "turn-id", title: "Codex", tool: .codex,
                                                       phase: .running, summary: "Working", updatedAt: start)])
        for (index, turnID) in ["A", "B"].enumerated() {
            let offset = Double(index * 10)
            for event in CodexAppServerStatusReducer.resumedEvents(
                threadID: "turn-id", session: state.session(id: "turn-id"),
                at: start.addingTimeInterval(offset + 3), turnID: turnID
            ) { state.apply(event) }
            for event in CodexAppServerStatusReducer.events(
                threadID: "turn-id", status: CodexThreadStatus(type: .idle, activeFlags: []),
                session: state.session(id: "turn-id"), at: start.addingTimeInterval(offset + 4)
            ) { state.apply(event) }
            let beforeOldActivity = state
            state.apply(.activityUpdated(SessionActivityUpdated(sessionID: "turn-id", summary: "Old tool", phase: .running,
                                                               timestamp: start.addingTimeInterval(offset + 6), codexTurnID: "older")))
            #expect(state == beforeOldActivity)
            let oldRequest = PermissionRequest(title: "Old", summary: "Old", affectedPath: "/tmp")
            state.apply(.permissionRequested(PermissionRequested(sessionID: "turn-id", request: oldRequest,
                                                                 timestamp: start.addingTimeInterval(offset + 1))))
            #expect(state.session(id: "turn-id")?.completionEvidence?.activity == nil)
            state.apply(.actionableStateResolved(ActionableStateResolved(sessionID: "turn-id", summary: "Old cleanup",
                                                                         timestamp: start.addingTimeInterval(offset + 2), resolvedRequestID: oldRequest.id)))
            if restore {
                let context = AgentEvent.sessionContextRestored(SessionContextRestored(session: try #require(state.session(id: "turn-id"))))
                let decoded = try JSONDecoder().decode(AgentEvent.self, from: JSONEncoder().encode(context))
                state = SessionState()
                state.apply(decoded)
            }
            let session = try #require(state.session(id: "turn-id"))
            #expect(session.completionEvidence?.activity == nil)
            let completion = SessionCompleted(sessionID: session.id, summary: "Done", timestamp: start.addingTimeInterval(offset + 2), codexTurnID: turnID)
            let previous = SessionCompleted(sessionID: session.id, summary: "Old", timestamp: completion.timestamp, codexTurnID: "older")
            var laterOldTurn = previous
            laterOldTurn.timestamp = start.addingTimeInterval(offset + 6)
            #expect(!state.accepts(.sessionCompleted(laterOldTurn)))
            state.apply(.sessionCompleted(laterOldTurn))
            #expect(state.session(id: session.id) == session)
            let unknown = SessionCompleted(sessionID: session.id, summary: "Unknown", timestamp: completion.timestamp)
            relay.notifyLateCompletion(previous, session: session)
            relay.notifyLateCompletion(unknown, session: session)
            #expect(events.completionCount == index)
            relay.notifyLateCompletion(completion, session: session)
            var duplicate = completion
            duplicate.timestamp = start.addingTimeInterval(offset + 5)
            relay.notifyLateCompletion(duplicate, session: session)
            #expect(events.completionCount == index + 1)
            #expect(state.session(id: session.id) == session)
        }
    }

    @Test
    func delayedProductionActivityUpdatesEvidenceWithoutChangingPresentation() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "delayed-activity", title: "Codex", tool: .codex,
                                                       phase: .completed, summary: "Old", updatedAt: start)])
        let status = AgentEvent.activityUpdated(SessionActivityUpdated(sessionID: "delayed-activity", summary: "Latest status", phase: .completed,
                                                                       timestamp: start.addingTimeInterval(4), isStatusObservation: true))
        state.apply(status)
        let before = try #require(state.session(id: "delayed-activity"))
        let activity = AgentEvent.activityUpdated(SessionActivityUpdated(sessionID: before.id, summary: "Produced activity", phase: .running,
                                                                         timestamp: start.addingTimeInterval(1)))
        #expect(!state.accepts(activity))
        state.apply(.replayed(activity))
        #expect(state.session(id: before.id) == before)
        state.apply(activity)
        let after = try #require(state.session(id: before.id))
        #expect(after.phase == before.phase)
        #expect(after.summary == before.summary)
        #expect(after.updatedAt == before.updatedAt)
        #expect(after.lastActivityAt == before.lastActivityAt)
        #expect(after.lastCompletionAt == before.lastCompletionAt)
        #expect(after.completionEvidence?.activity == start.addingTimeInterval(1).timeIntervalSince1970)
        let events = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { events.append($0) })
        relay.notifyLateCompletion(SessionCompleted(sessionID: before.id, summary: "Done", timestamp: start.addingTimeInterval(2)), session: after)
        #expect(events.completionCount == 1)
    }

    @Test
    func unlabelledNewPromptDoesNotInheritThePreviousTurnID() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "mixed-ids", title: "Codex", tool: .codex, phase: .completed,
                                   summary: "Old", updatedAt: start)
        session.completionEvidence = SessionCompletionEvidence(activity: nil, codexTurnID: "old", codexTurnStartedAt: start.addingTimeInterval(-1))
        var state = SessionState(sessions: [session])
        state.apply(.activityUpdated(SessionActivityUpdated(sessionID: session.id, summary: "New prompt", phase: .running,
                                                           timestamp: start.addingTimeInterval(1), startsNewTurn: true)))
        #expect(state.session(id: session.id)?.completionEvidence?.codexTurnID == nil)
        #expect(state.session(id: session.id)?.completionEvidence?.codexTurnStartedAt == start.addingTimeInterval(1).timeIntervalSince1970)
        let completion = AgentEvent.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "New done",
                                                                       timestamp: start.addingTimeInterval(2), codexTurnID: "new"))
        #expect(state.accepts(completion))
        state.apply(completion)
        #expect(state.session(id: session.id)?.completionEvidence?.codexTurnID == "new")
        let before = state
        state.apply(.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "Old late",
                                                       timestamp: start.addingTimeInterval(3), codexTurnID: "old")))
        #expect(state == before)
    }
    @Test
    func correlatedCleanupRetiresOnlyTheMatchingWatchRequest() {
        let events = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { events.append($0) })
        let timestamp = Date(timeIntervalSince1970: 10_000)
        let session = AgentSession(id: "watch-exact", title: "Codex", tool: .codex,
                                   phase: .running, summary: "Working", updatedAt: timestamp)
        let old = PermissionRequest(title: "Old", summary: "Old tool", affectedPath: "/tmp")
        let newer = QuestionPrompt(title: "New question", options: ["Yes"])
        relay.notifyEvent(.permissionRequested(PermissionRequested(
            sessionID: session.id, request: old, timestamp: timestamp
        )), session: session)
        relay.notifyEvent(.questionAsked(QuestionAsked(
            sessionID: session.id, prompt: newer, timestamp: timestamp.addingTimeInterval(2)
        )), session: session)

        relay.resolvePendingRequest(sessionID: "another-session", requestID: old.id)
        relay.resolvePendingRequest(sessionID: session.id, requestID: UUID())
        #expect(relay.pendingRequestCountForTests() == 2)
        #expect(events.resolvedIDs.isEmpty)
        relay.resolvePendingRequest(sessionID: session.id, requestID: old.id)
        relay.resolvePendingRequest(sessionID: session.id, requestID: old.id)
        #expect(relay.pendingRequestCountForTests() == 1)
        #expect(events.resolvedIDs == [old.id.uuidString])
        relay.resolvePendingRequest(sessionID: session.id, requestID: newer.id)
        #expect(relay.pendingRequestCountForTests() == 0)
        #expect(events.resolvedIDs == [old.id.uuidString, newer.id.uuidString])
    }

    @Test
    func distinctAntigravityTurnCompletionsStillNotify() {
        let events = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { events.append($0) })
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "antigravity", title: "Agent", tool: .antigravity,
                                   phase: .completed, summary: "Done", updatedAt: start)
        for offset in [1.0, 2.0] {
            var metadata = AntigravitySessionMetadata()
            metadata.turn = AntigravityTurnState(completedAt: start.addingTimeInterval(offset))
            session.antigravityMetadata = metadata
            let completion = SessionCompleted(
                sessionID: session.id, summary: "Done", timestamp: start.addingTimeInterval(offset),
                antigravityMetadata: metadata
            )
            relay.notifyEvent(.sessionCompleted(completion), session: session)
            relay.notifyEvent(.sessionCompleted(completion), session: session)
        }
        #expect(events.completionCount == 2)
    }

    @Test
    func lateCompletionNotifiesCurrentTurnWithoutRevivingDismissedOrNewerTurns() {
        let start = Date(timeIntervalSince1970: 10_000)
        let late = SessionCompleted(sessionID: "late", summary: "Final reply", timestamp: start.addingTimeInterval(2))
        for scenario in ["current", "next", "dismissed", "unknown"] {
            let events = WatchEventRecorder()
            let relay = WatchNotificationRelay(eventSink: { events.append($0) })
            var session = AgentSession(id: "late", title: "Codex", tool: .codex,
                                       phase: .completed, summary: "Receipt completion", updatedAt: start.addingTimeInterval(3))
            session.lastActivityAt = scenario == "unknown" ? nil : start.addingTimeInterval(scenario == "next" ? 2.5 : 0)
            session.isSessionEnded = scenario == "dismissed"
            let state = SessionState(sessions: [session])
            #expect(!state.accepts(.sessionCompleted(late)))
            relay.notifyLateCompletion(late, session: session)
            relay.notifyLateCompletion(late, session: session)
            #expect(events.completionCount == (scenario == "current" ? 1 : 0))
        }
    }

    @Test(arguments: [false, true])
    func completionDeliveryIsIndependentOfAlreadyCompletedState(optimisticDenial: Bool) {
        let events = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { events.append($0) })
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(
            id: "completion", title: "Codex", tool: .codex, phase: .running,
            summary: "Working", updatedAt: start
        )])
        if optimisticDenial {
            state.resolvePermission(sessionID: "completion", resolution: .deny(message: nil, interrupt: false), at: start.addingTimeInterval(1))
        } else {
            state.apply(.activityUpdated(SessionActivityUpdated(
                sessionID: "completion", summary: "Turn completed.", phase: .completed,
                timestamp: start.addingTimeInterval(1)
            )))
        }
        let completion = SessionCompleted(sessionID: "completion", summary: "Result", timestamp: start.addingTimeInterval(2))
        #expect(!state.isNewCompletion(completion))
        state.apply(.sessionCompleted(completion))
        relay.notifyEvent(.sessionCompleted(completion), session: state.session(id: "completion"))
        relay.notifyEvent(.replayed(.sessionCompleted(completion)), session: state.session(id: "completion"))
        var duplicate = completion
        duplicate.timestamp = start.addingTimeInterval(3)
        state.apply(.sessionCompleted(duplicate))
        relay.notifyEvent(.sessionCompleted(duplicate), session: state.session(id: "completion"))
        #expect(events.completionCount == 1)

        // A later turn must notify even if its app-server completion arrived first.
        state.apply(.activityUpdated(SessionActivityUpdated(sessionID: "completion", summary: "Next turn", phase: .running, timestamp: start.addingTimeInterval(4))))
        state.apply(.activityUpdated(SessionActivityUpdated(sessionID: "completion", summary: "Done", phase: .completed, timestamp: start.addingTimeInterval(5))))
        let next = SessionCompleted(sessionID: "completion", summary: "Next result", timestamp: start.addingTimeInterval(6))
        state.apply(.sessionCompleted(next))
        relay.notifyEvent(.sessionCompleted(next), session: state.session(id: "completion"))
        #expect(events.completionCount == 2)
    }

    @Test(arguments: [false, true])
    func approvedAndDeniedActionsClearWatchRequests(denied: Bool) {
        let events = WatchEventRecorder()
        let relay = WatchNotificationRelay(eventSink: { events.append($0) })
        let start = Date(timeIntervalSince1970: 10_000)
        let request = PermissionRequest(title: "Approve", summary: "Tool", affectedPath: "/tmp")
        var state = SessionState(sessions: [AgentSession(id: "resolved", title: "Pending", tool: .claudeCode, phase: .running, summary: "Working", updatedAt: start)])
        let requested = AgentEvent.permissionRequested(PermissionRequested(sessionID: "resolved", request: request, timestamp: start))
        state.apply(requested)
        relay.notifyEvent(requested, session: state.session(id: "resolved"))
        let resolution: AgentEvent = denied
            ? .sessionCompleted(SessionCompleted(sessionID: "resolved", summary: "Denied", timestamp: start.addingTimeInterval(1), resolvedRequestID: request.id))
            : .activityUpdated(SessionActivityUpdated(sessionID: "resolved", summary: "Allowed", phase: .running, timestamp: start.addingTimeInterval(1), resolvedRequestID: request.id))
        state.apply(resolution)
        relay.notifyEvent(resolution, session: state.session(id: "resolved"))
        relay.notifyEvent(resolution, session: state.session(id: "resolved"))
        #expect(events.resolvedIDs == [request.id.uuidString])
        #expect(relay.pendingRequestCountForTests() == 0)
    }

    @Test
    func resolvingActionableStateClearsAllPendingRequestsForSession() {
        let relay = WatchNotificationRelay()
        let session = AgentSession(
            id: "session-multi",
            title: "Multi-pending session",
            tool: .claudeCode,
            phase: .running,
            summary: "Spawned subagents",
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )

        // Two distinct permissions for the same session — the realistic
        // case is a fan-out where multiple Claude subagents each ask for
        // approval before the parent session resolves.
        relay.notifyEvent(
            .permissionRequested(
                PermissionRequested(
                    sessionID: session.id,
                    request: PermissionRequest(
                        title: "Edit a.swift",
                        summary: "Sub A",
                        affectedPath: "Sources/A.swift"
                    ),
                    timestamp: Date(timeIntervalSince1970: 1_001)
                )
            ),
            session: session
        )
        relay.notifyEvent(
            .permissionRequested(
                PermissionRequested(
                    sessionID: session.id,
                    request: PermissionRequest(
                        title: "Edit b.swift",
                        summary: "Sub B",
                        affectedPath: "Sources/B.swift"
                    ),
                    timestamp: Date(timeIntervalSince1970: 1_002)
                )
            ),
            session: session
        )

        #expect(relay.pendingRequestCountForTests(sessionID: session.id) == 2)

        relay.notifyEvent(
            .actionableStateResolved(
                ActionableStateResolved(
                    sessionID: session.id,
                    summary: "User answered both",
                    timestamp: Date(timeIntervalSince1970: 1_003)
                )
            ),
            session: session
        )

        #expect(relay.pendingRequestCountForTests(sessionID: session.id) == 0)
        #expect(relay.pendingRequestCountForTests() == 0)
    }

    @Test
    func resolvingOneSessionLeavesOtherSessionsUntouched() {
        let relay = WatchNotificationRelay()
        let sessionA = AgentSession(
            id: "session-A",
            title: "A",
            tool: .claudeCode,
            phase: .running,
            summary: "A",
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let sessionB = AgentSession(
            id: "session-B",
            title: "B",
            tool: .codex,
            phase: .running,
            summary: "B",
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )

        relay.notifyEvent(
            .permissionRequested(
                PermissionRequested(
                    sessionID: sessionA.id,
                    request: PermissionRequest(
                        title: "A",
                        summary: "A",
                        affectedPath: "/A"
                    ),
                    timestamp: Date(timeIntervalSince1970: 1_001)
                )
            ),
            session: sessionA
        )
        relay.notifyEvent(
            .permissionRequested(
                PermissionRequested(
                    sessionID: sessionB.id,
                    request: PermissionRequest(
                        title: "B",
                        summary: "B",
                        affectedPath: "/B"
                    ),
                    timestamp: Date(timeIntervalSince1970: 1_002)
                )
            ),
            session: sessionB
        )

        #expect(relay.pendingRequestCountForTests() == 2)

        relay.notifyEvent(
            .actionableStateResolved(
                ActionableStateResolved(
                    sessionID: sessionA.id,
                    summary: "Resolved A",
                    timestamp: Date(timeIntervalSince1970: 1_003)
                )
            ),
            session: sessionA
        )

        #expect(relay.pendingRequestCountForTests(sessionID: sessionA.id) == 0)
        #expect(relay.pendingRequestCountForTests(sessionID: sessionB.id) == 1)
    }
}

private final class WatchActionRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var actions: [(String, UUID)] = []
    func append(sessionID: String, requestID: UUID) { lock.withLock { actions.append((sessionID, requestID)) } }
    var requestIDs: [UUID] { lock.withLock { actions.map { $0.1 } } }
    var sessionIDs: [String] { lock.withLock { actions.map { $0.0 } } }
}

private final class WatchEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [WatchSSEEvent] = []
    func append(_ event: WatchSSEEvent) { lock.withLock { events.append(event) } }
    var requestCount: Int {
        lock.withLock { events.filter {
            switch $0 { case .permissionRequested, .questionAsked: return true; default: return false }
        }.count }
    }
    var completionCount: Int {
        lock.withLock { events.filter { if case .sessionCompleted = $0 { return true }; return false }.count }
    }
    var resolvedIDs: [String] {
        lock.withLock { events.compactMap { if case let .actionableStateResolved(payload) = $0 { return payload.requestID }; return nil } }
    }
}
