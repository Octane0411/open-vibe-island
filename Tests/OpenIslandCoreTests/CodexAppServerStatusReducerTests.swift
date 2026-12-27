import Foundation
import Testing
@testable import OpenIslandCore

struct CodexAppServerStatusReducerTests {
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
            previousID = session.actionableRequestID
        }
    }

    @Test(arguments: ["waitingOnApproval", "waitingOnUserInput"], [false, true])
    func resolutionClearsPlaceholderEvenWhenHookRequestWasMissed(flag: String, staleResolution: Bool) throws {
        let start = Date(timeIntervalSince1970: 10_000)
        var state = SessionState(sessions: [AgentSession(id: "thread", title: "Codex", tool: .codex,
                                                       phase: .running, summary: "Working", updatedAt: start)])
        for event in CodexAppServerStatusReducer.events(
            threadID: "thread", status: CodexThreadStatus(type: .active, activeFlags: [flag]),
            session: state.session(id: "thread"), at: start.addingTimeInterval(2)
        ) { state.apply(event) }
        let placeholder = try #require(state.session(id: "thread"))
        #expect(placeholder.actionableRequestIsStatusPlaceholder)
        // Provenance must survive the snapshot's transport codec as well.
        let encoded = try BridgeCodec.encodeLine(.event(.sessionContextRestored(SessionContextRestored(session: placeholder))))
        var buffer = encoded
        var cursor = 0
        var receiver = SessionState()
        for envelope in try BridgeCodec.decodeLines(from: &buffer, scanCursor: &cursor) {
            if case let .event(event) = envelope { receiver.apply(event) }
        }
        #expect(receiver.session(id: "thread")?.actionableRequestIsStatusPlaceholder == true)
        receiver.apply(.replayed(.actionableStateResolved(ActionableStateResolved(
            sessionID: "thread", summary: "Hook disconnected",
            timestamp: start.addingTimeInterval(staleResolution ? 1 : 3),
            resolvedRequestID: UUID(), resolvedRequestIssuedAt: start
        ))))
        #expect(receiver.session(id: "thread")?.phase == (staleResolution ? placeholder.phase : .running))
        #expect((receiver.session(id: "thread")?.actionableRequestID != nil) == staleResolution)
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
    }
}
