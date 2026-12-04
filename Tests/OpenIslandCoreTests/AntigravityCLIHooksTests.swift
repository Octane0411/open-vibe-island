import Foundation
import Testing
@testable import OpenIslandCore

struct AntigravityCLIHooksTests {
    private let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
    private let transcript = "/Users/tester/.gemini/antigravity-cli/brain/conv-1/.system_generated/logs/transcript_full.jsonl"

    private func input(
        _ event: String,
        transcriptPath: String? = nil,
        invocationNum: Int? = nil,
        fullyIdle: Bool? = nil
    ) -> AntigravityCLIHookPayload {
        AntigravityCLIHookPayload(
            hookEventName: event,
            conversationID: "conv-1",
            cwd: "/tmp/project",
            workspacePaths: ["/tmp/project"],
            transcriptPath: transcriptPath ?? transcript,
            lastUserInput: "Fix the failing test",
            invocationNum: invocationNum,
            fullyIdle: fullyIdle
        )
    }

    private func map(_ input: AntigravityCLIHookPayload) -> GeminiHookPayload? {
        AntigravityCLIHooks.geminiPayload(from: input, homeDirectory: home, replyReader: { _ in "Done." })
    }

    @Test
    func decodesCamelCasePayload() throws {
        let json = Data("""
        {"conversationId":"ec33","workspacePaths":["/w"],"transcriptPath":"/t.jsonl",
         "hookEventName":"Stop","cwd":"/w","fullyIdle":true,"terminationReason":"NO_TOOL_CALL"}
        """.utf8)
        let payload = try JSONDecoder().decode(AntigravityCLIHookPayload.self, from: json)

        #expect(payload.conversationID == "ec33")
        #expect(payload.hookEventName == "Stop")
        #expect(payload.fullyIdle == true)
    }

    @Test
    func mapsLifecycleToGeminiEvents() {
        let start = map(input("SessionStart"))
        #expect(start?.hookEventName == .sessionStart)
        #expect(start?.sessionID == "conv-1")
        #expect(start?.cwd == "/tmp/project")

        let turn = map(input("PreInvocation", invocationNum: 0))
        #expect(turn?.hookEventName == .beforeAgent)
        #expect(turn?.prompt == "Fix the failing test")

        let stop = map(input("Stop", fullyIdle: true))
        #expect(stop?.hookEventName == .afterAgent)
        #expect(stop?.promptResponse == "Done.")
    }

    @Test
    func ignoresLaterModelCallsInTheSameTurn() {
        #expect(map(input("PreInvocation", invocationNum: 3)) == nil)
    }

    @Test
    func keepsTurnRunningWhileBackgroundWorkContinues() {
        #expect(map(input("Stop", fullyIdle: false)) == nil)
    }

    @Test
    func ignoresDesktopAndIDEClients() {
        for directory in ["antigravity", "antigravity-ide", "antigravity-cli-old"] {
            let path = "/Users/tester/.gemini/\(directory)/brain/conv-1/transcript.jsonl"
            #expect(map(input("SessionStart", transcriptPath: path)) == nil)
        }
    }

    @Test
    func readsReplyFromTildeTranscriptPath() throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-home-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let logs = home.appendingPathComponent(".gemini/antigravity-cli/brain/conv-1/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try Data(#"{"type":"PLANNER_RESPONSE","content":"from disk"}"#.utf8)
            .write(to: logs.appendingPathComponent("transcript.jsonl"))

        let stop = AntigravityCLIHooks.geminiPayload(
            from: input("Stop", transcriptPath: "~/.gemini/antigravity-cli/brain/conv-1/logs/transcript.jsonl", fullyIdle: true),
            homeDirectory: home
        )

        #expect(stop?.transcriptPath == logs.appendingPathComponent("transcript.jsonl").standardizedFileURL.path)
        #expect(stop?.promptResponse == "from disk")
    }

    @Test
    func ignoresUnsubscribedEventsAndMissingConversation() {
        #expect(map(input("PreToolUse")) == nil)
        var noID = input("SessionStart")
        noID.conversationID = " "
        #expect(map(noID) == nil)
    }

    @Test
    func readsLastPlannerResponseFromTranscript() {
        let data = Data("""
        {"type":"USER_INPUT","content":"hi"}
        {"type":"PLANNER_RESPONSE","content":"first"}
        {"type":"PLANNER_RESPONSE","content":"  final answer  "}
        {"type":"CHECKPOINT","content":"internal"}
        not json
        """.utf8)

        #expect(AntigravityCLITranscript.lastReply(inTranscript: data) == "final answer")
        #expect(AntigravityCLITranscript.lastReply(inTranscript: Data()) == nil)
    }
}

struct AntigravityCLIHookInstallerTests {
    private let command = "'/bin/OpenIslandHooks' --source antigravity-cli"

    private func object(_ data: Data?) throws -> [String: Any] {
        let data = try #require(data)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test
    func installPreservesOtherDefinitions() throws {
        let existing = Data(#"{"my-hook":{"PreInvocation":[{"command":"./mine.sh"}]}}"#.utf8)
        let mutation = try AntigravityCLIHookInstaller.installHooksJSON(existingData: existing, hookCommand: command)
        let root = try object(mutation.contents)

        #expect(mutation.changed)
        #expect(root["my-hook"] != nil)
        let managed = try #require(root[AntigravityCLIHookInstaller.managedName] as? [String: Any])
        for event in AntigravityCLIHooks.subscribedEvents {
            let handler = try #require((managed[event] as? [[String: Any]])?.first)
            #expect(handler["command"] as? String == command)
        }
    }

    @Test
    func reinstallIsUnchanged() throws {
        let first = try AntigravityCLIHookInstaller.installHooksJSON(existingData: nil, hookCommand: command)
        let second = try AntigravityCLIHookInstaller.installHooksJSON(existingData: first.contents, hookCommand: command)
        #expect(!second.changed)
    }

    @Test
    func uninstallRemovesOnlyManagedDefinition() throws {
        let existing = Data(#"{"my-hook":{"Stop":[{"command":"x"}]}}"#.utf8)
        let installed = try AntigravityCLIHookInstaller.installHooksJSON(existingData: existing, hookCommand: command)
        let removed = try AntigravityCLIHookInstaller.uninstallHooksJSON(existingData: installed.contents)
        let root = try object(removed.contents)

        #expect(removed.changed)
        #expect(root.keys.sorted() == ["my-hook"])
        #expect(!AntigravityCLIHookInstaller.managedHooksPresent(in: removed.contents))
    }

    @Test
    func refusesToRewriteHuJSON() {
        let hujson = Data("{\n  // mine\n  \"my-hook\": {},\n}\n".utf8)
        #expect(throws: AntigravityCLIHookInstallerError.self) {
            try AntigravityCLIHookInstaller.installHooksJSON(existingData: hujson, hookCommand: command)
        }
    }

    @Test
    func managerInstallsAndUninstallsInDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-hooks-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = root.appendingPathComponent("config", isDirectory: true)
        let source = root.appendingPathComponent("OpenIslandHooks")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)

        let manager = AntigravityCLIHookInstallationManager(
            configDirectory: config,
            managedHooksBinaryURL: root.appendingPathComponent("bin/OpenIslandHooks")
        )

        #expect(try manager.install(hooksBinaryURL: source).managedHooksPresent)
        #expect(manager.status().managedHooksPresent)
        #expect(!(try manager.uninstall().managedHooksPresent))
        #expect(!FileManager.default.fileExists(atPath: config.appendingPathComponent("hooks.json").path))
    }
}
