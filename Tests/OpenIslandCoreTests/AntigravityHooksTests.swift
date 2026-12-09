import Foundation
import Testing
@testable import OpenIslandCore

private final class PollCounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.withLock { count += 1 }
    }

    var value: Int {
        lock.withLock { count }
    }
}

struct AntigravityHooksTests {
    private let conversationID = "ec33ebf9-0cba-4100-8142-c61503f6c587"

    @Test
    func decodesAllThreeSurfacesAndNormalizesPathsAndPrompts() throws {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        let cases: [(String, AntigravitySurface, String)] = [
            ("antigravity", .desktop, AntigravityRuntime.desktopAppName),
            ("antigravity-cli", .cli, "Terminal"),
            ("antigravity-ide", .ide, AntigravityRuntime.ideAppName),
        ]

        for (directory, expectedSurface, expectedDefaultApp) in cases {
            let data = Data("""
            {
              "hookEventName": "PreInvocation",
              "conversationId": "\(conversationID.uppercased())",
              "workspacePaths": ["file:///tmp/my%20project"],
              "transcriptPath": "~/.gemini/\(directory)/brain/\(conversationID)/.system_generated/logs/transcript.jsonl",
              "lastUserInput": "<USER_REQUEST>\\nFix   the test\\n</USER_REQUEST>\\n<ADDITIONAL_METADATA>ignored</ADDITIONAL_METADATA>",
              "modelName": "gemini-4-neon",
              "invocationNum": 0,
              "initialNumSteps": 2
            }
            """.utf8)
            let payload = try #require(
                try AntigravityHookPayload.decode(from: data, homeDirectory: home)
            )
            #expect(payload.event == .preInvocation)
            #expect(payload.surface == expectedSurface)
            #expect(payload.conversationID == conversationID)
            #expect(payload.workingDirectory == "/tmp/my project")
            #expect(payload.workspaceName == "my project")
            #expect(payload.metadata?.lastUserPrompt == "Fix the test")
            #expect(payload.metadata?.modelName == "gemini-4-neon")
            #expect(payload.firstReplyStepIndex == 2)
            #expect(payload.jumpTarget.terminalApp == expectedDefaultApp)
        }
    }

    @Test
    func prefersCwdOverWorkspacePathsAndMapsTerminationReasonsCaseInsensitively() throws {
        let cases: [(String, Bool, Bool, String)] = [
            ("NO_TOOL_CALL", false, true, AntigravityRuntime.completedTurnSummary),
            ("USER_CANCELED", true, false, "Antigravity turn was canceled."),
            ("ERROR", false, false, "Antigravity stopped with an error."),
            ("error", false, false, "Antigravity stopped with an error."),
            ("MAX_INVOCATIONS", false, false, "Antigravity reached its invocation limit."),
            ("MAX_FORCED_INVOCATIONS", false, false, "Antigravity reached its invocation limit."),
            ("max_steps_exceeded", false, false, "Antigravity reached its invocation limit."),
            ("MAX_TOKEN_BUDGET_EXCEEDED", false, false, "Antigravity reached its token budget."),
            ("TERMINAL_CUSTOM_HOOK", false, false, "Antigravity was stopped by a hook."),
        ]

        for (reason, expectedCanceled, expectedCanRead, expectedSummary) in cases {
            let data = Data("""
            {
              "hookEventName": "Stop",
              "conversationId": "\(conversationID)",
              "cwd": "/tmp/preferred-cwd",
              "workspacePaths": ["/tmp/fallback-workspace"],
              "fullyIdle": true,
              "terminationReason": "\(reason)"
            }
            """.utf8)
            let payload = try #require(try AntigravityHookPayload.decode(from: data))
            #expect(payload.workingDirectory == "/tmp/preferred-cwd")
            #expect(payload.isUserCanceled == expectedCanceled)
            #expect(payload.canReadCompletedReply == expectedCanRead)
            #expect(payload.completionSummary == expectedSummary)
        }

        let withErrorText = Data("""
        {
          "hookEventName": "Stop",
          "conversationId": "\(conversationID)",
          "fullyIdle": true,
          "terminationReason": "ERROR",
          "error": "rate limit exceeded"
        }
        """.utf8)
        let errored = try #require(try AntigravityHookPayload.decode(from: withErrorText))
        #expect(!errored.canReadCompletedReply)
        #expect(errored.completionSummary == "Antigravity error: rate limit exceeded")
    }

    @Test
    func askQuestionPreToolUseSurfacesQuestionCardAndPostToolUseClearsIt() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let client = BridgeCommandClient(socketURL: socketURL)
        let askJSON = Data("""
        {
          "hookEventName": "PreToolUse",
          "conversationId": "\(conversationID)",
          "cwd": "/tmp/project",
          "transcriptPath": "~/.gemini/antigravity/brain/\(conversationID)/.system_generated/logs/transcript.jsonl",
          "toolCall": {
            "id": "call_1",
            "name": "ask_question",
            "args": {
              "questions": [
                {
                  "question": "Which target?",
                  "options": ["Desktop", "CLI"],
                  "is_multi_select": true
                }
              ]
            }
          }
        }
        """.utf8)
        let askPayload = try #require(try AntigravityHookPayload.decode(from: askJSON))
        _ = try client.send(.processAntigravityHook(askPayload))

        let sessionID = "antigravity:\(conversationID)"
        let waiting = try #require(server.sessionStateSnapshotForTests().session(id: sessionID))
        #expect(waiting.phase == .waitingForAnswer)
        #expect(waiting.questionPrompt?.title == "Which target?")
        #expect(waiting.questionPrompt?.questions.first?.multiSelect == true)
        #expect(waiting.questionPrompt?.questions.first?.options.map(\.label) == ["Desktop", "CLI", "Other"])

        let postJSON = Data("""
        {
          "hookEventName": "PostToolUse",
          "conversationId": "\(conversationID)",
          "cwd": "/tmp/project",
          "transcriptPath": "~/.gemini/antigravity/brain/\(conversationID)/.system_generated/logs/transcript.jsonl",
          "toolCall": { "id": "call_1", "name": "ask_question" }
        }
        """.utf8)
        let postPayload = try #require(try AntigravityHookPayload.decode(from: postJSON))
        _ = try client.send(.processAntigravityHook(postPayload))

        let resumed = try #require(server.sessionStateSnapshotForTests().session(id: sessionID))
        #expect(resumed.phase == .running)
        #expect(resumed.questionPrompt == nil)
        #expect(resumed.currentToolName == nil)
    }

    @Test
    func toolHookShowsProgressAndCompletionPicksUpDelayedTranscriptDeterministically() async throws {
        let fixture = try makeReplyFixture(surface: .desktop)
        defer { try? FileManager.default.removeItem(at: fixture.home) }

        let polls = PollCounterBox()
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(
            socketURL: socketURL,
            antigravityHomeDirectory: fixture.home,
            antigravityReplyPollDelays: Array(repeating: 0.05, count: 100),
            onAntigravityReplyPoll: { _ in polls.increment() }
        )
        try server.start()
        defer { server.stop() }

        let id = "antigravity:\(conversationID)"
        _ = try runHook(.preInvocation, initialNumSteps: 3, prompt: "Continue", socketURL: socketURL)
        let toolOutput = try runHook(
            .preToolUse,
            prompt: "Continue",
            toolName: "run_command",
            toolArgs: ["CommandLine": "swift test", "toolSummary": "Run unit tests"],
            socketURL: socketURL
        )
        #expect(toolOutput == "{\"decision\":\"allow\"}\n")
        let inProgress = try #require(server.sessionStateSnapshotForTests().session(id: id))
        #expect(inProgress.phase == .running)
        #expect(inProgress.currentToolName == "run_command")
        #expect(inProgress.currentCommandPreviewText == "Run unit tests")

        let postOutput = try runHook(.postToolUse, prompt: "Continue", toolName: "run_command", socketURL: socketURL)
        #expect(postOutput == "{}\n")
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.currentToolName == nil)

        _ = try runHook(.stop, fullyIdle: true, prompt: "Continue", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .completed)

        try await waitUntil { polls.value >= 1 }
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.lastAssistantMessageText == nil)

        let existing = try String(contentsOf: fixture.transcript, encoding: .utf8)
        let toolCallStep = #"{"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","step_index":4,"content":"intermediate","tool_calls":[{"name":"run_command"}]}"#
        let finalReply = #"{"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","step_index":5,"created_at":"2026-12-08T12:00:00Z","content":"Final reply.\n\n- Detail","thinking":"secret"}"#
        try (existing + #"{"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":3,"content":"<USER_REQUEST>Continue</USER_REQUEST>"}"# + "\n" + toolCallStep + "\n" + finalReply + "\n")
            .write(to: fixture.transcript, atomically: true, encoding: .utf8)

        try await waitForReply("Final reply. - Detail", sessionID: id, server: server)
        let finished = try #require(server.sessionStateSnapshotForTests().session(id: id))
        #expect(finished.completionAssistantMessageText == "Final reply.\n\n- Detail")

        _ = try runHook(.preInvocation, prompt: "Next question", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.lastAssistantMessageText == nil)
    }

    @Test
    func stopCapturesAlreadyFlushedCLIReplyImmediately() throws {
        let fixture = try makeReplyFixture(surface: .cli, fileName: "transcript_full.jsonl")
        defer { try? FileManager.default.removeItem(at: fixture.home) }

        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, antigravityHomeDirectory: fixture.home)
        try server.start()
        defer { server.stop() }

        let id = "antigravity:\(conversationID)"
        let transcriptPath = "~/.gemini/antigravity-cli/brain/\(conversationID)/.system_generated/logs/transcript_full.jsonl"
        let client = BridgeCommandClient(socketURL: socketURL)

        let pre = try #require(try AntigravityHookPayload.decode(
            from: Data("""
            {"hookEventName":"PreInvocation","conversationId":"\(conversationID)","cwd":"/tmp/project","transcriptPath":"\(transcriptPath)","lastUserInput":"Ship it","initialNumSteps":3}
            """.utf8),
            homeDirectory: fixture.home
        ))
        _ = try client.send(.processAntigravityHook(pre))

        let existing = try String(contentsOf: fixture.transcript, encoding: .utf8)
        let appended = """
        {"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":3,"content":"Ship it"}
        {"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","step_index":4,"content":"Shipped cleanly."}

        """
        try (existing + appended).write(to: fixture.transcript, atomically: true, encoding: .utf8)

        let stop = try #require(try AntigravityHookPayload.decode(
            from: Data("""
            {"hookEventName":"Stop","conversationId":"\(conversationID)","cwd":"/tmp/project","transcriptPath":"\(transcriptPath)","lastUserInput":"Ship it","fullyIdle":true,"terminationReason":"NO_TOOL_CALL"}
            """.utf8),
            homeDirectory: fixture.home
        ))
        _ = try client.send(.processAntigravityHook(stop))

        let completed = try #require(server.sessionStateSnapshotForTests().session(id: id))
        #expect(completed.phase == .completed)
        #expect(completed.antigravityMetadata?.surface == .cli)
        #expect(completed.lastAssistantMessageText == "Shipped cleanly.")
    }

    @Test
    func replyReaderRejectsSymlinksAndPathTraversal() throws {
        let fixture = try makeReplyFixture(surface: .desktop)
        defer { try? FileManager.default.removeItem(at: fixture.home) }

        let valid = AntigravityReplyReader.read(
            homeDirectory: fixture.home,
            surface: .desktop,
            conversationID: conversationID,
            expectedPrompt: "Continue",
            startedAt: nil
        )
        #expect({
            if case let .reply(r) = valid { return r.preview == "Previous reply" }
            return false
        }())

        let wrongPrompt = AntigravityReplyReader.read(
            homeDirectory: fixture.home,
            surface: .desktop,
            conversationID: conversationID,
            expectedPrompt: "Different prompt",
            startedAt: nil
        )
        #expect(wrongPrompt == .empty)

        let traversal = AntigravityReplyReader.read(
            homeDirectory: fixture.home,
            surface: .desktop,
            conversationID: "../escape",
            expectedPrompt: "Continue",
            startedAt: nil
        )
        #expect(traversal == .unreadable)

        let external = fixture.home.appendingPathComponent("external.jsonl")
        try Data(contentsOf: fixture.transcript).write(to: external)
        try FileManager.default.removeItem(at: fixture.transcript)
        try FileManager.default.createSymbolicLink(at: fixture.transcript, withDestinationURL: external)
        let symlinked = AntigravityReplyReader.read(
            homeDirectory: fixture.home,
            surface: .desktop,
            conversationID: conversationID,
            expectedPrompt: "Continue",
            startedAt: nil
        )
        #expect(symlinked == .unreadable)
    }

    @Test
    func coldBaselineDistinguishesEmptyFromUnreadableAndRejectsUnchangedBaseline() {
        let existing = AntigravityReplyReader.Reply(
            preview: "Old", body: "Old", stepIndex: 4, createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let newer = AntigravityReplyReader.Reply(
            preview: "New", body: "New", stepIndex: 6, createdAt: nil
        )

        let emptyBaseline = AntigravityReplyReader.Correlation(baseline: .empty)
        #expect(emptyBaseline.accepts(newer))

        let unreadableBaseline = AntigravityReplyReader.Correlation(baseline: .unreadable)
        #expect(!unreadableBaseline.accepts(newer))

        let replyBaseline = AntigravityReplyReader.Correlation(baseline: .reply(existing))
        #expect(!replyBaseline.accepts(existing))
        #expect(replyBaseline.accepts(newer))
    }

    @Test
    func turnCorrelationRejectsStaleStopResumesBackgroundTurnAndRecoversMissedStart() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let id = restoreCompletedCard(on: server, executionNumber: 5, prompt: "Continue")

        // Stale background Stop for the already-completed execution is rejected.
        _ = try runHook(.stop, fullyIdle: false, executionNumber: 5, prompt: "Continue", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .completed)

        // Unnumbered background Stop for a new prompt resumes the card AND sets startedAt
        // so the subsequent unnumbered idle Stop for that same prompt settles it.
        _ = try runHook(.stop, fullyIdle: false, prompt: "A different request", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .running)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.summary == AntigravityRuntime.backgroundWorkSummary)

        _ = try runHook(.stop, fullyIdle: true, prompt: "A different request", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .completed)

        // While running prompt A without activeExecutionNumber, a stale Stop for old prompt
        // is rejected, whereas a higher-execution Stop for prompt B recovers the missed start.
        _ = try runHook(.preInvocation, prompt: "Prompt A", socketURL: socketURL)
        _ = try runHook(.stop, fullyIdle: true, executionNumber: 5, prompt: "A different request", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .running)

        _ = try runHook(.stop, fullyIdle: true, executionNumber: 7, prompt: "Prompt B", socketURL: socketURL)
        let recovered = try #require(server.sessionStateSnapshotForTests().session(id: id))
        #expect(recovered.phase == .completed)
        #expect(recovered.latestUserPromptText == "Prompt B")
        #expect(recovered.antigravityMetadata?.turn?.completedExecutionNumber == 7)
    }

    @Test
    func sessionStartAndRepeatedIdenticalPromptsWithZeroExecutionCompleteCleanly() throws {
        let fixture = try makeReplyFixture(surface: .desktop)
        defer { try? FileManager.default.removeItem(at: fixture.home) }

        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, antigravityHomeDirectory: fixture.home)
        try server.start()
        defer { server.stop() }

        let id = "antigravity:\(conversationID)"

        // Turn 1: SessionStart carries the same prompt as PreInvocation and Stop(executionNum: 0).
        _ = try runHook(.sessionStart, prompt: "hi", socketURL: socketURL)
        _ = try runHook(.preInvocation, initialNumSteps: 3, prompt: "hi", socketURL: socketURL)
        try """
        {"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":3,"content":"hi"}
        {"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","step_index":4,"content":"First hello"}

        """.write(to: fixture.transcript, atomically: true, encoding: .utf8)
        _ = try runHook(.stop, fullyIdle: true, executionNumber: 0, prompt: "hi", socketURL: socketURL)

        let turn1 = try #require(server.sessionStateSnapshotForTests().session(id: id))
        #expect(turn1.phase == .completed)
        #expect(turn1.lastAssistantMessageText == "First hello")

        // Turn 2: Repeating the exact same prompt ("hi") with per-turn reset executionNum: 0.
        _ = try runHook(.preInvocation, initialNumSteps: 5, prompt: "hi", socketURL: socketURL)
        let existing = try String(contentsOf: fixture.transcript, encoding: .utf8)
        try (existing + """
        {"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":5,"content":"hi"}
        {"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","step_index":6,"content":"Second hello"}

        """).write(to: fixture.transcript, atomically: true, encoding: .utf8)
        _ = try runHook(.stop, fullyIdle: true, executionNumber: 0, prompt: "hi", socketURL: socketURL)

        let turn2 = try #require(server.sessionStateSnapshotForTests().session(id: id))
        #expect(turn2.phase == .completed)
        #expect(turn2.lastAssistantMessageText == "Second hello")
    }

    @Test
    func incompleteReadPreservesLastConfirmedReplyStepIndex() async throws {
        let fixture = try makeReplyFixture(surface: .desktop)
        defer { try? FileManager.default.removeItem(at: fixture.home) }

        let polls = PollCounterBox()
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(
            socketURL: socketURL,
            antigravityHomeDirectory: fixture.home,
            antigravityReplyPollDelays: Array(repeating: 0.05, count: 100),
            onAntigravityReplyPoll: { _ in polls.increment() }
        )
        try server.start()
        defer { server.stop() }

        let id = restoreCompletedCard(on: server, executionNumber: 5, prompt: "Continue")
        _ = try runHook(.preInvocation, initialNumSteps: 4, prompt: "Continue", socketURL: socketURL)
        _ = try runHook(.stop, fullyIdle: true, executionNumber: 6, prompt: "Continue", socketURL: socketURL)
        let firstTurn = try #require(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.turn)
        #expect(firstTurn.completedReplyStepIndex == nil)
        #expect(firstTurn.confirmedReplyStepIndex == 2)

        _ = try runHook(.preInvocation, initialNumSteps: 6, prompt: "Continue", socketURL: socketURL)
        try appendReply(in: fixture.transcript, userStep: 3, replyStep: 4, text: "Delayed turn 6 reply")
        let pollsBefore = polls.value
        _ = try runHook(.stop, fullyIdle: true, executionNumber: 7, prompt: "Continue", socketURL: socketURL)
        try await waitUntil { polls.value > pollsBefore }
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.lastAssistantMessageText == nil)

        try appendReply(in: fixture.transcript, userStep: 5, replyStep: 6, text: "Current turn 7 reply")
        try await waitForReply("Current turn 7 reply", sessionID: id, server: server)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.turn?.confirmedReplyStepIndex == 6)
    }

    @Test
    func hookBinaryEmitsPassThroughWhenBridgeUnavailableOrSkipped() throws {
        let unavailable = try runHook(.stop, fullyIdle: true, socketURL: BridgeSocketLocation.uniqueTestURL())
        #expect(unavailable == "{\"decision\":\"allow\"}\n")

        let preInvocationUnavailable = try runHook(.preInvocation, socketURL: BridgeSocketLocation.uniqueTestURL())
        #expect(preInvocationUnavailable == "{}\n")

        let skippedTool = try runHook(
            .preToolUse,
            toolName: "run_command",
            extraEnvironment: ["OPEN_ISLAND_SKIP_HOOKS": "1"],
            socketURL: BridgeSocketLocation.uniqueTestURL()
        )
        #expect(skippedTool == "{\"decision\":\"allow\"}\n")
    }

    @Test
    func installerPreservesOtherHooksRejectsHuJSONAndTracksMissingBinary() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let configDir = dir.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let hooksURL = configDir.appendingPathComponent("hooks.json")
        let source = dir.appendingPathComponent("OpenIslandHooks")
        let destination = dir.appendingPathComponent("bin/Hook's Helper")
        try Data("#!/bin/sh\n".utf8).write(to: source)

        // HuJSON comments / trailing commas are rejected untouched.
        let hujson = Data("{\n  // user comment\n  \"mine\": {},\n}\n".utf8)
        try hujson.write(to: hooksURL)
        let manager = AntigravityHookInstallationManager(configDirectory: configDir, managedHooksBinaryURL: destination)
        #expect(throws: AntigravityHookInstallerError.invalidConfiguration) {
            try manager.install(hooksBinaryURL: source)
        }
        #expect(try Data(contentsOf: hooksURL) == hujson)

        // Plain JSON with another hook definition is preserved.
        let existing = Data(#"{"my-hook":{"enabled":false,"Stop":[{"command":"my-command"}]}}"#.utf8)
        try existing.write(to: hooksURL)

        let installedStatus = try manager.install(hooksBinaryURL: source)
        #expect(installedStatus.hasManagedDefinition)
        #expect(installedStatus.managedHooksPresent)
        #expect(!installedStatus.updateAvailable)

        let installedData = try Data(contentsOf: hooksURL)
        let root = try #require(try JSONSerialization.jsonObject(with: installedData) as? [String: Any])
        #expect(root["my-hook"] != nil)
        let definition = try #require(root[AntigravityHookInstaller.managedName] as? [String: Any])
        let stop = try #require((definition["Stop"] as? [[String: Any]])?.first)
        #expect((stop["command"] as? String)?.contains("Hook'\\''s Helper") == true)
        let preTool = try #require((definition["PreToolUse"] as? [[String: Any]])?.first)
        #expect(preTool["matcher"] as? String == "*")
        let postTool = try #require((definition["PostToolUse"] as? [[String: Any]])?.first)
        #expect(postTool["matcher"] as? String == "*")

        // Removing the helper binary keeps hasManagedDefinition = true so Uninstall stays offered.
        try FileManager.default.removeItem(at: destination)
        let missingBinaryStatus = try manager.status()
        #expect(missingBinaryStatus.hasManagedDefinition)
        #expect(!missingBinaryStatus.managedHooksPresent)
        #expect(missingBinaryStatus.updateAvailable)

        // Uninstall works even with the helper binary missing and preserves my-hook.
        let removedStatus = try manager.uninstall()
        #expect(!removedStatus.hasManagedDefinition)
        #expect(!removedStatus.managedHooksPresent)
        let restored = try #require(try JSONSerialization.jsonObject(with: try Data(contentsOf: hooksURL)) as? [String: Any])
        let original = try #require(try JSONSerialization.jsonObject(with: existing) as? [String: Any])
        #expect(NSDictionary(dictionary: restored).isEqual(to: original))
    }

    @Test
    func installerRefusesCustomizedManagedNameAndAtomicUpdatePreservesOldBinary() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let configDir = dir.appendingPathComponent("config", isDirectory: true)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let hooksURL = configDir.appendingPathComponent("hooks.json")
        let source = dir.appendingPathComponent("source")
        let installed = dir.appendingPathComponent("installed")
        try Data("v1".utf8).write(to: source)
        let manager = AntigravityHookInstallationManager(configDirectory: configDir, managedHooksBinaryURL: installed)

        let custom = Data("""
        {"\(AntigravityHookInstaller.managedName)":{"Stop":[{"command":"user-owned"}]}}
        """.utf8)
        try custom.write(to: hooksURL)
        #expect(throws: AntigravityHookInstallerError.conflictingDefinition) {
            try manager.install(hooksBinaryURL: source)
        }
        #expect(throws: AntigravityHookInstallerError.conflictingDefinition) {
            try manager.uninstall()
        }
        #expect(try Data(contentsOf: hooksURL) == custom)

        try FileManager.default.removeItem(at: hooksURL)
        #expect(try !manager.updateIfNeeded(hooksBinaryURL: source))
        _ = try manager.install(hooksBinaryURL: source)

        #expect(throws: (any Error).self) {
            try manager.updateIfNeeded(hooksBinaryURL: dir.appendingPathComponent("missing"))
        }
        #expect(try Data(contentsOf: installed) == Data("v1".utf8))

        try Data("v2".utf8).write(to: source)
        #expect(try manager.updateIfNeeded(hooksBinaryURL: source))
        #expect(try Data(contentsOf: installed) == Data("v2".utf8))
        #expect(try !manager.updateIfNeeded(hooksBinaryURL: source))
    }

    // MARK: - Helpers

    private func restoreCompletedCard(
        on server: BridgeServer,
        executionNumber: Int,
        prompt: String
    ) -> String {
        let id = "antigravity:\(conversationID)"
        let oldTime = Date(timeIntervalSince1970: 1_700_000_002)
        var metadata = AntigravitySessionMetadata(
            surface: .desktop,
            lastUserPrompt: prompt,
            lastAssistantMessage: "Previous reply"
        )
        metadata.turn = AntigravityTurnState(
            completedAt: oldTime,
            completedExecutionNumber: executionNumber,
            completedReplyStepIndex: 2
        )
        let snapshot = AgentSession(
            id: id,
            title: "project",
            tool: .antigravity,
            origin: .live,
            phase: .completed,
            summary: AntigravityRuntime.completedTurnSummary,
            updatedAt: oldTime,
            antigravityMetadata: metadata
        )
        server.updateStateSnapshot(SessionState(sessions: [AntigravitySessionRegistry.restorableSession(snapshot)]))
        return id
    }

    private func makeReplyFixture(
        surface: AntigravitySurface,
        fileName: String = "transcript.jsonl"
    ) throws -> (home: URL, transcript: URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let dataDir = AntigravityRuntime.dataDirectory(for: surface, home: home)
        let transcript = dataDir.appendingPathComponent(
            "brain/\(conversationID)/.system_generated/logs/\(fileName)"
        )
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        let previous = """
        {"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":1,"content":"Continue"}
        {"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","step_index":2,"created_at":"2023-11-14T22:13:20Z","content":"Previous reply"}

        """
        try previous.write(to: transcript, atomically: true, encoding: .utf8)
        return (home, transcript)
    }

    private func appendReply(in transcript: URL, userStep: Int, replyStep: Int, text: String) throws {
        let previous = try String(contentsOf: transcript, encoding: .utf8)
        let next = """
        {"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":\(userStep),"content":"Continue"}
        {"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","step_index":\(replyStep),"content":"\(text)"}

        """
        try (previous + next).write(to: transcript, atomically: true, encoding: .utf8)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date.now.addingTimeInterval(4)
        while !condition(), Date.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(condition())
    }

    private func waitForReply(_ reply: String, sessionID: String, server: BridgeServer) async throws {
        try await waitUntil {
            server.sessionStateSnapshotForTests().session(id: sessionID)?.lastAssistantMessageText == reply
        }
    }

    private func runHook(
        _ event: AntigravityHookEvent,
        fullyIdle: Bool? = nil,
        executionNumber: Int? = nil,
        initialNumSteps: Int? = nil,
        terminationReason: String = "NO_TOOL_CALL",
        prompt: String? = nil,
        modelName: String? = nil,
        toolName: String? = nil,
        toolArgs: [String: Any] = [:],
        workspacePath: String = "/tmp/project",
        extraEnvironment: [String: String] = [:],
        socketURL: URL
    ) throws -> String {
        var fixture: [String: Any] = [
            "hookEventName": event.rawValue,
            "conversationId": conversationID,
            "cwd": workspacePath,
            "workspacePaths": [workspacePath],
            "transcriptPath": "~/.gemini/antigravity/brain/\(conversationID)/.system_generated/logs/transcript.jsonl",
        ]
        fixture["executionNum"] = executionNumber
        fixture["initialNumSteps"] = initialNumSteps
        fixture["lastUserInput"] = prompt
        fixture["modelName"] = modelName
        if let toolName {
            fixture["toolCall"] = ["name": toolName, "args": toolArgs]
        }
        if let fullyIdle {
            fixture["fullyIdle"] = fullyIdle
            fixture["terminationReason"] = terminationReason
        }

        let process = Process()
        process.executableURL = ProcessInfo.processInfo.environment["OPEN_ISLAND_HOOKS_BINARY"]
            .map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: ".build/debug/OpenIslandHooks")
        process.arguments = ["--source", "antigravity", "--event", event.rawValue]
        var env = ["OPEN_ISLAND_SOCKET_PATH": socketURL.path]
        for (k, v) in extraEnvironment { env[k] = v }
        process.environment = env

        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        let data = try JSONSerialization.data(withJSONObject: fixture)
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: data)
        try stdin.fileHandleForWriting.close()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return String(decoding: output, as: UTF8.self)
    }

    @Test
    func ownsDefinitionRejectsChainedCommandsAndCustomTimeouts() {
        let baseCommand = AntigravityHookInstaller.hookCommand(
            for: "/Users/test/Library/Application Support/OpenIsland/bin/OpenIslandHooks",
            event: .stop
        )
        let valid: [String: Any] = [
            "enabled": true,
            "Stop": [["type": "command", "command": baseCommand, "timeout": 5]],
        ]
        #expect(AntigravityHookInstaller.ownsDefinition(valid))

        let chained: [String: Any] = [
            "enabled": true,
            "Stop": [["type": "command", "command": "\(baseCommand) && say done", "timeout": 5]],
        ]
        #expect(!AntigravityHookInstaller.ownsDefinition(chained))

        let customTimeout: [String: Any] = [
            "enabled": true,
            "Stop": [["type": "command", "command": baseCommand, "timeout": 15]],
        ]
        #expect(!AntigravityHookInstaller.ownsDefinition(customTimeout))
    }

    @Test
    func missingTranscriptReturnsEmptyForColdStartRecovery() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let result = AntigravityReplyReader.read(
            homeDirectory: home,
            surface: .desktop,
            conversationID: "conv-not-flushed-yet",
            expectedPrompt: "Hello",
            startedAt: nil
        )
        #expect(result == .empty)
    }
}
