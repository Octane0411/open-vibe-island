import Foundation
import Testing
@testable import OpenIslandCore

struct CodexAppServerStatusReducerTests {
    @Test
    func actualBoundaryAfterAnOlderIdleCanReopenAttachedIdentity() {
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "idle-before-start", title: "Codex", tool: .codex,
            phase: .completed, summary: "A done", updatedAt: start)
        session.completionEvidence = SessionCompletionEvidence(activity: nil, codexTurnID: "A", codexTurnCompletedAt: start)
        var state = SessionState(sessions: [session])
        let attached = state.identifyCodexTurn(sessionID: session.id, turnID: "B", replacing: session)
        #expect(attached)
        for event in CodexAppServerStatusReducer.events(threadID: session.id, status: CodexThreadStatus(type: .idle, activeFlags: []),
            session: state.session(id: session.id), at: start.addingTimeInterval(1)) { state.apply(event) }
        let boundary = SessionActivityUpdated(sessionID: session.id, summary: "B begins after that idle", phase: .running,
            timestamp: start.addingTimeInterval(3), codexTurnID: "B", startsNewTurn: true, codexTurnStartedAt: start.addingTimeInterval(2))
        #expect(state.acceptsRolloutActivity(boundary))
        state.apply(.activityUpdated(boundary))
        #expect(state.session(id: session.id)?.phase == .running)
    }

    @Test(arguments: ["running", "idle", "turn-start"])
    func staleStatusCannotResolveANewerPlaceholder(kind: String) {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "new-placeholder", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        for event in CodexAppServerStatusReducer.events(threadID: "new-placeholder",
            status: CodexThreadStatus(type: .active, activeFlags: ["waitingOnApproval"]),
            session: state.session(id: "new-placeholder"), at: start.addingTimeInterval(2)) { state.apply(event) }
        let pending = state.session(id: "new-placeholder")
        let staleAt = start.addingTimeInterval(1)
        let events = kind == "turn-start"
            ? CodexAppServerStatusReducer.resumedEvents(threadID: "new-placeholder", session: pending, at: staleAt, turnID: "old")
            : CodexAppServerStatusReducer.events(threadID: "new-placeholder",
                status: CodexThreadStatus(type: kind == "idle" ? .idle : .active, activeFlags: []), session: pending, at: staleAt)
        #expect(events.isEmpty)
        for event in events { state.apply(event) }
        #expect(state.session(id: "new-placeholder") == pending)
    }

    @Test(arguments: ["waitingOnApproval", "waitingOnUserInput"], [-1.0, 0.0, 1.0])
    func waitingStatusCannotCrossANewerCompletion(flag: String, offset: Double) {
        let completedAt = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "waiting-order", title: "Codex", tool: .codex,
            phase: .completed, summary: "Done", updatedAt: completedAt)
        session.updatedAt = completedAt.addingTimeInterval(5)
        var state = SessionState(sessions: [session])
        let events = CodexAppServerStatusReducer.events(threadID: session.id,
            status: CodexThreadStatus(type: .active, activeFlags: [flag]), session: session, at: completedAt.addingTimeInterval(offset))
        for event in events { state.apply(event) }
        if offset <= 0 { #expect(state.session(id: session.id) == session) }
        else {
            #expect(state.session(id: session.id)?.phase.requiresAttention == true)
            #expect(state.session(id: session.id)?.updatedAt == session.updatedAt)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func attachedTurnCanRunAndCompleteWithoutStatusRepair(statusCompletesFirst: Bool, appliesBoundary: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "attached-next", title: "Codex", tool: .codex, phase: .completed, summary: "A done", updatedAt: start)
        session.completionEvidence = SessionCompletionEvidence(activity: nil, codexTurnID: "A", codexTurnCompletedAt: start)
        var state = SessionState(sessions: [session])
        let attached = state.identifyCodexTurn(sessionID: session.id, turnID: "B", replacing: session)
        #expect(attached)
        let persisted = try JSONDecoder().decode(CodexTrackedSessionRecord.self, from: JSONEncoder().encode(CodexTrackedSessionRecord(session: try #require(state.session(id: session.id)))))
        state = SessionState(sessions: [persisted.session])
        let boundary = SessionActivityUpdated(sessionID: session.id, summary: "B working", phase: .running,
            timestamp: start.addingTimeInterval(1), codexTurnID: "B", startsNewTurn: true)
        if statusCompletesFirst {
            for event in CodexAppServerStatusReducer.events(threadID: session.id, status: CodexThreadStatus(type: .idle, activeFlags: []),
                session: state.session(id: session.id), at: start.addingTimeInterval(1)) { state.apply(event) }
            #expect(!state.acceptsRolloutActivity(boundary))
        } else {
            #expect(state.acceptsRolloutActivity(boundary))
            if appliesBoundary {
                state.apply(.activityUpdated(boundary))
                #expect(state.session(id: session.id)?.phase == .running)
            }
        }
        let completed = SessionCompleted(sessionID: session.id, summary: "B done", timestamp: start.addingTimeInterval(2), codexTurnID: "B")
        #expect(state.isNewCompletion(completed) == !statusCompletesFirst)
        state.apply(.sessionCompleted(completed))
        #expect(state.session(id: session.id)?.phase == .completed)
        var duplicateBoundary = boundary
        duplicateBoundary.timestamp = start.addingTimeInterval(3)
        #expect(!state.acceptsRolloutActivity(duplicateBoundary))
        #expect(!state.isNewCompletion(completed))
    }

    @Test(arguments: [SessionPhase.completed, .waitingForApproval, .waitingForAnswer])
    func attachmentIdentifiesCurrentTurnWithoutReplacingControls(phase: SessionPhase) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var session = AgentSession(id: "attached", title: "Codex", tool: .codex, attachmentState: .detached,
            phase: phase, summary: "Current presentation", updatedAt: start,
            permissionRequest: phase == .waitingForApproval ? PermissionRequest(title: "Approve", summary: "Tool", affectedPath: "") : nil,
            questionPrompt: phase == .waitingForAnswer ? QuestionPrompt(title: "Choose", options: []) : nil)
        session.lastCompletionAt = start
        session.completionEvidence = SessionCompletionEvidence(activity: start.addingTimeInterval(-1), codexTurnID: "A", codexTurnCompletedAt: start)
        var state = SessionState(sessions: [session])
        let identified = state.identifyCodexTurn(sessionID: session.id, turnID: "B", replacing: session)
        #expect(identified)
        let attached = try #require(state.session(id: session.id))
        #expect(attached.completionEvidence?.codexTurnID == "B")
        #expect(attached.completionEvidence?.activity == nil)
        #expect(attached.completionEvidence?.codexTurnStartedAt == nil)
        #expect(attached.phase == session.phase)
        #expect(attached.permissionRequest == session.permissionRequest)
        #expect(attached.questionPrompt == session.questionPrompt)
        #expect(attached.attachmentState == session.attachmentState)
        #expect(attached.isProcessAlive == session.isProcessAlive)
        #expect(attached.updatedAt == session.updatedAt)
        #expect(attached.lastActivityAt == session.lastActivityAt)
        #expect(attached.lastCompletionAt == session.lastCompletionAt)
        #expect(attached.actionableRequestAt == session.actionableRequestAt)
        #expect(!state.accepts(.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "Old", timestamp: start.addingTimeInterval(2), codexTurnID: "A"))))
        #expect(state.accepts(.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "Current", timestamp: start.addingTimeInterval(2), codexTurnID: "B"))))
        let replaced = state.identifyCodexTurn(sessionID: session.id, turnID: "C", replacing: session)
        #expect(!replaced)
        #expect(state.session(id: session.id) == attached)
    }

    @Test(arguments: [false, true])
    func changedWaitingKindReplacesOnlyAStatusPlaceholder(permissionFirst: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "thread", title: "Codex", tool: .codex,
                                                       phase: .running, summary: "Working", updatedAt: start)])
        let flags = permissionFirst ? ["waitingOnApproval", "waitingOnUserInput"] : ["waitingOnUserInput", "waitingOnApproval"]
        var previousID: UUID?
        for (index, flag) in flags.enumerated() {
            let events = CodexAppServerStatusReducer.events(
                threadID: "thread", status: CodexThreadStatus(type: .active, activeFlags: [flag]),
                session: state.session(id: "thread"), at: start.addingTimeInterval(Double(index))
            )
            if let previousID {
                guard case let .actionableStateResolved(resolved) = events.first else {
                    Issue.record("The previous placeholder must be resolved before its replacement")
                    return
                }
                #expect(resolved.resolvedRequestID == previousID)
            }
            for event in events { state.apply(event) }
            let session = try #require(state.session(id: "thread"))
            #expect(session.actionableRequestIsStatusPlaceholder)
            #expect(session.actionableRequestID != previousID)
            #expect(session.phase == (flag == "waitingOnApproval" ? .waitingForApproval : .waitingForAnswer))
            #expect(session.lastActivityAt == start)
            previousID = session.actionableRequestID
        }
    }

    @Test(arguments: ["waitingOnApproval", "waitingOnUserInput"], [-1.0, 1.0, 3.0])
    func resolutionClearsPlaceholderEvenWhenHookRequestWasMissed(flag: String, cleanupOffset: Double) throws {
        for initialPhase in [SessionPhase.running, .completed] {
            for isReplay in [false, true] {
                let start = Date(timeIntervalSince1970: 10_000)
                var state = SessionState(sessions: [AgentSession(
                    id: "thread", title: "Codex", tool: .codex,
                    phase: initialPhase, summary: "Working", updatedAt: start
                )])
                for event in CodexAppServerStatusReducer.events(
                    threadID: "thread", status: CodexThreadStatus(type: .active, activeFlags: [flag]),
                    session: state.session(id: "thread"), at: start.addingTimeInterval(2)
                ) { state.apply(event) }
                let placeholder = try #require(state.session(id: "thread"))
                #expect(placeholder.actionableRequestIsStatusPlaceholder)
                #expect(placeholder.lastActivityAt == (initialPhase == .running ? start : nil))
                // Provenance and absent clocks must survive the transport codec.
                var buffer = try BridgeCodec.encodeLine(.event(.sessionContextRestored(SessionContextRestored(session: placeholder))))
                var cursor = 0
                var receiver = SessionState()
                for envelope in try BridgeCodec.decodeLines(from: &buffer, scanCursor: &cursor) {
                    if case let .event(event) = envelope { receiver.apply(event) }
                }
                #expect(receiver.session(id: "thread")?.actionableRequestIsStatusPlaceholder == true)
                #expect(receiver.session(id: "thread")?.lastActivityAt == placeholder.lastActivityAt)
                let cleanup = AgentEvent.actionableStateResolved(ActionableStateResolved(
                    sessionID: "thread", summary: "Hook disconnected",
                    timestamp: start.addingTimeInterval(cleanupOffset),
                    // The missed hook belongs after the previous completion.
                    // Equal clocks with a later waiting hint are ambiguous and
                    // are covered by the conservative-cleanup regressions.
                    resolvedRequestID: UUID(), resolvedRequestIssuedAt: start.addingTimeInterval(0.5)
                ))
                receiver.apply(isReplay ? .replayed(cleanup) : cleanup)
                let staleResolution = cleanupOffset < 0
                #expect(receiver.session(id: "thread")?.phase == (staleResolution ? placeholder.phase : .running))
                #expect((receiver.session(id: "thread")?.actionableRequestID != nil) == staleResolution)
                #expect(receiver.session(id: "thread")?.updatedAt == start.addingTimeInterval(max(2, cleanupOffset)))
                if !staleResolution {
                    #expect(receiver.session(id: "thread")?.summary == "Hook disconnected")
                    #expect(receiver.session(id: "thread")?.lastActivityAt == start.addingTimeInterval(cleanupOffset))
                }
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func statusCannotReplaceHookRequestOrPreventItsResolution(isQuestion: Bool, placeholderFirst: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(
            id: "thread", title: "Codex", tool: .codex, phase: .running,
            summary: "Working", updatedAt: start
        )])
        let waiting = CodexThreadStatus(type: .active, activeFlags: ["waitingOnApproval"])
        if placeholderFirst {
            for event in CodexAppServerStatusReducer.events(threadID: "thread", status: waiting, session: state.session(id: "thread"), at: start.addingTimeInterval(2)) {
                state.apply(event)
            }
        }
        let issuedAt = start.addingTimeInterval(1)
        let id = UUID()
        let hook: AgentEvent = isQuestion
            ? .questionAsked(QuestionAsked(sessionID: "thread", prompt: QuestionPrompt(id: id, title: "Real question", options: ["Yes"]), timestamp: issuedAt))
            : .permissionRequested(PermissionRequested(sessionID: "thread", request: PermissionRequest(id: id, title: "Real permission", summary: "Tool", affectedPath: "/tmp"), timestamp: issuedAt))
        state.apply(hook)
        let pending = state
        for flag in ["waitingOnApproval", "waitingOnUserInput"] {
            let events = CodexAppServerStatusReducer.events(
                threadID: "thread", status: CodexThreadStatus(type: .active, activeFlags: [flag]),
                session: state.session(id: "thread"), at: start.addingTimeInterval(2)
            )
            #expect(events.isEmpty)
            for event in events { state.apply(event) }
        }
        #expect(state == pending)
        for event in CodexAppServerStatusReducer.events(
            threadID: "thread", status: CodexThreadStatus(type: .active, activeFlags: []),
            session: state.session(id: "thread"), at: start.addingTimeInterval(3)
        ) { state.apply(event) }
        #expect(state.session(id: "thread")?.actionableRequestID == id)
        #expect(state.session(id: "thread")?.actionableRequestAt == issuedAt)
        state.apply(.actionableStateResolved(ActionableStateResolved(
            sessionID: "thread", summary: "Hook disconnected", timestamp: start.addingTimeInterval(4),
            resolvedRequestID: id, resolvedRequestIssuedAt: issuedAt
        )))
        #expect(state.session(id: "thread")?.actionableRequestID == nil)
        #expect(state.session(id: "thread")?.phase == .running)
    }

    @Test(arguments: ["waitingOnApproval", "waitingOnUserInput"], [false, true])
    func repeatedStatusKeepsPlaceholderIdentityAndRunningClearsIt(flag: String, turnStarted: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(
            id: "thread", title: "Codex", tool: .codex, phase: .running,
            summary: "Working", updatedAt: start
        )])
        let status = CodexThreadStatus(type: .active, activeFlags: [flag])
        for event in CodexAppServerStatusReducer.events(threadID: "thread", status: status, session: state.session(id: "thread"), at: start) {
            state.apply(event)
        }
        let id = try #require(state.session(id: "thread")?.actionableRequestID)
        let repeated = CodexAppServerStatusReducer.events(threadID: "thread", status: status, session: state.session(id: "thread"), at: start.addingTimeInterval(1))
        #expect(repeated.isEmpty)
        #expect(state.session(id: "thread")?.actionableRequestID == id)
        let resumed = turnStarted
            ? CodexAppServerStatusReducer.resumedEvents(threadID: "thread", session: state.session(id: "thread"), at: start.addingTimeInterval(2))
            : CodexAppServerStatusReducer.events(threadID: "thread", status: CodexThreadStatus(type: .active, activeFlags: []), session: state.session(id: "thread"), at: start.addingTimeInterval(2))
        for event in resumed { state.apply(event) }
        #expect(state.session(id: "thread")?.actionableRequestID == nil)
        #expect(state.session(id: "thread")?.phase == .running)
        #expect(state.session(id: "thread")?.lastActivityAt == start.addingTimeInterval(2))
    }
}
