import Foundation
import Testing
@testable import OpenIslandApp
import OpenIslandCore

@MainActor
@Suite(.serialized)
struct BridgeEventIntegrationTests {
    @Test(arguments: [false, true], [false, true])
    func approvalKeepsIdentityUntilBridgeCleanup(approved: Bool, usesAction: Bool) {
        let events = AppWatchEventRecorder()
        let model = AppModel(watchRelay: WatchNotificationRelay(eventSink: { events.append($0) }))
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

        if usesAction {
            model.approvePermission(for: "approval-context", action: approved ? .allowOnce : .deny)
        } else {
            model.approvePermission(for: "approval-context", approved: approved)
        }
        // Sending alone must not erase identity, even without a connection.
        #expect(model.state.session(id: "approval-context") == pending)
        #expect(events.resolutionCount == 0)
        model.applyTrackedEvent(.actionableStateResolved(ActionableStateResolved(
            sessionID: "approval-context", summary: "Permission request is no longer active.",
            timestamp: .now, resolvedRequestID: request.id, resolvedRequestIssuedAt: timestamp
        )))
        #expect(model.state.session(id: "approval-context")?.actionableRequestID == nil)
        #expect(events.resolutionCount == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func completionMonitoringDistinguishesReplayFromLiveEvents(isReplay: Bool, isHookManaged: Bool) throws {
        let model = AppModel()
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
        let model = AppModel(watchRelay: WatchNotificationRelay(eventSink: { events.append($0) }))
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
    func answeringKeepsQuestionContextUntilBridgeResolution() {
        let model = AppModel()
        let timestamp = Date.now
        let prompt = QuestionPrompt(title: "Choose", options: ["Yes"])
        let pending = AgentSession(
            id: "answer-context", title: "Hermes", tool: .hermes, phase: .waitingForAnswer,
            summary: prompt.title, updatedAt: timestamp, questionPrompt: prompt
        )
        model.state = SessionState(sessions: [pending])
        model.answerQuestion(for: pending.id, answer: QuestionPromptResponse(answer: "Yes"))
        #expect(model.state.session(id: pending.id)?.questionPrompt == prompt)
        #expect(model.state.session(id: pending.id)?.actionableRequestAt == timestamp)
        model.applyTrackedEvent(.activityUpdated(SessionActivityUpdated(
            sessionID: pending.id, summary: "Answered: Yes", phase: .running,
            timestamp: timestamp.addingTimeInterval(1), resolvedRequestID: prompt.id,
            resolvedRequestIssuedAt: timestamp
        )))
        #expect(model.state.session(id: pending.id)?.questionPrompt == nil)
        #expect(model.state.session(id: pending.id)?.phase == .running)
    }

    @Test(arguments: [false, true])
    func watchReceivesFirstCompletionAfterLocalCompletion(denied: Bool) {
        let events = AppWatchEventRecorder()
        let model = AppModel(watchRelay: WatchNotificationRelay(eventSink: { events.append($0) }))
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
        let model = AppModel()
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
            sessionID: pending.id, summary: "Hook disconnected", timestamp: .now,
            resolvedRequestID: request.id, resolvedRequestIssuedAt: timestamp
        )))
        #expect(model.state.session(id: pending.id)?.actionableRequestID == nil)
        #expect(model.state.session(id: pending.id)?.phase == .running)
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
}
