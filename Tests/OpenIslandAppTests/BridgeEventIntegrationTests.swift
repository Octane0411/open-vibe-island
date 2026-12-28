import Foundation
import Testing
@testable import OpenIslandApp
import OpenIslandCore

@MainActor
@Suite(.serialized)
struct BridgeEventIntegrationTests {
    @Test(arguments: [false, true])
    func delayedHookRemainsActionableAfterBufferedIdle(isQuestion: Bool) async throws {
        let sender = ControlledActionSender()
        defer { sender.finishAll() }
        let model = AppModel(sessionPersistenceEnabled: false, bridgeCommandSender: { try await sender.send($0) })
        let start = Date.now.addingTimeInterval(-10)
        let id = "delayed-hook-app"
        model.state = SessionState(sessions: [AgentSession(id: id, title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        let idle = try JSONDecoder().decode(CodexThreadStatus.self, from: Data(#"{"type":"idle"}"#.utf8))
        model.codexAppServer.beginThreadSynchronization(at: start)
        model.codexAppServer.handleNotification(.threadStatusChanged(threadId: id, status: idle), at: start.addingTimeInterval(2))
        let pending = Self.pendingSession(isQuestion: isQuestion)
        model.applyTrackedEvent(isQuestion
            ? .questionAsked(QuestionAsked(sessionID: id, prompt: try #require(pending.questionPrompt), timestamp: start.addingTimeInterval(1)))
            : .permissionRequested(PermissionRequested(sessionID: id, request: try #require(pending.permissionRequest), timestamp: start.addingTimeInterval(1))))
        model.codexAppServer.finishThreadSynchronization()
        let current = try #require(model.state.session(id: id))
        #expect(current.actionableRequestID == pending.actionableRequestID)
        let task = try #require(Self.sendAction(model, session: current, isQuestion: isQuestion))
        await sender.waitForSend(0)
        try sender.finish(0)
        await task.value
        #expect(model.state.session(id: id)?.actionableRequestID == pending.actionableRequestID)
        model.applyTrackedEvent(.actionableStateResolved(ActionableStateResolved(sessionID: id, summary: "Resolved",
            timestamp: start.addingTimeInterval(4), resolvedRequestID: current.actionableRequestID)))
        #expect(model.state.session(id: id)?.actionableRequestID == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func recoveredRequestAlertsOnlyOnceAfterPresentation(isQuestion: Bool, initiallySuppressed: Bool) throws {
        let model = AppModel(sessionPersistenceEnabled: false)
        model.suppressFrontmostNotifications = false
        let pending = Self.pendingSession(isQuestion: isQuestion)
        var running = pending
        running.phase = .running
        running.permissionRequest = nil
        running.questionPrompt = nil
        running.actionableRequestAt = nil
        model.state = SessionState(sessions: [running])
        let event: AgentEvent = isQuestion
            ? .questionAsked(QuestionAsked(sessionID: pending.id, prompt: try #require(pending.questionPrompt), timestamp: pending.updatedAt))
            : .permissionRequested(PermissionRequested(sessionID: pending.id, request: try #require(pending.permissionRequest), timestamp: pending.updatedAt))
        if initiallySuppressed {
            model.notchStatus = .opened
            model.notchOpenReason = .hover
        } else {
            model.notchStatus = .closed
        }
        model.applyTrackedEvent(.replayed(event))
        if initiallySuppressed {
            #expect(model.notchOpenReason == .hover)
            model.notchClose()
            model.applyTrackedEvent(.replayed(event))
        }
        #expect(model.notchStatus == .opened)
        #expect(model.notchOpenReason == .notification)
        model.notchClose()
        model.applyTrackedEvent(.replayed(event))
        #expect(model.notchStatus == .closed)
        #expect(model.state.session(id: pending.id)?.actionableRequestID == pending.actionableRequestID)
        let replacement = Self.pendingSession(isQuestion: isQuestion)
        model.applyTrackedEvent(isQuestion
            ? .questionAsked(QuestionAsked(sessionID: pending.id, prompt: try #require(replacement.questionPrompt), timestamp: pending.updatedAt.addingTimeInterval(1)))
            : .permissionRequested(PermissionRequested(sessionID: pending.id, request: try #require(replacement.permissionRequest), timestamp: pending.updatedAt.addingTimeInterval(1))))
        #expect(model.notchStatus == .opened)
        #expect(model.state.session(id: pending.id)?.actionableRequestID == replacement.actionableRequestID)
    }

    @Test(arguments: [false, true])
    func completionWithoutStartNotifiesForANewerProductionTurn(delayedIdle: Bool) {
        let events = AppWatchEventRecorder()
        let model = AppModel(sessionPersistenceEnabled: false, watchRelay: WatchNotificationRelay(eventSink: { events.append($0) }))
        model.suppressFrontmostNotifications = false
        model.isResolvingInitialLiveSessions = false
        let start = Date.now.addingTimeInterval(-20)
        let id = "missing-turn-boundary"
        model.state = SessionState(sessions: [AgentSession(id: id, title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        model.applyTrackedEvent(.sessionCompleted(SessionCompleted(sessionID: id, summary: "A done",
            timestamp: start.addingTimeInterval(1), codexTurnID: "A")))
        model.notchClose()
        if delayedIdle {
            model.applyTrackedEvent(.activityUpdated(SessionActivityUpdated(sessionID: id, summary: "Idle", phase: .completed,
                timestamp: start.addingTimeInterval(5), isStatusObservation: true)))
        }
        let completion = AgentEvent.sessionCompleted(SessionCompleted(sessionID: id, summary: "B done",
            timestamp: start.addingTimeInterval(4), codexTurnID: "B", codexTurnCompletedAt: start.addingTimeInterval(4)))
        model.applyTrackedEvent(completion, ingress: .rollout)
        #expect(model.state.session(id: id)?.completionEvidence?.codexTurnID == "B")
        #expect(events.completionCount == 2)
        #expect(model.notchStatus == .opened)
        model.notchClose()
        model.applyTrackedEvent(.replayed(completion))
        #expect(model.notchStatus == .closed)
        #expect(events.completionCount == 2)
    }

    @Test(arguments: [false, true], [false, true])
    func denialResolutionBeforeSendReturnPreservesSurfaceOwnership(usesAction: Bool, replacement: Bool) async throws {
        let sender = ControlledActionSender()
        defer { sender.finishAll() }
        let model = AppModel(sessionPersistenceEnabled: false, bridgeCommandSender: { try await sender.send($0) })
        model.suppressFrontmostNotifications = false
        let pending = Self.pendingSession(isQuestion: false)
        let request = try #require(pending.permissionRequest)
        model.state = SessionState(sessions: [pending])
        model.notchStatus = .opened
        model.notchOpenReason = .notification
        model.islandSurface = .sessionList(actionableSessionID: pending.id)
        let task = try #require(usesAction
            ? model.approvePermission(for: pending.id, requestID: request.id, action: .deny)
            : model.approvePermission(for: pending.id, requestID: request.id, approved: false))
        await sender.waitForSend(0)
        let newer = Self.pendingSession(isQuestion: false)
        if replacement { model.state = SessionState(sessions: [newer]) }
        model.applyTrackedEvent(.sessionCompleted(SessionCompleted(sessionID: pending.id, summary: "Denied",
            timestamp: .now, resolvedRequestID: request.id, resolvedRequestIssuedAt: pending.actionableRequestAt)))
        try sender.finish(0)
        await task.value
        #expect(model.notchStatus == (replacement ? .opened : .closed))
        #expect(model.state.session(id: pending.id)?.permissionRequest == (replacement ? newer.permissionRequest : nil))
    }

    @Test(arguments: [false, true])
    func successfulDenialDoesNotReopenCompletionNotification(usesAction: Bool) async throws {
        let model = AppModel(sessionPersistenceEnabled: false, bridgeCommandSender: { _ in })
        model.suppressFrontmostNotifications = false
        let pending = Self.pendingSession(isQuestion: false)
        let request = try #require(pending.permissionRequest)
        model.state = SessionState(sessions: [pending])
        model.notchStatus = .opened
        model.notchOpenReason = .notification
        model.islandSurface = .sessionList(actionableSessionID: pending.id)
        let task = usesAction
            ? model.approvePermission(for: pending.id, requestID: request.id, action: .deny)
            : model.approvePermission(for: pending.id, requestID: request.id, approved: false)
        await (try #require(task)).value
        #expect(model.notchStatus == .closed)
        #expect(model.state.session(id: pending.id)?.permissionRequest == request)
        model.applyTrackedEvent(.sessionCompleted(SessionCompleted(sessionID: pending.id, summary: "Denied",
            timestamp: .now, resolvedRequestID: request.id, resolvedRequestIssuedAt: pending.actionableRequestAt)))
        #expect(model.state.session(id: pending.id)?.permissionRequest == nil)
        #expect(model.state.session(id: pending.id)?.phase == .completed)
        #expect(model.notchStatus == .closed)
    }

    @Test(arguments: [false, true])
    func discoveryRetainsStartOnlyForTheSameTurn(sameTurn: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var current = AgentSession(id: "discovery-turn", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)
        current.completionEvidence = SessionCompletionEvidence(activity: start, codexTurnID: "A", codexTurnStartedAt: start)
        var discovered = AgentSession(id: current.id, title: "Codex", tool: .codex,
            phase: .completed, summary: "Done", updatedAt: start.addingTimeInterval(2))
        discovered.completionEvidence = SessionCompletionEvidence(activity: start.addingTimeInterval(1),
            codexTurnID: sameTurn ? "A" : "B", codexTurnCompletedAt: discovered.updatedAt)
        let coordinator = SessionDiscoveryCoordinator()
        let state = SessionState(sessions: [current])
        coordinator.stateAccessor = { state }
        let merged = try #require(coordinator.mergeDiscoveredSessions([discovered]).first)
        #expect(merged.completionEvidence?.codexTurnStartedAt == (sameTurn ? start.timeIntervalSince1970 : nil))
        #expect(merged.completionEvidence?.codexTurnCompletedAt == discovered.updatedAt.timeIntervalSince1970)
        #expect(merged.completionEvidence?.codexTurnID == discovered.completionEvidence?.codexTurnID)
    }

    @Test(arguments: [false, true])
    func staleCardCannotSendForItsReplacement(isQuestion: Bool) async throws {
        let sender = ControlledActionSender()
        defer { sender.finishAll() }
        let model = AppModel(sessionPersistenceEnabled: false, bridgeCommandSender: { try await sender.send($0) })
        let oldCard = Self.pendingSession(isQuestion: isQuestion)
        let replacement = Self.pendingSession(isQuestion: isQuestion)
        model.state = SessionState(sessions: [replacement])
        #expect(Self.sendAction(model, session: oldCard, isQuestion: isQuestion) == nil)
        if !isQuestion {
            #expect(model.approvePermission(for: oldCard.id, requestID: oldCard.actionableRequestID, action: .allowOnce) == nil)
        }
        #expect(sender.commands.isEmpty)
        let task = try #require(Self.sendAction(model, session: replacement, isQuestion: isQuestion))
        await sender.waitForSend(0)
        switch try #require(sender.commands.first) {
        case let .resolvePermission(_, _, id), let .answerQuestion(_, _, id):
            #expect(id == replacement.actionableRequestID)
        default: Issue.record("Expected action command")
        }
        try sender.finish(0)
        await task.value
    }

    @Test(arguments: [false, true])
    func foldedRolloutAfterReconnectNotifiesWithoutReplacingIdlePresentation(isQuestion: Bool) throws {
        let recorder = AppWatchEventRecorder()
        let model = AppModel(sessionPersistenceEnabled: false, watchRelay: WatchNotificationRelay(eventSink: { recorder.append($0) }))
        let start = Date.now.addingTimeInterval(-20)
        let id = "reconnected-folded-turn"
        model.state = SessionState(sessions: [AgentSession(id: id, title: "Codex", tool: .codex,
                                                         phase: .running, summary: "A working", updatedAt: start)])
        model.applyTrackedEvent(.sessionCompleted(SessionCompleted(sessionID: id, summary: "A done",
                                                                   timestamp: start.addingTimeInterval(1), codexTurnID: "A")))
        let requestID = UUID()
        model.applyTrackedEvent(isQuestion
            ? .questionAsked(QuestionAsked(sessionID: id, prompt: QuestionPrompt(id: requestID, title: "Choose", options: ["Yes"]), timestamp: start.addingTimeInterval(3)))
            : .permissionRequested(PermissionRequested(sessionID: id, request: PermissionRequest(id: requestID, title: "Approve", summary: "Tool", affectedPath: "/tmp"), timestamp: start.addingTimeInterval(3))))
        model.applyTrackedEvent(.actionableStateResolved(ActionableStateResolved(sessionID: id, summary: "Resolved",
                                                                                timestamp: start.addingTimeInterval(3.5), resolvedRequestID: requestID)))
        let idle = try JSONDecoder().decode(CodexThreadStatus.self, from: Data(#"{"type":"idle","activeFlags":[]}"#.utf8))
        for event in CodexAppServerStatusReducer.events(threadID: id, status: idle,
                                                       session: model.state.session(id: id), at: start.addingTimeInterval(5)) {
            model.applyTrackedEvent(event)
        }
        let before = try #require(model.state.session(id: id))
        let old = CodexRolloutSnapshot(summary: "A done", phase: .completed, updatedAt: start.addingTimeInterval(1), isCompleted: true, turnID: "A")
        let next = CodexRolloutSnapshot(summary: "B done", phase: .completed, updatedAt: start.addingTimeInterval(4),
                                       isCompleted: true, turnID: "B", turnStartedAt: start.addingTimeInterval(2))
        let events = CodexRolloutReducer.events(from: old, to: next, sessionID: id, transcriptPath: "/tmp/reconnected-folded-turn")
        for event in events { model.applyTrackedEvent(event, ingress: .rollout) }
        for event in events { model.applyTrackedEvent(event, ingress: .rollout) }
        let after = try #require(model.state.session(id: id))
        #expect(after.completionEvidence?.codexTurnID == "B")
        #expect(after.completionEvidence?.activity == start.addingTimeInterval(3).timeIntervalSince1970)
        #expect(after.actionableRequestID == nil)
        #expect(after.phase == before.phase)
        #expect(after.summary == before.summary)
        #expect(after.updatedAt == before.updatedAt)
        #expect(after.lastActivityAt == before.lastActivityAt)
        #expect(after.lastCompletionAt == before.lastCompletionAt)
        #expect(recorder.completionCount == 2)
    }

    @Test(arguments: ["A", "B"])
    func rolloutWatcherBehindReceiverCannotReopenItsCompletedTurn(receiverTurn: String) throws {
        let recorder = AppWatchEventRecorder()
        let model = AppModel(sessionPersistenceEnabled: false, watchRelay: WatchNotificationRelay(eventSink: { recorder.append($0) }))
        let start = Date.now.addingTimeInterval(-20)
        model.state = SessionState(sessions: [AgentSession(id: "receiver-ahead", title: "Codex", tool: .codex,
                                                         phase: .running, summary: "Working", updatedAt: start)])
        model.applyTrackedEvent(.sessionCompleted(SessionCompleted(sessionID: "receiver-ahead", summary: "Receiver done",
                                                                   timestamp: start.addingTimeInterval(3), codexTurnID: receiverTurn)))
        let oldSnapshot = CodexRolloutSnapshot(summary: "A done", phase: .completed, updatedAt: start, isCompleted: true, turnID: "A")
        let running = CodexRolloutSnapshot(summary: "B tool", phase: .running, updatedAt: start.addingTimeInterval(4),
                                          turnID: "B", turnStartedAt: start.addingTimeInterval(2))
        for event in CodexRolloutReducer.events(from: oldSnapshot, to: running, sessionID: "receiver-ahead", transcriptPath: "/tmp/receiver-ahead") {
            model.applyTrackedEvent(event, ingress: .rollout)
        }
        #expect(model.state.session(id: "receiver-ahead")?.phase == (receiverTurn == "B" ? .completed : .running))
        #expect(model.state.session(id: "receiver-ahead")?.lastCompletionAt == start.addingTimeInterval(3))
        if receiverTurn == "B" { #expect(model.state.session(id: "receiver-ahead")?.summary == "Receiver done") }
        model.applyTrackedEvent(.sessionCompleted(SessionCompleted(sessionID: "receiver-ahead", summary: "B done",
                                                                   timestamp: start.addingTimeInterval(5), codexTurnID: "B")), ingress: .rollout)
        #expect(model.state.session(id: "receiver-ahead")?.phase == .completed)
        #expect(recorder.completionCount == (receiverTurn == "B" ? 1 : 2))
    }

    @Test(arguments: [false, true])
    func rolloutNewTurnReopensCompletedSessionAndDeliversCompletion(splitPoll: Bool) throws {
        let recorder = AppWatchEventRecorder()
        let model = AppModel(sessionPersistenceEnabled: false, watchRelay: WatchNotificationRelay(eventSink: { recorder.append($0) }))
        let start = Date.now.addingTimeInterval(-20)
        model.state = SessionState(sessions: [AgentSession(id: "rollout-turns", title: "Codex", tool: .codex,
                                                         phase: .running, summary: "Working", updatedAt: start)])
        model.applyTrackedEvent(.sessionCompleted(SessionCompleted(sessionID: "rollout-turns", summary: "Done",
                                                                   timestamp: start.addingTimeInterval(1), codexTurnID: "A")))
        #expect(recorder.completionCount == 1)
        var previous = CodexRolloutSnapshot(summary: "Done", phase: .completed, updatedAt: start.addingTimeInterval(1),
                                           isCompleted: true, turnID: "A")
        // A delayed running snapshot for the completed turn must stay dropped.
        let staleRunning = CodexRolloutSnapshot(summary: "Old tool", phase: .running, updatedAt: start.addingTimeInterval(2), turnID: "A")
        for event in CodexRolloutReducer.events(from: previous, to: staleRunning, sessionID: "rollout-turns", transcriptPath: "/tmp/rollout-turns") {
            model.applyTrackedEvent(event, ingress: .rollout)
        }
        #expect(model.state.session(id: "rollout-turns")?.phase == .completed)
        #expect(model.state.session(id: "rollout-turns")?.lastCompletionAt == start.addingTimeInterval(1))

        if splitPoll {
            let running = CodexRolloutSnapshot(summary: "Working", phase: .running, updatedAt: start.addingTimeInterval(3), turnID: "B", turnStartedAt: start.addingTimeInterval(3))
            for event in CodexRolloutReducer.events(from: previous, to: running, sessionID: "rollout-turns", transcriptPath: "/tmp/rollout-turns") {
                model.applyTrackedEvent(event, ingress: .rollout)
            }
            #expect(model.state.session(id: "rollout-turns")?.phase == .running)
            previous = running
        }
        let completed = CodexRolloutSnapshot(summary: "Done", phase: .completed, updatedAt: start.addingTimeInterval(4),
                                            isCompleted: true, turnID: "B", turnStartedAt: start.addingTimeInterval(3))
        for event in CodexRolloutReducer.events(from: previous, to: completed, sessionID: "rollout-turns", transcriptPath: "/tmp/rollout-turns") {
            model.applyTrackedEvent(event, ingress: .rollout)
        }
        let result = try #require(model.state.session(id: "rollout-turns"))
        #expect(result.phase == .completed)
        #expect(result.completionEvidence?.codexTurnID == "B")
        #expect(result.lastCompletionAt == start.addingTimeInterval(4))
        #expect(recorder.completionCount == 2)
        let duplicate = AgentEvent.sessionCompleted(SessionCompleted(sessionID: result.id, summary: "Done",
                                                                     timestamp: start.addingTimeInterval(4), codexTurnID: "B"))
        model.applyTrackedEvent(duplicate, ingress: .rollout)
        model.applyTrackedEvent(.replayed(duplicate))
        model.applyTrackedEvent(.activityUpdated(SessionActivityUpdated(sessionID: result.id, summary: "Delayed B running", phase: .running,
                                                                         timestamp: start.addingTimeInterval(5), codexTurnID: "B")), ingress: .rollout)
        #expect(model.state.session(id: result.id)?.phase == .completed)
        #expect(model.state.session(id: result.id)?.lastCompletionAt == result.lastCompletionAt)
        #expect(recorder.completionCount == 2)
    }

    @Test(arguments: [false, true])
    func staleMatchingCleanupRetiresIslandControls(isQuestion: Bool) throws {
        let events = AppWatchEventRecorder()
        let model = AppModel(sessionPersistenceEnabled: false, watchRelay: WatchNotificationRelay(eventSink: { events.append($0) }))
        let start = Date.now.addingTimeInterval(-20)
        let id = UUID()
        model.state = SessionState(sessions: [AgentSession(id: "late-card", title: "Codex", tool: .codex,
                                                         phase: .completed, summary: "Newer completion", updatedAt: start.addingTimeInterval(12))])
        let request: AgentEvent = isQuestion
            ? .questionAsked(QuestionAsked(sessionID: "late-card", prompt: QuestionPrompt(id: id, title: "Question", options: ["Yes"]), timestamp: start.addingTimeInterval(10)))
            : .permissionRequested(PermissionRequested(sessionID: "late-card", request: PermissionRequest(id: id, title: "Approve", summary: "Tool", affectedPath: "/tmp"), timestamp: start.addingTimeInterval(10)))
        model.applyTrackedEvent(request)
        let before = try #require(model.state.session(id: "late-card"))
        let cleanup = AgentEvent.actionableStateResolved(ActionableStateResolved(sessionID: "late-card", summary: "Old cleanup", timestamp: start.addingTimeInterval(11), resolvedRequestID: id))
        #expect(!model.state.accepts(cleanup))
        model.applyTrackedEvent(cleanup)
        model.applyTrackedEvent(.replayed(cleanup))
        let after = try #require(model.state.session(id: "late-card"))
        #expect(after.actionableRequestID == nil)
        #expect(after.phase == .completed)
        #expect(after.updatedAt == before.updatedAt)
        #expect(after.lastCompletionAt == before.lastCompletionAt)
        #expect(model.state.activeActionableSession == nil)
        #expect(events.resolvedIDs == [id.uuidString])
    }

    @Test(arguments: [false, true], [false, true])
    func delayedCodexStatusStillAllowsCurrentWatchCompletion(identifiedTurn: Bool, becomesIdle: Bool) throws {
        let events = AppWatchEventRecorder()
        let model = AppModel(sessionPersistenceEnabled: false, watchRelay: WatchNotificationRelay(eventSink: { events.append($0) }))
        let start = Date.now.addingTimeInterval(-20)
        model.state = SessionState(sessions: [AgentSession(id: "status-order", title: "Codex", tool: .codex,
                                                         phase: .running, summary: "Working", updatedAt: start)])
        if identifiedTurn {
            let turn = try JSONDecoder().decode(CodexTurn.self, from: Data(#"{"id":"current","status":"inProgress"}"#.utf8))
            model.codexAppServer.handleNotification(.turnStarted(threadId: "status-order", turn: turn))
        }
        for type in becomesIdle ? ["active", "idle"] : ["active"] {
            let status = try JSONDecoder().decode(CodexThreadStatus.self, from: Data("{\"type\":\"\(type)\",\"activeFlags\":[]}".utf8))
            model.codexAppServer.handleNotification(.threadStatusChanged(threadId: "status-order", status: status))
        }
        let before = model.state
        let completion = AgentEvent.sessionCompleted(SessionCompleted(sessionID: "status-order", summary: "Final reply", timestamp: start.addingTimeInterval(2), codexTurnID: identifiedTurn ? "current" : nil))
        model.applyTrackedEvent(completion, ingress: .rollout)
        model.applyTrackedEvent(.replayed(completion))
        #expect(events.completionCount == 1)
        var expected = try #require(before.session(id: "status-order"))
        if identifiedTurn {
            expected.completionEvidence?.codexTurnCompletedAt = start.addingTimeInterval(2).timeIntervalSince1970
        }
        #expect(model.state == SessionState(sessions: [expected]))
    }
    @Test(arguments: ["activity", "actionable", "completion"], [false, true])
    func rejectedCleanupRetiresOnlyItsWatchRequest(kind: String, hasNewRequest: Bool) {
        let events = AppWatchEventRecorder()
        let model = AppModel(sessionPersistenceEnabled: false, watchRelay: WatchNotificationRelay(eventSink: { events.append($0) }))
        let start = Date.now.addingTimeInterval(-10)
        let request = PermissionRequest(title: "Old", summary: "Old tool", affectedPath: "/tmp")
        model.state = SessionState(sessions: [AgentSession(
            id: "stale-watch", title: "Codex", tool: .codex, phase: .running,
            summary: "Working", updatedAt: start
        )])
        model.applyTrackedEvent(.permissionRequested(PermissionRequested(
            sessionID: "stale-watch", request: request, timestamp: start
        )))
        model.applyTrackedEvent(.activityUpdated(SessionActivityUpdated(
            sessionID: "stale-watch", summary: "Completed", phase: .completed,
            timestamp: start.addingTimeInterval(3)
        )))
        // A later actual activity also excludes the completion-notification
        // fallback. Request retirement must remain independent of that path.
        model.applyTrackedEvent(.activityUpdated(SessionActivityUpdated(
            sessionID: "stale-watch", summary: "Next turn", phase: .running,
            timestamp: start.addingTimeInterval(4)
        )))
        if hasNewRequest {
            model.applyTrackedEvent(.questionAsked(QuestionAsked(
                sessionID: "stale-watch", prompt: QuestionPrompt(title: "New", options: ["Yes"]),
                timestamp: start.addingTimeInterval(5)
            )))
        }
        let before = model.state
        let cleanup: AgentEvent
        switch kind {
        case "activity":
            cleanup = .activityUpdated(SessionActivityUpdated(
                sessionID: "stale-watch", summary: "Resolved", phase: .running,
                timestamp: start.addingTimeInterval(2), resolvedRequestID: request.id,
                resolvedRequestIssuedAt: start
            ))
        case "actionable":
            cleanup = .actionableStateResolved(ActionableStateResolved(
                sessionID: "stale-watch", summary: "Resolved", timestamp: start.addingTimeInterval(2),
                resolvedRequestID: request.id, resolvedRequestIssuedAt: start
            ))
        default:
            cleanup = .sessionCompleted(SessionCompleted(
                sessionID: "stale-watch", summary: "Old completion", timestamp: start.addingTimeInterval(2),
                resolvedRequestID: request.id, resolvedRequestIssuedAt: start
            ))
        }
        #expect(!model.state.accepts(cleanup))
        model.applyTrackedEvent(cleanup)
        model.applyTrackedEvent(.replayed(cleanup))
        #expect(model.state == before)
        #expect(events.resolvedIDs == [request.id.uuidString])
        #expect(events.completionCount == 0)
        if let newRequestID = model.state.session(id: "stale-watch")?.actionableRequestID {
            model.applyTrackedEvent(.actionableStateResolved(ActionableStateResolved(
                sessionID: "stale-watch", summary: "New resolved", timestamp: .now,
                resolvedRequestID: newRequestID, resolvedRequestIssuedAt: start.addingTimeInterval(5)
            )))
            #expect(events.resolvedIDs == [request.id.uuidString, newRequestID.uuidString])
        }
    }

    @Test(arguments: [false, true], [false, true])
    func approvalKeepsIdentityUntilBridgeCleanup(approved: Bool, usesAction: Bool) async throws {
        let events = AppWatchEventRecorder()
        let model = AppModel(
            sessionPersistenceEnabled: false,
            watchRelay: WatchNotificationRelay(eventSink: { events.append($0) }),
            bridgeCommandSender: { _ in throw BridgeTransportError.notConnected }
        )
        model.suppressFrontmostNotifications = false
        let timestamp = Date.now.addingTimeInterval(-1)
        let request = PermissionRequest(title: "Approve", summary: "Tool", affectedPath: "/tmp")
        model.state = SessionState(sessions: [AgentSession(
            id: "approval-context", title: "Hermes", tool: .hermes, phase: .running,
            summary: "Working", updatedAt: timestamp
        )])
        model.applyTrackedEvent(.permissionRequested(PermissionRequested(
            sessionID: "approval-context", request: request, timestamp: timestamp
        )))
        let pending = model.state.session(id: "approval-context")

        let task: Task<Void, Never>?
        if usesAction {
            task = model.approvePermission(for: "approval-context", requestID: request.id, action: approved ? .allowOnce : .deny)
        } else {
            task = model.approvePermission(for: "approval-context", requestID: request.id, approved: approved)
        }
        let sendTask = try #require(task)
        await sendTask.value
        // Observe the actual catch path before checking retained identity.
        #expect(model.state.session(id: "approval-context") == pending)
        #expect(model.actionSendError(for: "approval-context") == model.lang.t("action.sendFailed"))
        #expect(model.lastActionMessage == "Failed to send bridge command: \(BridgeTransportError.notConnected.localizedDescription)")
        #expect(model.notchStatus == .opened)
        #expect(model.islandSurface == .sessionList(actionableSessionID: "approval-context"))
        #expect(events.resolutionCount == 0)
        model.applyTrackedEvent(.actionableStateResolved(ActionableStateResolved(
            sessionID: "approval-context", summary: "Permission request is no longer active.",
            timestamp: .now, resolvedRequestID: request.id, resolvedRequestIssuedAt: timestamp
        )))
        #expect(model.state.session(id: "approval-context")?.actionableRequestID == nil)
        #expect(model.actionSendError(for: "approval-context") == nil)
        #expect(events.resolutionCount == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func completionMonitoringDistinguishesReplayFromLiveEvents(isReplay: Bool, isHookManaged: Bool) throws {
        let model = AppModel(sessionPersistenceEnabled: false)
        let timestamp = Date.now.addingTimeInterval(-10)
        var completed = AgentSession(
            id: "replay-liveness", title: "Codex", tool: .codex,
            phase: .completed, summary: "Previous summary", updatedAt: timestamp
        )
        completed.isHookManaged = isHookManaged
        completed.isSessionEnded = true
        completed.attachmentState = .detached
        completed.isProcessAlive = false
        completed.processNotSeenCount = 7
        model.state = SessionState(sessions: [completed])
        let completion = AgentEvent.sessionCompleted(SessionCompleted(
            sessionID: completed.id, summary: "Final reply", timestamp: timestamp
        ))

        model.applyTrackedEvent(isReplay ? .replayed(completion) : completion)

        let result = try #require(model.state.session(id: completed.id))
        #expect(result.summary == "Final reply")
        #expect(result.phase == .completed)
        #expect(result.lastCompletionAt == timestamp)
        #expect(result.attachmentState == (isReplay ? .detached : .attached))
        #expect(result.isProcessAlive == !isReplay)
        #expect(result.processNotSeenCount == (isReplay ? 7 : 0))
        #expect(result.isSessionEnded)
        #expect(result.isVisibleInIsland == (!isReplay && !isHookManaged))
    }

    @Test
    func lateRolloutCompletionCanNotifyWatchWithoutChangingLocalState() {
        let events = AppWatchEventRecorder()
        let model = AppModel(sessionPersistenceEnabled: false, watchRelay: WatchNotificationRelay(eventSink: { events.append($0) }))
        let timestamp = Date.now.addingTimeInterval(-10)
        var completed = AgentSession(id: "late-watch", title: "Codex", tool: .codex,
                                     phase: .completed, summary: "App-server completed", updatedAt: timestamp.addingTimeInterval(3))
        completed.lastActivityAt = timestamp
        model.state = SessionState(sessions: [completed])
        let late = AgentEvent.sessionCompleted(SessionCompleted(
            sessionID: completed.id, summary: "Transcript final reply", timestamp: timestamp.addingTimeInterval(2)
        ))
        model.applyTrackedEvent(late, ingress: .rollout)
        model.applyTrackedEvent(.replayed(late))
        #expect(events.completionCount == 1)
        #expect(model.state.session(id: completed.id) == completed)
    }

    @Test
    func answeringKeepsQuestionContextUntilBridgeResolution() async throws {
        let model = AppModel(sessionPersistenceEnabled: false, bridgeCommandSender: { _ in throw BridgeTransportError.responseTimedOut })
        let timestamp = Date.now
        let prompt = QuestionPrompt(title: "Choose", options: ["Yes"])
        let pending = AgentSession(
            id: "answer-context", title: "Hermes", tool: .hermes, phase: .waitingForAnswer,
            summary: prompt.title, updatedAt: timestamp, questionPrompt: prompt
        )
        model.state = SessionState(sessions: [pending])
        let task = try #require(model.answerQuestion(for: pending.id, requestID: prompt.id, answer: QuestionPromptResponse(answer: "Yes")))
        await task.value
        #expect(model.state.session(id: pending.id)?.questionPrompt == prompt)
        #expect(model.state.session(id: pending.id)?.actionableRequestAt == timestamp)
        #expect(model.actionSendError(for: pending.id) == model.lang.t("action.sendFailed"))
        #expect(model.lastActionMessage == "Failed to send bridge command: \(BridgeTransportError.responseTimedOut.localizedDescription)")
        model.applyTrackedEvent(.activityUpdated(SessionActivityUpdated(
            sessionID: pending.id, summary: "Answered: Yes", phase: .running,
            timestamp: timestamp.addingTimeInterval(1), resolvedRequestID: prompt.id,
            resolvedRequestIssuedAt: timestamp
        )))
        #expect(model.state.session(id: pending.id)?.questionPrompt == nil)
        #expect(model.state.session(id: pending.id)?.phase == .running)
        #expect(model.actionSendError(for: pending.id) == nil)
    }

    @Test(arguments: [false, true])
    func retryClearsErrorAndSuccessKeepsIdentity(isQuestion: Bool) async throws {
        let sender = ControlledActionSender()
        defer { sender.finishAll() }
        let model = AppModel(sessionPersistenceEnabled: false, bridgeCommandSender: { try await sender.send($0) })
        let pending = Self.pendingSession(isQuestion: isQuestion)
        model.state = SessionState(sessions: [pending])
        model.notchStatus = .opened
        model.notchOpenReason = .notification
        model.islandSurface = .sessionList(actionableSessionID: pending.id)

        let first = try #require(Self.sendAction(model, session: pending, isQuestion: isQuestion))
        await sender.waitForSend(0)
        try sender.finish(0, error: .notConnected)
        await first.value
        #expect(model.actionSendError(for: pending.id) != nil)
        #expect(model.notchStatus == .opened)

        let retry = try #require(Self.sendAction(model, session: pending, isQuestion: isQuestion))
        #expect(model.actionSendError(for: pending.id) == nil)
        await sender.waitForSend(1)
        try sender.finish(1)
        await retry.value
        #expect(sender.commands.count == 2)
        #expect(sender.commands.first == sender.commands.last)
        #expect(model.actionSendError(for: pending.id) == nil)
        #expect(model.state.session(id: pending.id) == pending)
        #expect(model.notchStatus == .closed)
    }

    @Test
    func disconnectedClientReportsFailureWithoutClearingApproval() async throws {
        let model = AppModel(sessionPersistenceEnabled: false)
        let pending = Self.pendingSession(isQuestion: false)
        model.state = SessionState(sessions: [pending])
        let task = try #require(model.approvePermission(for: pending.id, requestID: pending.actionableRequestID, approved: true))
        await task.value
        #expect(model.state.session(id: pending.id) == pending)
        #expect(model.actionSendError(for: pending.id) == model.lang.t("action.sendFailed"))
        #expect(model.lastActionMessage == "Failed to send bridge command: \(BridgeTransportError.notConnected.localizedDescription)")
    }

    @Test(arguments: ["retry", "replacement", "resolution"], [false, true])
    func lateFailureCannotChangeNewerActionFeedback(change: String, isQuestion: Bool) async throws {
        let sender = ControlledActionSender()
        defer { sender.finishAll() }
        let model = AppModel(sessionPersistenceEnabled: false, bridgeCommandSender: { try await sender.send($0) })
        let pending = Self.pendingSession(isQuestion: isQuestion)
        model.state = SessionState(sessions: [pending])
        let oldSend = try #require(Self.sendAction(model, session: pending, isQuestion: isQuestion))
        await sender.waitForSend(0)

        switch change {
        case "retry":
            let retry = try #require(Self.sendAction(model, session: pending, isQuestion: isQuestion))
            await sender.waitForSend(1)
            try sender.finish(1, error: .responseTimedOut)
            await retry.value
            #expect(model.actionSendError(for: pending.id) != nil)
        case "replacement":
            let replacement = Self.pendingSession(isQuestion: isQuestion)
            model.state = SessionState(sessions: [replacement])
            #expect(replacement.actionableRequestID != pending.actionableRequestID)
        default:
            model.applyTrackedEvent(.actionableStateResolved(ActionableStateResolved(
                sessionID: pending.id, summary: "Resolved", timestamp: .now,
                resolvedRequestID: pending.actionableRequestID, resolvedRequestIssuedAt: pending.actionableRequestAt
            )))
        }
        let expectedSession = model.state.session(id: pending.id)
        let expectedError = model.actionSendError(for: pending.id)
        let expectedMessage = model.lastActionMessage
        try sender.finish(0, error: .notConnected)
        await oldSend.value
        #expect(model.state.session(id: pending.id) == expectedSession)
        #expect(model.actionSendError(for: pending.id) == expectedError)
        #expect(model.lastActionMessage == expectedMessage)
    }

    private static func pendingSession(isQuestion: Bool) -> AgentSession {
        AgentSession(
            id: "send-feedback", title: "Hermes", tool: .hermes,
            phase: isQuestion ? .waitingForAnswer : .waitingForApproval,
            summary: "Waiting", updatedAt: .now,
            permissionRequest: isQuestion ? nil : PermissionRequest(title: "Approve", summary: "Tool", affectedPath: "/tmp"),
            questionPrompt: isQuestion ? QuestionPrompt(title: "Choose", options: ["Yes"]) : nil
        )
    }

    private static func sendAction(_ model: AppModel, session: AgentSession, isQuestion: Bool) -> Task<Void, Never>? {
        isQuestion
            ? model.answerQuestion(for: session.id, requestID: session.actionableRequestID, answer: QuestionPromptResponse(answer: "Yes"))
            : model.approvePermission(for: session.id, requestID: session.actionableRequestID, approved: true)
    }

    @Test(arguments: [false, true])
    func watchReceivesFirstCompletionAfterLocalCompletion(denied: Bool) {
        let events = AppWatchEventRecorder()
        let model = AppModel(sessionPersistenceEnabled: false, watchRelay: WatchNotificationRelay(eventSink: { events.append($0) }))
        let timestamp = Date.now.addingTimeInterval(-10)
        let request = PermissionRequest(title: "Approve", summary: "Tool", affectedPath: "/tmp")
        let pending = AgentSession(id: "watch-completion", title: "Codex", tool: .codex,
                                   phase: .waitingForApproval, summary: "Tool", updatedAt: timestamp,
                                   permissionRequest: request)
        model.state = SessionState(sessions: [pending])
        if denied {
            // Exercise an already completed local state independently of
            // AppModel's asynchronous permission-resolution path.
            model.state.resolvePermission(sessionID: pending.id, resolution: .deny(message: nil, interrupt: false))
        } else {
            model.applyTrackedEvent(.activityUpdated(SessionActivityUpdated(
                sessionID: pending.id, summary: "Turn completed.", phase: .completed,
                timestamp: timestamp.addingTimeInterval(1)
            )))
        }
        let completion = AgentEvent.sessionCompleted(SessionCompleted(
            sessionID: pending.id, summary: "Final result", timestamp: .now.addingTimeInterval(1)
        ))
        model.applyTrackedEvent(completion)
        model.applyTrackedEvent(.replayed(completion))
        #expect(events.completionCount == 1)
    }

    @Test(arguments: ["waitingOnApproval", "waitingOnUserInput"], [false, true])
    func appServerStatusPreservesHookIdentity(flag: String, missedHook: Bool) throws {
        let model = AppModel(sessionPersistenceEnabled: false)
        let timestamp = Date.now.addingTimeInterval(-1)
        let request = PermissionRequest(title: "Real hook", summary: "Tool", affectedPath: "/tmp")
        let pending = AgentSession(id: "hook-identity", title: "Codex", tool: .codex,
                                   phase: .waitingForApproval, summary: "Tool", updatedAt: timestamp,
                                   permissionRequest: request)
        model.state = SessionState(sessions: [pending])
        if missedHook {
            var beforeRequest = pending
            beforeRequest.permissionRequest = nil
            beforeRequest.actionableRequestAt = nil
            beforeRequest.phase = .running
            model.state = SessionState(sessions: [beforeRequest])
        }
        let status = try JSONDecoder().decode(CodexThreadStatus.self, from: Data("""
        {"type":"active","activeFlags":["\(flag)"]}
        """.utf8))
        model.codexAppServer.handleNotification(.threadStatusChanged(threadId: pending.id, status: status))
        if missedHook {
            #expect(model.state.session(id: pending.id)?.actionableRequestIsStatusPlaceholder == true)
        } else {
            #expect(model.state.session(id: pending.id) == pending)
        }
        model.applyTrackedEvent(.actionableStateResolved(ActionableStateResolved(
            sessionID: pending.id, summary: "Hook disconnected", timestamp: timestamp.addingTimeInterval(0.5),
            resolvedRequestID: request.id, resolvedRequestIssuedAt: timestamp
        )))
        #expect(model.state.session(id: pending.id)?.actionableRequestID == nil)
        #expect(model.state.session(id: pending.id)?.phase == .running)
        #expect(model.state.session(id: pending.id)?.summary == "Hook disconnected")
        #expect(model.state.session(id: pending.id)?.lastActivityAt == timestamp.addingTimeInterval(0.5))
    }
}

@MainActor
private final class ControlledActionSender {
    private(set) var commands: [BridgeCommand] = []
    private var pending: [Int: CheckedContinuation<Void, any Error>] = [:]
    private var waitingForStart: [Int: CheckedContinuation<Void, Never>] = [:]

    func send(_ command: BridgeCommand) async throws {
        let index = commands.count
        commands.append(command)
        try await withCheckedThrowingContinuation { continuation in
            pending[index] = continuation
            waitingForStart.removeValue(forKey: index)?.resume()
        }
    }

    func waitForSend(_ index: Int) async {
        guard commands.count <= index else { return }
        await withCheckedContinuation { waitingForStart[index] = $0 }
    }

    func finish(_ index: Int, error: BridgeTransportError? = nil) throws {
        let pendingContinuation = pending.removeValue(forKey: index)
        let continuation = try #require(pendingContinuation)
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume() }
    }

    func finishAll() {
        let remaining = pending.values
        pending.removeAll()
        for continuation in remaining { continuation.resume(throwing: BridgeTransportError.notConnected) }
    }
}

private final class AppWatchEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [WatchSSEEvent] = []
    func append(_ event: WatchSSEEvent) { lock.withLock { events.append(event) } }
    var completionCount: Int {
        lock.withLock { events.filter { if case .sessionCompleted = $0 { return true }; return false }.count }
    }
    var resolutionCount: Int {
        lock.withLock { events.filter { if case .actionableStateResolved = $0 { return true }; return false }.count }
    }
    var resolvedIDs: [String] {
        lock.withLock { events.compactMap { if case let .actionableStateResolved(payload) = $0 { return payload.requestID }; return nil } }
    }
}
