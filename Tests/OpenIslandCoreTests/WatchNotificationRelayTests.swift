import Foundation
import Testing
@testable import OpenIslandCore

/// Pins the multi-pending cleanup contract for `WatchNotificationRelay`.
/// `removePendingRequestBySession` (the previous implementation) only ever
/// removed the first matching entry; concurrent permission/question prompts
/// for one session left every later entry pinned in `pendingRequests` and
/// the watch SSE stream stuck on stale "actionable" badges.
struct WatchNotificationRelayTests {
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

private final class WatchEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [WatchSSEEvent] = []
    func append(_ event: WatchSSEEvent) { lock.withLock { events.append(event) } }
    var completionCount: Int {
        lock.withLock { events.filter { if case .sessionCompleted = $0 { return true }; return false }.count }
    }
    var resolvedIDs: [String] {
        lock.withLock { events.compactMap { if case let .actionableStateResolved(payload) = $0 { return payload.requestID }; return nil } }
    }
}
