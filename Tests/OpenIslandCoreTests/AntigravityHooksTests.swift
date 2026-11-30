import Foundation
import Testing
@testable import OpenIslandCore

struct AntigravityHooksTests {
    private let conversationID = "ec33ebf9-0cba-4100-8142-c61503f6c587"

    @Test
    func sharedConfigurationOnlyRoutesStandaloneDesktopEvents() throws {
        let home = URL(fileURLWithPath: "/Users/example")
        for directory in ["antigravity", "antigravity-cli", "antigravity-ide"] {
            let data = Data("""
            {"conversationId":"\(conversationID)","workspacePaths":["file:///tmp/my%20project"],
             "transcriptPath":"~/.gemini/\(directory)/brain/example/logs/transcript.jsonl"}
            """.utf8)
            let payload = try AntigravityHookPayload.decodeDesktopEvent(
                .preInvocation,
                from: data,
                bundleIdentifier: AntigravityDesktop.bundleIdentifier,
                homeDirectory: home
            )
            #expect((payload != nil) == (directory == "antigravity"))
            if let payload {
                #expect(payload.workspaceName == "my project")
                #expect(payload.workingDirectory == "/tmp/my project")
                #expect(payload.jumpTarget.terminalApp == "Antigravity.app")
            }
        }
    }

    @Test
    func toolHookShowsProgressAndCompletionPicksUpADelayedTranscript() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let desktop = AntigravityDesktop.dataDirectory(home: home)
        let transcript = desktop.appendingPathComponent(
            "brain/\(conversationID)/.system_generated/logs/transcript.jsonl"
        )
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Same prompt as a previous turn. Time correlation must reject the old reply.
        let oldInput = #"{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>Find games</USER_REQUEST>"}"#
        let oldReply = #"{"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","created_at":"2000-01-01T00:00:00Z","content":"previous reply"}"#
        let previous = [oldInput, oldReply].joined(separator: "\n") + "\n"
        try previous.write(to: transcript, atomically: true, encoding: .utf8)

        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, antigravityDesktopDirectory: desktop)
        try server.start()
        defer { server.stop() }

        let id = "antigravity:\(conversationID)"
        _ = try runHook(.preInvocation, initialNumSteps: 3, prompt: "Find games", socketURL: socketURL)
        let toolOutput = try runHook(
            .preToolUse, prompt: "Find games", toolName: "search_web",
            query: "popular  co-op games", socketURL: socketURL
        )
        #expect(toolOutput == "{\"decision\":\"allow\"}\n")
        let inProgress = try #require(server.sessionStateSnapshotForTests().session(id: id))
        #expect(inProgress.phase == .running)
        #expect(inProgress.antigravityMetadata?.recentToolNames == ["search_web"])
        #expect(inProgress.antigravityMetadata?.recentToolDetail == "popular co-op games")

        _ = try runHook(.preInvocation, socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.recentToolDetail == "popular co-op games")
        _ = try runHook(.stop, fullyIdle: true, prompt: "Find games", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .completed)
        try await Task.sleep(for: .milliseconds(350))
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.replyPreview == nil)

        let query = #"{"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","content":"intermediate","tool_calls":[{"name":"search_web"}]}"#
        let toolOutputRow = #"{"type":"GENERIC","source":"MODEL","status":"DONE","content":"tool output"}"#
        let finalData = try JSONSerialization.data(withJSONObject: [
            "type": "PLANNER_RESPONSE",
            "source": "MODEL",
            "status": "DONE",
            "created_at": ISO8601DateFormatter().string(from: .now),
            "step_index": 5,
            "content": "Final reply.\nMore detail.",
            "thinking": "internal thought",
        ])
        let final = String(decoding: finalData, as: UTF8.self)
        let current = [oldInput, query, toolOutputRow, final].joined(separator: "\n") + "\n"
        try (previous + current).write(to: transcript, atomically: true, encoding: .utf8)

        let deadline = Date.now.addingTimeInterval(4)
        while server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.replyPreview == nil,
              Date.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let finished = try #require(server.sessionStateSnapshotForTests().session(id: id))
        #expect(finished.phase == .completed)
        #expect(finished.antigravityMetadata?.replyPreview == "Final reply. More detail.")
        #expect(finished.antigravityMetadata?.recentToolNames == nil)

        _ = try runHook(.preInvocation, prompt: "Next question", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.replyPreview == nil)
    }

    @Test
    func replyReaderUsesTheNewestTurnAndDoesNotFollowSymlinks() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let desktop = AntigravityDesktop.dataDirectory(home: home)
        let transcript = desktop.appendingPathComponent(
            "brain/\(conversationID)/.system_generated/logs/transcript.jsonl"
        )
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        let user = #"{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"<USER_REQUEST>current turn</USER_REQUEST>"}"#
        let replyRow = #"{"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","content":"finished reply"}"#
        let text = [user, replyRow].joined(separator: "\n") + "\n"
        let id = try #require(UUID(uuidString: conversationID))
        try text.write(to: transcript, atomically: true, encoding: .utf8)
        func reading(prompt: String) -> String? {
            AntigravityReplyReader.reply(
                desktopDirectory: desktop, conversationID: id, expectedPrompt: prompt, startedAt: nil
            )?.text
        }
        #expect(reading(prompt: "current turn") == "finished reply")
        #expect(reading(prompt: "another question") == nil)

        let nextUser = #"{"type":"USER_INPUT","source":"USER_EXPLICIT","content":"next turn"}"#
        try (text + nextUser + "\n").write(to: transcript, atomically: true, encoding: .utf8)
        #expect(reading(prompt: "next turn") == nil)
        #expect(reading(prompt: "current turn") == nil)

        let external = home.appendingPathComponent("unrelated.jsonl")
        try text.write(to: external, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: transcript)
        try FileManager.default.createSymbolicLink(at: transcript, withDestinationURL: external)
        #expect(reading(prompt: "current turn") == nil)
    }

    @Test
    func realHookBinaryCompletesOnlyAfterBackgroundWorkFinishes() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let sessionID = "antigravity:\(conversationID)"
        let start = try runHook(
            .preInvocation, prompt: "First line\n   second line", modelName: "gemini-3.6-flash-medium",
            socketURL: socketURL
        )
        #expect(start == "{}\n")
        let started = try #require(server.sessionStateSnapshotForTests().session(id: sessionID))
        #expect(started.phase == .running)
        #expect(started.initialUserPromptText == "First line second line")
        #expect(started.antigravityMetadata?.modelName == "gemini-3.6-flash-medium")

        let busy = try runHook(.stop, fullyIdle: false, socketURL: socketURL)
        #expect(busy == "{\"decision\":\"allow\"}\n")
        #expect(server.sessionStateSnapshotForTests().session(id: sessionID)?.phase == .running)

        let done = try runHook(.stop, fullyIdle: true, modelName: "gemini-pro", socketURL: socketURL)
        #expect(done == busy)
        let completed = try #require(server.sessionStateSnapshotForTests().session(id: sessionID))
        #expect(completed.phase == .completed)
        #expect(completed.tool == .antigravity)
        #expect(completed.latestUserPromptText == "First line second line")
        #expect(completed.antigravityMetadata?.modelName == "gemini-pro")
        let restored = try JSONDecoder().decode(AgentSession.self, from: JSONEncoder().encode(completed))
        #expect(restored.antigravityMetadata == completed.antigravityMetadata)

        _ = try runHook(.stop, fullyIdle: false, socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: sessionID)?.phase == .completed)

        _ = try runHook(
            .preInvocation, prompt: "Next turn", workspacePath: "/tmp/new-project",
            socketURL: socketURL
        )
        let resumed = try #require(server.sessionStateSnapshotForTests().session(id: sessionID))
        #expect(resumed.phase == .running)
        #expect(resumed.initialUserPromptText == "First line second line")
        #expect(resumed.latestUserPromptText == "Next turn")
        #expect(resumed.antigravityMetadata?.modelName == "gemini-pro")
        #expect(resumed.jumpTarget?.workspaceName == "new-project")
    }

    @Test
    func restoredCompletedCardAcceptsTheNextExecutionBeforeItsTranscriptArrives() async throws {
        let fixture = try makeReplyFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }

        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, antigravityDesktopDirectory: fixture.desktop)
        try server.start()
        defer { server.stop() }

        let id = "antigravity:\(conversationID)"
        let oldTime = Date(timeIntervalSince1970: 1_700_000_002)
        var metadata = AntigravitySessionMetadata(lastUserPrompt: "Continue", replyPreview: "Previous reply")
        metadata.turn = AntigravityTurnState(
            completedAt: oldTime, completedExecutionNumber: 1, completedReplyStepIndex: 2
        )
        let stored = AgentSession(
            id: id,
            title: "project",
            tool: .antigravity,
            origin: .live,
            phase: .completed,
            summary: AntigravityDesktop.completedTurnSummary,
            updatedAt: oldTime,
            antigravityMetadata: metadata
        )
        server.updateStateSnapshot(SessionState(sessions: [AntigravitySessionRegistry.restorableSession(stored)]))

        _ = try runHook(.stop, fullyIdle: true, executionNumber: 2, prompt: "Continue", socketURL: socketURL)
        let next = try #require(server.sessionStateSnapshotForTests().session(id: id))
        #expect(next.antigravityMetadata?.turn?.completedExecutionNumber == 2)
        #expect(next.antigravityMetadata?.replyPreview == nil)
        // Simulate the app feeding a bridged snapshot back to the server.
        // The reply retry must survive timestamp precision changes in transit.
        let encode = JSONEncoder()
        encode.dateEncodingStrategy = .millisecondsSince1970
        let decode = JSONDecoder()
        decode.dateDecodingStrategy = .millisecondsSince1970
        let bridged = try decode.decode(AgentSession.self, from: encode.encode(next))
        server.updateStateSnapshot(SessionState(sessions: [bridged]))
        try await Task.sleep(for: .milliseconds(350))
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.replyPreview == nil)

        try writeNextReply(in: fixture.transcript)
        try await waitForReply("New reply", sessionID: id, server: server)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.turn?.completedReplyStepIndex == 4)

        _ = try runHook(.stop, fullyIdle: true, executionNumber: 1, prompt: "Continue", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.turn?.completedExecutionNumber == 2)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.replyPreview == "New reply")
    }

    @Test
    func missedStartWithoutHistoryDoesNotReuseAnIdenticalOlderPrompt() async throws {
        let fixture = try makeReplyFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, antigravityDesktopDirectory: fixture.desktop)
        try server.start()
        defer { server.stop() }

        let id = "antigravity:\(conversationID)"
        _ = try runHook(.stop, fullyIdle: true, prompt: "Continue", socketURL: socketURL)
        try await Task.sleep(for: .milliseconds(350))
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .completed)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.replyPreview == nil)
        try writeNextReply(in: fixture.transcript)
        try await waitForReply("New reply", sessionID: id, server: server)
    }

    @Test
    func aDelayedStopCannotFinishAnActiveTurnWithTheSamePrompt() async throws {
        let fixture = try makeReplyFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, antigravityDesktopDirectory: fixture.desktop)
        try server.start()
        defer { server.stop() }
        let id = restoreCompletedCard(on: server)

        _ = try runHook(.preInvocation, initialNumSteps: 4, prompt: "Continue", socketURL: socketURL)
        try writeNextReply(in: fixture.transcript)
        _ = try runHook(.stop, fullyIdle: true, executionNumber: 5, prompt: "Continue", socketURL: socketURL)
        try await Task.sleep(for: .milliseconds(350))
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .running)

        _ = try runHook(.stop, fullyIdle: false, executionNumber: 6, prompt: "Continue", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.summary == "Antigravity has background work.")
        _ = try runHook(.stop, fullyIdle: true, executionNumber: 5, prompt: "Continue", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .running)

        _ = try runHook(.stop, fullyIdle: true, executionNumber: 6, prompt: "Continue", socketURL: socketURL)
        try await waitForReply("New reply", sessionID: id, server: server)
    }

    @Test
    func aReusedExecutionNumberCanReportBackgroundWorkAndThenSettleAConfirmedFailure() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }
        let id = restoreCompletedCard(on: server)
        let prompt = "A different request"

        _ = try runHook(.preInvocation, prompt: prompt, socketURL: socketURL)
        _ = try runHook(.stop, fullyIdle: true, executionNumber: 5, terminationReason: "error",
                        prompt: "Continue", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .running)
        _ = try runHook(.stop, fullyIdle: false, executionNumber: 5, prompt: prompt, socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.summary == "Antigravity has background work.")
        _ = try runHook(.stop, fullyIdle: true, executionNumber: 5, terminationReason: "max_steps_exceeded",
                        prompt: prompt, socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.summary == "Antigravity reached its step limit.")
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .completed)
    }

    @Test
    func backgroundWorkCanResumeARestoredCardWhenTheStopIdentifiesANewTurn() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }
        let id = restoreCompletedCard(on: server)
        _ = try runHook(.stop, fullyIdle: false, executionNumber: 5, prompt: "Continue", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .completed)
        _ = try runHook(.stop, fullyIdle: false, prompt: "A different request", socketURL: socketURL)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.phase == .running)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.summary == "Antigravity has background work.")
    }

    @Test
    func incompleteReadKeepsTheConfirmedIndexAndRejectsThePreviousTurnsDelayedReply() async throws {
        let fixture = try makeReplyFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, antigravityDesktopDirectory: fixture.desktop)
        try server.start()
        defer { server.stop() }
        let id = restoreCompletedCard(on: server)

        _ = try runHook(.preInvocation, initialNumSteps: 4, prompt: "Continue", socketURL: socketURL)
        _ = try runHook(.stop, fullyIdle: true, executionNumber: 6, prompt: "Continue", socketURL: socketURL)
        let firstStop = try #require(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.turn)
        #expect(firstStop.completedReplyStepIndex == nil)
        #expect(firstStop.confirmedReplyStepIndex == 2)

        _ = try runHook(.preInvocation, initialNumSteps: 6, prompt: "Continue", socketURL: socketURL)
        try writeNextReply(in: fixture.transcript)
        _ = try runHook(.stop, fullyIdle: true, executionNumber: 7, prompt: "Continue", socketURL: socketURL)
        try await Task.sleep(for: .milliseconds(350))
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.replyPreview == nil)

        let log = try String(contentsOf: fixture.transcript, encoding: .utf8)
        let current = """
        {"type":"USER_INPUT","step_index":5,"content":"Continue"}
        {"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","step_index":6,"content":"Current reply"}

        """
        try (log + current).write(to: fixture.transcript, atomically: true, encoding: .utf8)
        try await waitForReply("Current reply", sessionID: id, server: server)
        #expect(server.sessionStateSnapshotForTests().session(id: id)?.antigravityMetadata?.turn?.confirmedReplyStepIndex == 6)
    }

    @Test
    func aReplyWrittenBeforeTheFirstStopCanBeRecoveredWhenItsTimestampMatches() async throws {
        let fixture = try makeReplyFixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, antigravityDesktopDirectory: fixture.desktop)
        try server.start()
        defer { server.stop() }
        let clock = ISO8601DateFormatter()
        clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let user = #"{"type":"USER_INPUT","step_index":3,"content":"A new prompt"}"#
        let answer = try JSONSerialization.data(withJSONObject: [
            "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE",
            "step_index": 4, "created_at": clock.string(from: .now), "content": "Already on disk",
        ])
        let existing = try String(contentsOf: fixture.transcript, encoding: .utf8)
        try (existing + user + "\n" + String(decoding: answer, as: UTF8.self) + "\n")
            .write(to: fixture.transcript, atomically: true, encoding: .utf8)
        _ = try runHook(.stop, fullyIdle: true, executionNumber: 6, prompt: "A new prompt", socketURL: socketURL)
        try await waitForReply("Already on disk", sessionID: "antigravity:\(conversationID)", server: server)
    }

    @Test
    func wholeSecondTimestampAloneDoesNotSeparateTwoTurns() {
        let previousCompletion = Date(timeIntervalSince1970: 100.9)
        let newStart = Date(timeIntervalSince1970: 101.5)
        let rounded = Date(timeIntervalSince1970: 101)
        var correlation = AntigravityReplyReader.Correlation(
            startedAt: newStart, previousCompletion: previousCompletion,
            previousTurnHadReply: false, stopReceivedAt: newStart.addingTimeInterval(1)
        )
        let candidate = AntigravityReplyReader.Reply(text: "Reply", stepIndex: 12, createdAt: rounded)
        #expect(!correlation.accepts(candidate))
        correlation.firstReplyStepIndex = 12
        #expect(correlation.accepts(candidate))
    }

    private func restoreCompletedCard(on server: BridgeServer) -> String {
        let id = "antigravity:\(conversationID)"
        let oldTime = Date(timeIntervalSince1970: 1_700_000_002)
        var metadata = AntigravitySessionMetadata(lastUserPrompt: "Continue", replyPreview: "Previous reply")
        metadata.turn = AntigravityTurnState(
            completedAt: oldTime, completedExecutionNumber: 5, completedReplyStepIndex: 2
        )
        let snapshot = AgentSession(
            id: id, title: "project", tool: .antigravity, origin: .live, phase: .completed,
            summary: AntigravityDesktop.completedTurnSummary, updatedAt: oldTime, antigravityMetadata: metadata
        )
        server.updateStateSnapshot(SessionState(sessions: [AntigravitySessionRegistry.restorableSession(snapshot)]))
        return id
    }

    private func makeReplyFixture() throws -> (home: URL, desktop: URL, transcript: URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let desktop = AntigravityDesktop.dataDirectory(home: home)
        let transcript = desktop.appendingPathComponent(
            "brain/\(conversationID)/.system_generated/logs/transcript.jsonl"
        )
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        let previous = """
        {"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":1,"content":"Continue"}
        {"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","step_index":2,"created_at":"2023-11-14T22:13:20Z","content":"Previous reply"}

        """
        try previous.write(to: transcript, atomically: true, encoding: .utf8)
        return (home, desktop, transcript)
    }

    private func writeNextReply(in transcript: URL) throws {
        let previous = try String(contentsOf: transcript, encoding: .utf8)
        let next = """
        {"type":"USER_INPUT","source":"USER_EXPLICIT","step_index":3,"content":"Continue"}
        {"type":"PLANNER_RESPONSE","source":"MODEL","status":"DONE","step_index":4,"created_at":"2023-11-14T22:13:21Z","content":"New reply"}

        """
        try (previous + next).write(to: transcript, atomically: true, encoding: .utf8)
    }

    private func waitForReply(_ reply: String, sessionID: String, server: BridgeServer) async throws {
        let deadline = Date.now.addingTimeInterval(4)
        while server.sessionStateSnapshotForTests().session(id: sessionID)?.antigravityMetadata?.replyPreview != reply,
              Date.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(server.sessionStateSnapshotForTests().session(id: sessionID)?.antigravityMetadata?.replyPreview == reply)
    }

    @Test
    func hookReturnsPassThroughWhenIslandIsUnavailable() throws {
        let output = try runHook(.stop, fullyIdle: true, socketURL: BridgeSocketLocation.uniqueTestURL())
        #expect(output == "{\"decision\":\"allow\"}\n")
    }

    @Test
    func managesOnlyItsOwnDefinitionAndRetriesAreIdempotent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hooksURL = dir.appendingPathComponent("hooks.json")
        let source = dir.appendingPathComponent("helper")
        let destination = dir.appendingPathComponent("bin/Hook's Helper")
        let existing = Data(#"{"my-hook":{"enabled":false,"Stop":[{"command":"my-command"}]}}"#.utf8)
        try existing.write(to: hooksURL)
        try Data("test helper".utf8).write(to: source)
        let manager = AntigravityHookInstallationManager(hooksURL: hooksURL, managedBinaryURL: destination)

        try manager.uninstall()
        #expect(try Data(contentsOf: hooksURL) == existing)
        try manager.install(hooksBinaryURL: source)
        let installed = try Data(contentsOf: hooksURL)
        #expect(try manager.isInstalled())
        let root = try #require(JSONSerialization.jsonObject(with: installed) as? [String: Any])
        let definition = try #require(root[AntigravityHookInstallationManager.managedName] as? [String: Any])
        let stop = try #require((definition["Stop"] as? [[String: Any]])?.first)
        #expect((stop["command"] as? String)?.contains("Hook'\\''s Helper") == true)
        #expect(root["my-hook"] != nil)
        let toolGroups = try #require(definition["PreToolUse"] as? [[String: Any]])
        #expect(toolGroups.first?["matcher"] as? String == "*")
        var legacy = definition
        legacy.removeValue(forKey: "PreToolUse")
        var legacyRoot = root
        legacyRoot[AntigravityHookInstallationManager.managedName] = legacy
        try JSONSerialization.data(withJSONObject: legacyRoot).write(to: hooksURL)
        #expect(try !manager.isInstalled())
        try manager.install(hooksBinaryURL: source)
        #expect(try Data(contentsOf: hooksURL) == installed)
        try manager.uninstall()
        #expect(try !manager.isInstalled())
        let restored = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: hooksURL)) as? [String: Any])
        let original = try #require(JSONSerialization.jsonObject(with: existing) as? [String: Any])
        #expect(NSDictionary(dictionary: restored).isEqual(to: original))
    }

    @Test
    func updatesAnEnabledInstallationAndLeavesTheOldExecutableOnFailure() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = dir.appendingPathComponent("hooks.json")
        let installed = dir.appendingPathComponent("installed")
        let source = dir.appendingPathComponent("release-helper")
        let manager = AntigravityHookInstallationManager(hooksURL: config, managedBinaryURL: installed)
        try Data("first".utf8).write(to: source)
        #expect(try !manager.updateIfNeeded(hooksBinaryURL: source))
        try manager.install(hooksBinaryURL: source)

        let missing = dir.appendingPathComponent("missing")
        #expect(throws: (any Error).self) {
            try manager.updateIfNeeded(hooksBinaryURL: missing)
        }
        #expect(try Data(contentsOf: installed) == Data("first".utf8))

        try Data("second".utf8).write(to: source)
        #expect(try manager.updateIfNeeded(hooksBinaryURL: source))
        #expect(try Data(contentsOf: installed) == Data("second".utf8))
        #expect(try !manager.updateIfNeeded(hooksBinaryURL: source))

        let configData = try Data(contentsOf: config)
        let root = try #require(JSONSerialization.jsonObject(with: configData) as? [String: Any])
        var disabledConfig = root
        var definition = try #require(root[AntigravityHookInstallationManager.managedName] as? [String: Any])
        definition["enabled"] = false
        disabledConfig[AntigravityHookInstallationManager.managedName] = definition
        let disabled = try JSONSerialization.data(withJSONObject: disabledConfig)
        try disabled.write(to: config)
        try Data("third".utf8).write(to: source)
        #expect(try !manager.updateIfNeeded(hooksBinaryURL: source))
        #expect(try Data(contentsOf: installed) == Data("second".utf8))
        #expect(try Data(contentsOf: config) == disabled)
    }

    @Test
    func conflictsDoNotOverwriteUserHook() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let hooksURL = dir.appendingPathComponent("hooks.json")
        let contents = Data("""
        {"\(AntigravityHookInstallationManager.managedName)":{"Stop":[{"command":"user-owned"}]}}
        """.utf8)
        try contents.write(to: hooksURL)
        let binary = dir.appendingPathComponent("helper")
        let manager = AntigravityHookInstallationManager(hooksURL: hooksURL, managedBinaryURL: binary)

        #expect(throws: (any Error).self) { try manager.install(hooksBinaryURL: binary) }
        #expect(throws: (any Error).self) { try manager.uninstall() }
        #expect(try Data(contentsOf: hooksURL) == contents)
    }

    private func runHook(
        _ event: AntigravityHookEvent,
        fullyIdle: Bool? = nil,
        executionNumber: Int? = nil,
        initialNumSteps: Int? = nil,
        terminationReason: String = "model_stop",
        prompt: String? = nil,
        modelName: String? = nil,
        toolName: String? = nil,
        query: String? = nil,
        workspacePath: String = "/tmp/project",
        socketURL: URL
    ) throws -> String {
        var fixture: [String: Any] = [
            "conversationId": conversationID,
            "workspacePaths": [workspacePath],
            "transcriptPath": "~/.gemini/antigravity/brain/example/logs/transcript.jsonl",
        ]
        fixture["executionNum"] = executionNumber
        fixture["initialNumSteps"] = initialNumSteps
        fixture["lastUserInput"] = prompt
        fixture["modelName"] = modelName
        if let toolName {
            let args = query.map { ["query": $0] } ?? [:]
            fixture["toolCall"] = ["name": toolName, "args": args]
        }
        if let fullyIdle {
            fixture["fullyIdle"] = fullyIdle
            fixture["terminationReason"] = terminationReason
        }

        let process = Process()
        process.executableURL = ProcessInfo.processInfo.environment["OPEN_ISLAND_HOOKS_BINARY"]
            .map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: ".build/debug/OpenIslandHooks")
        process.arguments = ["--source", "antigravity", "--event", event.rawValue]
        process.environment = ["OPEN_ISLAND_SOCKET_PATH": socketURL.path]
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
}
