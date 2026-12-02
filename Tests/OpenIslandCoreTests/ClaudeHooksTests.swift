import Dispatch
import Foundation
import Testing
@testable import OpenIslandCore

struct ClaudeHooksTests {
    @Test
    func claudeHookOutputEncoderEncodesPermissionDecision() throws {
        let output = try ClaudeHookOutputEncoder.standardOutput(
            for: .claudeHookDirective(
                .permissionRequest(
                    .deny(message: "Permission denied in Open Island.", interrupt: true)
                )
            )
        )

        let payload = try #require(output)
        let object = try jsonObject(from: payload)
        let hookSpecificOutput = object["hookSpecificOutput"] as? [String: Any]
        let decision = hookSpecificOutput?["decision"] as? [String: Any]

        #expect(hookSpecificOutput?["hookEventName"] as? String == "PermissionRequest")
        #expect(decision?["behavior"] as? String == "deny")
        #expect(decision?["message"] as? String == "Permission denied in Open Island.")
        #expect(decision?["interrupt"] as? Bool == true)
    }

    @Test
    func claudeHookInstallationManagerRoundTripsInstallAndUninstall() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-claude-hooks-\(UUID().uuidString)", isDirectory: true)
        let claudeDirectory = rootURL.appendingPathComponent(".claude", isDirectory: true)
        let managedHooksBinaryURL = rootURL
            .appendingPathComponent("managed", isDirectory: true)
            .appendingPathComponent("OpenIslandHooks")
        let manager = ClaudeHookInstallationManager(
            claudeDirectory: claudeDirectory,
            managedHooksBinaryURL: managedHooksBinaryURL
        )
        let hooksBinaryURL = rootURL
            .appendingPathComponent("build", isDirectory: true)
            .appendingPathComponent("VibeIslandHooks")

        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        try FileManager.default.createDirectory(at: hooksBinaryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("claude-hook".utf8).write(to: hooksBinaryURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooksBinaryURL.path)

        let installed = try manager.install(hooksBinaryURL: hooksBinaryURL)
        #expect(installed.managedHooksPresent)
        #expect(installed.hooksBinaryURL?.path == managedHooksBinaryURL.standardizedFileURL.path)
        #expect(installed.manifest?.hookCommand == ClaudeHookInstaller.hookCommand(for: managedHooksBinaryURL.path))
        #expect(!installed.hasClaudeIslandHooks)
        #expect(FileManager.default.isExecutableFile(atPath: managedHooksBinaryURL.path))
        #expect(try Data(contentsOf: managedHooksBinaryURL) == Data("claude-hook".utf8))

        let settingsObject = try jsonObject(from: Data(contentsOf: installed.settingsURL))
        let hooksObject = settingsObject["hooks"] as? [String: Any]
        #expect(hooksObject?["PermissionRequest"] != nil)
        #expect(hooksObject?["PreToolUse"] != nil)
        #expect(hooksObject?["UserPromptSubmit"] != nil)

        try FileManager.default.removeItem(at: hooksBinaryURL)

        let reloaded = try manager.status()
        #expect(reloaded.managedHooksPresent)
        #expect(reloaded.hooksBinaryURL?.path == managedHooksBinaryURL.standardizedFileURL.path)

        let uninstalled = try manager.uninstall()
        #expect(!uninstalled.managedHooksPresent)
        #expect(!FileManager.default.fileExists(atPath: uninstalled.manifestURL.path))
    }

    /// A leftover hook from the closed-source Vibe Island app must not read as
    /// "our hooks are installed". It used to, which made Settings show the hooks
    /// as present and suppressed the startup repair, so no hook of ours ran.
    @Test
    func claudeStatusReportsHooksAbsentWhenOnlyVibeIslandBridgeHookExists() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-claude-foreign-\(UUID().uuidString)", isDirectory: true)
        let claudeDirectory = rootURL.appendingPathComponent(".claude", isDirectory: true)
        let managedHooksBinaryURL = rootURL
            .appendingPathComponent("managed", isDirectory: true)
            .appendingPathComponent("OpenIslandHooks")

        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        try FileManager.default.createDirectory(at: managedHooksBinaryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("claude-hook".utf8).write(to: managedHooksBinaryURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: managedHooksBinaryURL.path)

        let bridgeCommand = "/bin/sh -c '[ -x \"$HOME/.vibe-island/bin/vibe-island-bridge\" ] && \"$HOME/.vibe-island/bin/vibe-island-bridge\" --source claude; exit 0'"
        let settings: [String: Any] = [
            "hooks": [
                "SessionStart": [["hooks": [["type": "command", "command": bridgeCommand]]]],
                "UserPromptSubmit": [["hooks": [["type": "command", "command": bridgeCommand]]]],
            ],
        ]
        try FileManager.default.createDirectory(at: claudeDirectory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
            .write(to: claudeDirectory.appendingPathComponent("settings.json"), options: .atomic)

        let manager = ClaudeHookInstallationManager(
            claudeDirectory: claudeDirectory,
            managedHooksBinaryURL: managedHooksBinaryURL
        )

        let status = try manager.status()
        #expect(!status.managedHooksPresent)

        // Installing still claims the slots — the two apps cannot both drive
        // the island — and now reports itself as present.
        let installed = try manager.install(hooksBinaryURL: managedHooksBinaryURL)
        #expect(installed.managedHooksPresent)

        let settingsObject = try jsonObject(from: Data(contentsOf: installed.settingsURL))
        let hooksObject = try #require(settingsObject["hooks"] as? [String: Any])
        let allCommands: [String] = hooksObject.values
            .compactMap { $0 as? [Any] }
            .flatMap { $0 }
            .compactMap { $0 as? [String: Any] }
            .compactMap { $0["hooks"] as? [Any] }
            .flatMap { $0 }
            .compactMap { $0 as? [String: Any] }
            .compactMap { $0["command"] as? String }
        #expect(!allCommands.contains(bridgeCommand))
        #expect(allCommands.contains(where: { $0.contains("OpenIslandHooks") }))
    }

    @Test
    func claudeTranscriptDiscoveryRecoversRecentSessions() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-claude-discovery-\(UUID().uuidString)", isDirectory: true)
        let workspaceDirectory = rootURL
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent("-tmp-demo-repo", isDirectory: true)
        let transcriptURL = workspaceDirectory
            .appendingPathComponent("session-123.jsonl")
        let discovery = ClaudeTranscriptDiscovery(rootURL: rootURL.appendingPathComponent("projects", isDirectory: true))

        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        try FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)
        let transcript = """
        {"cwd":"/tmp/demo-repo","sessionId":"session-123","type":"user","message":{"role":"user","content":"Fix the flaky auth tests."},"timestamp":"2026-04-03T03:20:00Z"}
        {"cwd":"/tmp/demo-repo","sessionId":"session-123","type":"assistant","message":{"role":"assistant","model":"claude-sonnet-4-5","content":[{"type":"text","text":"I’m checking the auth test setup now."},{"type":"tool_use","id":"toolu_1","name":"Glob","input":{"pattern":"**/*auth*.test.ts"}}]},"timestamp":"2026-04-03T03:20:02Z"}
        {"cwd":"/tmp/demo-repo","sessionId":"session-123","type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"auth.test.ts"}]},"timestamp":"2026-04-03T03:20:04Z"}
        {"cwd":"/tmp/demo-repo","sessionId":"session-123","type":"assistant","message":{"role":"assistant","model":"claude-sonnet-4-5","content":[{"type":"text","text":"Found the failing auth test file."}]},"timestamp":"2026-04-03T03:20:06Z"}
        """
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let sessions = discovery.discoverRecentSessions(
            now: ISO8601DateFormatter().date(from: "2026-04-03T03:20:10Z")!
        )

        #expect(sessions.count == 1)
        let session = try #require(sessions.first)
        #expect(session.id == "session-123")
        #expect(session.tool == .claudeCode)
        #expect(session.title == "Claude · demo-repo")
        #expect(session.summary == "Found the failing auth test file.")
        #expect(session.claudeMetadata?.initialUserPrompt == "Fix the flaky auth tests.")
        #expect(session.claudeMetadata?.lastAssistantMessage == "Found the failing auth test file.")
        #expect(session.claudeMetadata?.currentTool == nil)
        #expect(
            URL(fileURLWithPath: session.claudeMetadata?.transcriptPath ?? "").standardizedFileURL.path
                == transcriptURL.standardizedFileURL.path
        )
    }

    @Test
    func claudeTaskNotificationParserIgnoresUserAuthoredMarkup() throws {
        let object = try jsonObject(from: Data("""
        {
          "type": "user",
          "message": {
            "role": "user",
            "content": "Explain <task-notification><task-id>agent-1</task-id><tool-use-id>toolu_agent_1</tool-use-id><status>completed</status></task-notification>"
          }
        }
        """.utf8))

        #expect(ClaudeTaskNotificationParser.terminalNotifications(in: object).isEmpty)
    }

    @Test
    func claudeTranscriptDiscoveryStreamsTranscriptsLargerThanReadChunk() throws {
        // Pins streaming behavior across read-chunk boundaries. The
        // pre-fix `parseSession` used `String(contentsOf:)` which on
        // heavy Claude users (multi-hundred-MB transcripts) produced
        // multi-GB startup peaks. The streamed reader must still
        // recover the same final state when meaningful events sit
        // beyond the first 64 KB chunk.
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-claude-discovery-stream-\(UUID().uuidString)", isDirectory: true)
        let workspaceDirectory = rootURL
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent("-tmp-demo-repo", isDirectory: true)
        let transcriptURL = workspaceDirectory.appendingPathComponent("session-large.jsonl")

        defer { try? FileManager.default.removeItem(at: rootURL) }

        try FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)

        let header = """
        {"cwd":"/tmp/demo-repo","sessionId":"session-large","type":"user","message":{"role":"user","content":"Initial prompt for the streamed transcript."},"timestamp":"2026-04-03T03:20:00Z"}
        """

        // Build a padded assistant message that, repeated many times,
        // overshoots the 64 KB chunk boundary. The final assistant
        // message must be recovered as the session summary.
        let padding = String(repeating: "x", count: 256)
        var lines: [String] = [header]
        for index in 0..<400 {
            lines.append("""
            {"cwd":"/tmp/demo-repo","sessionId":"session-large","type":"assistant","message":{"role":"assistant","model":"claude-sonnet-4-5","content":[{"type":"text","text":"padding \(index) \(padding)"}]},"timestamp":"2026-04-03T03:20:01Z"}
            """)
        }
        lines.append("""
        {"cwd":"/tmp/demo-repo","sessionId":"session-large","type":"assistant","message":{"role":"assistant","model":"claude-sonnet-4-5","content":[{"type":"text","text":"Streamed the large transcript end-to-end."}]},"timestamp":"2026-04-03T03:20:99Z"}
        """)

        let body = lines.joined(separator: "\n").appending("\n")
        try body.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let fileSize = (try FileManager.default.attributesOfItem(atPath: transcriptURL.path)[.size] as? Int) ?? 0
        #expect(fileSize > 64 * 1_024)

        let discovery = ClaudeTranscriptDiscovery(rootURL: rootURL.appendingPathComponent("projects", isDirectory: true))
        let sessions = discovery.discoverRecentSessions(
            now: ISO8601DateFormatter().date(from: "2026-04-03T03:21:00Z")!
        )

        #expect(sessions.count == 1)
        let session = try #require(sessions.first)
        #expect(session.id == "session-large")
        #expect(session.summary == "Streamed the large transcript end-to-end.")
        #expect(session.claudeMetadata?.initialUserPrompt == "Initial prompt for the streamed transcript.")
        #expect(session.claudeMetadata?.lastAssistantMessage == "Streamed the large transcript end-to-end.")
    }

    @Test
    func claudeTranscriptDiscoveryHandlesTrailingLineWithoutNewline() throws {
        // If Claude is killed mid-flush the final transcript line can
        // land on disk without a trailing newline. The streamed reader
        // must still surface it rather than dropping it like a naive
        // split would.
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-claude-discovery-trailing-\(UUID().uuidString)", isDirectory: true)
        let workspaceDirectory = rootURL
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent("-tmp-demo-repo", isDirectory: true)
        let transcriptURL = workspaceDirectory.appendingPathComponent("session-trailing.jsonl")

        defer { try? FileManager.default.removeItem(at: rootURL) }

        try FileManager.default.createDirectory(at: workspaceDirectory, withIntermediateDirectories: true)

        let lines = [
            """
            {"cwd":"/tmp/demo-repo","sessionId":"session-trailing","type":"user","message":{"role":"user","content":"Trailing line check."},"timestamp":"2026-04-03T03:20:00Z"}
            """,
            """
            {"cwd":"/tmp/demo-repo","sessionId":"session-trailing","type":"assistant","message":{"role":"assistant","model":"claude-sonnet-4-5","content":[{"type":"text","text":"Final line without newline."}]},"timestamp":"2026-04-03T03:20:02Z"}
            """,
        ]

        // Deliberately omit the trailing "\n".
        try lines.joined(separator: "\n").write(to: transcriptURL, atomically: true, encoding: .utf8)

        let discovery = ClaudeTranscriptDiscovery(rootURL: rootURL.appendingPathComponent("projects", isDirectory: true))
        let sessions = discovery.discoverRecentSessions(
            now: ISO8601DateFormatter().date(from: "2026-04-03T03:20:10Z")!
        )

        #expect(sessions.count == 1)
        let session = try #require(sessions.first)
        #expect(session.id == "session-trailing")
        #expect(session.claudeMetadata?.lastAssistantMessage == "Final line without newline.")
    }

    @Test
    func claudeGhosttyLocatorUsedForSessionStartAndPromptButNotToolUse() {
        let locator: (String) -> (sessionID: String?, tty: String?, title: String?) = { _ in
            (sessionID: "ghostty-frontmost", tty: nil, title: "claude ~/tmp/worktree")
        }
        let env = ["TERM_PROGRAM": "ghostty"]
        let ttyProvider: () -> String? = { "/dev/ttys031" }

        // SessionStart: locator IS used.
        let atStart = ClaudeHookPayload(
            cwd: "/tmp/worktree", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(environment: env, currentTTYProvider: ttyProvider, terminalLocatorProvider: locator)

        #expect(atStart.terminalSessionID == "ghostty-frontmost")
        #expect(atStart.terminalTitle == "claude ~/tmp/worktree")

        // UserPromptSubmit: locator IS used (user just typed, terminal is focused).
        let atPrompt = ClaudeHookPayload(
            cwd: "/tmp/worktree", hookEventName: .userPromptSubmit, sessionID: "s1"
        ).withRuntimeContext(environment: env, currentTTYProvider: ttyProvider, terminalLocatorProvider: locator)

        #expect(atPrompt.terminalSessionID == "ghostty-frontmost")
        #expect(atPrompt.terminalTitle == "claude ~/tmp/worktree")

        // PreToolUse: locator NOT used, values cleared.
        let atTool = ClaudeHookPayload(
            cwd: "/tmp/worktree", hookEventName: .preToolUse, sessionID: "s1",
            terminalSessionID: "ghostty-frontmost", terminalTitle: "claude ~/tmp/worktree"
        ).withRuntimeContext(
            environment: env, currentTTYProvider: ttyProvider,
            terminalLocatorProvider: { _ in (sessionID: "ghostty-wrong", tty: nil, title: "wrong") }
        )

        #expect(atTool.terminalSessionID == nil)
        #expect(atTool.terminalTitle == nil)
    }

    @Test
    func claudeInferTerminalAppRecognizesWarpViaEnvVar() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(
            environment: ["WARP_IS_LOCAL_SHELL_SESSION": "1"],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) }
        )

        #expect(payload.terminalApp == "Warp")
    }

    @Test
    func claudeInferTerminalAppRecognizesWarpViaTermProgram() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(
            environment: ["TERM_PROGRAM": "WarpTerminal"],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) }
        )

        #expect(payload.terminalApp == "Warp")
    }

    @Test
    func claudeInferTerminalAppPrefersWarpOverLeakedGhosttyEnvVars() {
        // Regression: launching Warp from a Ghostty tab leaks
        // GHOSTTY_RESOURCES_DIR (and friends) into every Warp shell via
        // macOS GUI app environment inheritance. The previous env-var-first
        // ordering tagged those Warp shells as Ghostty, causing
        // terminalLocator to query Ghostty's focused tab and stamp a
        // foreign Ghostty pane onto the Warp session's jumpTarget.
        // TERM_PROGRAM is the only signal that doesn't leak this way and
        // must dominate per-app env vars.
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(
            environment: [
                "TERM_PROGRAM": "WarpTerminal",
                "WARP_IS_LOCAL_SHELL_SESSION": "1",
                "GHOSTTY_RESOURCES_DIR": "/Applications/Ghostty.app/Contents/Resources/ghostty",
                "GHOSTTY_BIN_DIR": "/Applications/Ghostty.app/Contents/MacOS",
            ],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) }
        )

        #expect(payload.terminalApp == "Warp")
    }

    @Test
    func claudeDefaultJumpTargetUsesUnknownSentinelForUnrecognizedTerminal() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(
            environment: ["TERM_PROGRAM": "rio"],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) }
        )

        #expect(payload.terminalApp == nil)
        #expect(payload.defaultJumpTarget.terminalApp == "Unknown")
    }

    @Test
    func claudeRexUsesRexBlockAsSessionIDAndSkipsLocator() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .preToolUse, sessionID: "s1"
        ).withRuntimeContext(
            environment: ["TERM_PROGRAM": "rex", "REX_BLOCK": "block:abc"],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: "wrong", tty: nil, title: "wrong") }
        )

        #expect(payload.terminalApp == "Rex")
        #expect(payload.terminalSessionID == "block:abc")
        #expect(payload.terminalTitle == nil)
    }

    @Test
    func claudeInferTerminalAppRecognizesZedViaTermProgram() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(
            environment: ["TERM_PROGRAM": "zed"],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) }
        )

        #expect(payload.terminalApp == "Zed")
        #expect(payload.defaultJumpTarget.terminalApp == "Zed")
    }

    @Test
    func claudeInferTerminalAppRecognizesZedViaBundleIdentifier() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(
            environment: ["__CFBundleIdentifier": "dev.zed.Zed"],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) }
        )

        #expect(payload.terminalApp == "Zed")
    }

    @Test
    func claudeInferTerminalAppRecognizesConductorViaSessionID() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(
            environment: ["CONDUCTOR_SESSION_ID": "6f3ff1a1-dfc3-49b2-9f6d-dfd9f83e25db"],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) }
        )

        #expect(payload.terminalApp == "Conductor")
        #expect(payload.defaultJumpTarget.terminalApp == "Conductor")
    }

    @Test
    func claudeInferTerminalAppRecognizesConductorViaBundleIdentifier() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(
            environment: ["__CFBundleIdentifier": "com.conductor.app"],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) }
        )

        #expect(payload.terminalApp == "Conductor")
    }

    /// An empty Conductor marker (e.g. `CONDUCTOR_WORKSPACE_ID=""`) must not be
    /// treated as a valid identifier — otherwise any process carrying an empty
    /// marker would be misclassified as Conductor.
    @Test
    func claudeInferTerminalAppIgnoresEmptyConductorMarkers() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(
            environment: ["CONDUCTOR_SESSION_ID": "", "CONDUCTOR_WORKSPACE_ID": ""],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) }
        )

        #expect(payload.terminalApp != "Conductor")
    }

    /// Verifies a Claude Desktop session is tagged `Claude.app` via the
    /// authoritative `CLAUDE_CODE_ENTRYPOINT=claude-desktop` signal. The
    /// desktop subprocess is TTY-less and invisible to process discovery, so
    /// this tag is what lets liveness follow the desktop app instead of a
    /// non-existent terminal process.
    @Test
    func claudeInferTerminalAppRecognizesClaudeDesktopViaEntrypoint() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(
            environment: ["CLAUDE_CODE_ENTRYPOINT": "claude-desktop"],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) }
        )

        #expect(payload.terminalApp == "Claude.app")
        #expect(payload.defaultJumpTarget.terminalApp == "Claude.app")
    }

    /// Verifies the `__CFBundleIdentifier=com.anthropic.claudefordesktop`
    /// fallback also tags the session `Claude.app` — the hook binary inherits
    /// that bundle id when launched as a subprocess of Claude.app.
    @Test
    func claudeInferTerminalAppRecognizesClaudeDesktopViaBundleIdentifier() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(
            environment: ["__CFBundleIdentifier": "com.anthropic.claudefordesktop"],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) }
        )

        #expect(payload.terminalApp == "Claude.app")
    }

    /// Verifies the desktop entrypoint signal wins over a leaked
    /// `TERM_PROGRAM`. Launching Claude.app from a terminal (e.g.
    /// `open -a Claude` from Ghostty) leaks the parent shell's `TERM_PROGRAM`
    /// into the subprocess env; the session must still classify as
    /// `Claude.app`, not the launching terminal.
    @Test
    func claudeInferTerminalAppPrefersClaudeDesktopOverLeakedTermProgram() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo", hookEventName: .sessionStart, sessionID: "s1"
        ).withRuntimeContext(
            environment: [
                "CLAUDE_CODE_ENTRYPOINT": "claude-desktop",
                "TERM_PROGRAM": "ghostty",
            ],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) }
        )

        #expect(payload.terminalApp == "Claude.app")
    }

    @Test
    func claudePermissionRequestReturnsAllowDirectiveAfterApproval() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        let toolInput: ClaudeHookJSONValue = .object(["command": .string("ls -la")])
        let preToolPayload = ClaudeHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .preToolUse,
            sessionID: "claude-session-1",
            toolName: "Bash",
            toolInput: toolInput,
            toolUseID: "tool-use-1"
        )
        let permissionPayload = ClaudeHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .permissionRequest,
            sessionID: "claude-session-1",
            toolName: "Bash",
            toolInput: toolInput
        )

        let preToolResponse = try BridgeCommandClient(socketURL: socketURL).send(.processClaudeHook(preToolPayload))
        #expect(preToolResponse == .acknowledged)

        async let responseTask = sendOnGCDThread(.processClaudeHook(permissionPayload), socketURL: socketURL)

        var iterator = stream.makeAsyncIterator()
        let permissionEvent = try await nextMatchingEvent(from: &iterator, maxEvents: 8) { event in
            if case .permissionRequested = event {
                return true
            }
            return false
        }

        if case let .permissionRequested(payload) = permissionEvent {
            #expect(payload.request.toolName == "Bash")
            #expect(payload.request.toolUseID == "tool-use-1")
            #expect(payload.request.primaryActionTitle == "Allow Once")
        } else {
            Issue.record("Expected a Claude permission request event")
        }

        try await observer.send(.resolvePermission(sessionID: "claude-session-1", resolution: .allowOnce()))

        let response = try await responseTask
        guard case let .some(.claudeHookDirective(.permissionRequest(.allow(updatedInput, updatedPermissions)))) = response else {
            Issue.record("Expected an allow directive for Claude permission request")
            return
        }

        #expect(updatedPermissions.isEmpty)
        #expect(updatedInput == toolInput)
    }

    @Test
    func claudeAskUserQuestionReturnsUpdatedAnswers() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        let questionToolInput: ClaudeHookJSONValue = .object([
            "questions": .array([
                .object([
                    "question": .string("Which environment?"),
                    "header": .string("Env"),
                    "options": .array([
                        option(label: "Production", description: "Use production"),
                        option(label: "Staging", description: "Use staging"),
                    ]),
                    "multiSelect": .boolean(false),
                ]),
                .object([
                    "question": .string("Which checks?"),
                    "header": .string("Checks"),
                    "options": .array([
                        option(label: "Unit tests", description: "Run unit tests"),
                        option(label: "Lint", description: "Run linter"),
                    ]),
                    "multiSelect": .boolean(true),
                ]),
            ]),
        ])

        let preToolPayload = ClaudeHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .preToolUse,
            sessionID: "claude-session-question",
            toolName: "AskUserQuestion",
            toolInput: questionToolInput,
            toolUseID: "tool-use-question"
        )
        let permissionPayload = ClaudeHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .permissionRequest,
            sessionID: "claude-session-question",
            toolName: "AskUserQuestion",
            toolInput: questionToolInput
        )

        _ = try BridgeCommandClient(socketURL: socketURL).send(.processClaudeHook(preToolPayload))

        async let responseTask = sendOnGCDThread(.processClaudeHook(permissionPayload), socketURL: socketURL)

        var iterator = stream.makeAsyncIterator()
        let questionEvent = try await nextMatchingEvent(from: &iterator, maxEvents: 8) { event in
            if case .questionAsked = event {
                return true
            }
            return false
        }

        if case let .questionAsked(payload) = questionEvent {
            #expect(payload.prompt.questions.count == 2)
            #expect(payload.prompt.questions.first?.header == "Env")
        } else {
            Issue.record("Expected a Claude AskUserQuestion event")
        }

        try await observer.send(
            .answerQuestion(
                sessionID: "claude-session-question",
                response: QuestionPromptResponse(
                    answers: [
                        "Which environment?": "Staging",
                        "Which checks?": "Lint, Unit tests",
                    ]
                )
            )
        )

        let response = try await responseTask
        guard case let .some(.claudeHookDirective(.permissionRequest(.allow(updatedInput, _)))) = response,
              case let .object(root)? = updatedInput,
              case let .object(answers)? = root["answers"] else {
            Issue.record("Expected AskUserQuestion answers to round-trip through updatedInput")
            return
        }

        #expect(answers["Which environment?"] == .string("Staging"))
        #expect(answers["Which checks?"] == .string("Lint, Unit tests"))
    }

    @Test
    func claudeAwaySummaryNotificationCompletesRunningSessionWhenStopWasMissed() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }
        try await observer.send(.registerClient(role: .observer))

        let promptPayload = ClaudeHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .userPromptSubmit,
            sessionID: "claude-away-summary",
            transcriptPath: "/tmp/claude-away-summary.jsonl",
            prompt: "Run the completion probe."
        )
        _ = try BridgeCommandClient(socketURL: socketURL).send(.processClaudeHook(promptPayload))

        var iterator = stream.makeAsyncIterator()
        let runningEvent = try await nextMatchingEvent(from: &iterator, maxEvents: 6) { event in
            if case let .activityUpdated(payload) = event {
                return payload.sessionID == "claude-away-summary" && payload.phase == .running
            }
            return false
        }
        if case let .activityUpdated(payload) = runningEvent {
            #expect(payload.summary == "Prompt: Run the completion probe.")
        }

        let awaySummaryPayload = ClaudeHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .notification,
            sessionID: "claude-away-summary",
            transcriptPath: "/tmp/claude-away-summary.jsonl",
            message: "Claude produced an away summary.",
            notificationType: "away_summary"
        )
        _ = try BridgeCommandClient(socketURL: socketURL).send(.processClaudeHook(awaySummaryPayload))

        let completedEvent = try await nextMatchingEvent(from: &iterator, maxEvents: 6) { event in
            if case let .activityUpdated(payload) = event {
                return payload.sessionID == "claude-away-summary" && payload.phase == .completed
            }
            return false
        }
        if case let .activityUpdated(payload) = completedEvent {
            #expect(payload.summary == "Claude produced an away summary.")
        }
    }

    @Test
    func claudeSubagentStopAfterStopDoesNotReopenCompletedSession() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }

        let collector = AgentEventCollector()
        let collectionTask = Task {
            do {
                for try await event in stream {
                    await collector.append(event)
                }
            } catch {}
        }
        defer { collectionTask.cancel() }

        try await observer.send(.registerClient(role: .observer))

        let sessionID = "claude-subagent-stop-after-stop"
        _ = try BridgeCommandClient(socketURL: socketURL).send(
            .processClaudeHook(
                ClaudeHookPayload(
                    cwd: "/tmp/worktree",
                    hookEventName: .userPromptSubmit,
                    sessionID: sessionID,
                    transcriptPath: "/tmp/claude-subagent-stop-after-stop.jsonl",
                    prompt: "Reply with exactly OK."
                )
            )
        )
        _ = try BridgeCommandClient(socketURL: socketURL).send(
            .processClaudeHook(
                ClaudeHookPayload(
                    cwd: "/tmp/worktree",
                    hookEventName: .stop,
                    sessionID: sessionID,
                    transcriptPath: "/tmp/claude-subagent-stop-after-stop.jsonl",
                    lastAssistantMessage: "OK"
                )
            )
        )
        _ = try BridgeCommandClient(socketURL: socketURL).send(
            .processClaudeHook(
                ClaudeHookPayload(
                    cwd: "/tmp/worktree",
                    hookEventName: .subagentStop,
                    sessionID: sessionID,
                    transcriptPath: "/tmp/claude-subagent-stop-after-stop.jsonl",
                    agentID: "statusline-agent",
                    agentType: "",
                    lastAssistantMessage: "(silence)"
                )
            )
        )

        let events = await waitForCompletedSessionEvent(
            sessionID: sessionID,
            collector: collector
        )
        var state = SessionState()
        for event in events {
            state.apply(event)
        }

        let session = try #require(state.session(id: sessionID))
        #expect(session.phase == .completed)
        #expect(session.summary == "OK")
        #expect(session.claudeMetadata?.agentID == nil)
        #expect(!events.contains { event in
            if case let .activityUpdated(payload) = event {
                return payload.sessionID == sessionID
                    && payload.phase == .running
                    && payload.summary == "(silence)"
            }
            return false
        })
    }

    @Test
    func claudeParentHookRemovesSubagentCompletedByTaskNotification() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-claude-live-completed-subagent-\(UUID().uuidString)", isDirectory: true)
        let transcriptURL = rootURL.appendingPathComponent("session-live.jsonl")
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)

        defer {
            server.stop()
            try? FileManager.default.removeItem(at: rootURL)
        }

        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try """
        {"cwd":"/tmp/worktree","sessionId":"session-live","type":"user","message":{"role":"user","content":"Launch background agent."},"timestamp":"2026-04-03T03:20:00Z"}
        """.write(to: transcriptURL, atomically: true, encoding: .utf8)

        try server.start()
        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }

        let collector = AgentEventCollector()
        let collectionTask = Task {
            do {
                for try await event in stream {
                    await collector.append(event)
                }
            } catch {}
        }
        defer { collectionTask.cancel() }

        try await observer.send(.registerClient(role: .observer))

        let sessionID = "claude-live-completed-subagent"
        _ = try BridgeCommandClient(socketURL: socketURL).send(
            .processClaudeHook(
                ClaudeHookPayload(
                    cwd: "/tmp/worktree",
                    hookEventName: .userPromptSubmit,
                    sessionID: sessionID,
                    transcriptPath: transcriptURL.path,
                    prompt: "Launch background agent."
                )
            )
        )
        _ = try BridgeCommandClient(socketURL: socketURL).send(
            .processClaudeHook(
                ClaudeHookPayload(
                    cwd: "/tmp/worktree",
                    hookEventName: .subagentStart,
                    sessionID: sessionID,
                    transcriptPath: transcriptURL.path,
                    agentID: "agent-1",
                    agentType: "general-purpose"
                )
            )
        )

        let completionLine = """
        {"cwd":"/tmp/worktree","sessionId":"session-live","type":"user","message":{"role":"user","content":"<task-notification><task-id>agent-1</task-id><tool-use-id>toolu_agent_1</tool-use-id><status>completed</status><summary>Agent finished</summary></task-notification>"},"origin":{"kind":"task-notification"},"timestamp":"2026-04-03T03:25:00Z"}
        """.appending("\n")
        let transcriptHandle = try FileHandle(forWritingTo: transcriptURL)
        try transcriptHandle.seekToEnd()
        try transcriptHandle.write(contentsOf: Data(completionLine.utf8))
        try transcriptHandle.close()

        _ = try BridgeCommandClient(socketURL: socketURL).send(
            .processClaudeHook(
                ClaudeHookPayload(
                    cwd: "/tmp/worktree",
                    hookEventName: .preToolUse,
                    sessionID: sessionID,
                    transcriptPath: transcriptURL.path,
                    toolName: "Bash",
                    toolUseID: "toolu_parent_1"
                )
            )
        )

        let events = await waitForActivityEvent(
            sessionID: sessionID,
            summary: "Running Bash",
            collector: collector
        )
        var state = SessionState()
        for event in events {
            state.apply(event)
        }

        let session = try #require(state.session(id: sessionID))
        #expect(session.phase == .running)
        #expect(session.claudeMetadata?.activeSubagents == [])
    }

    @Test
    func questionPromptAlwaysAppendsOtherFreeformOption() throws {
        let payload = ClaudeHookPayload(
            cwd: "/tmp",
            hookEventName: .preToolUse,
            sessionID: "s1",
            toolName: "AskUserQuestion",
            toolInput: .object([
                "questions": .array([
                    .object([
                        "question": .string("Pick one"),
                        "header": .string("Pick"),
                        "options": .array([
                            option(label: "Production", description: ""),
                            option(label: "Staging", description: ""),
                        ]),
                    ]),
                ]),
            ])
        )

        let prompt = try #require(payload.questionPrompt)
        let options = try #require(prompt.questions.first?.options)
        #expect(options.map(\.label) == ["Production", "Staging", "Other"])
        #expect(options.last?.allowsFreeform == true)
        #expect(options.dropLast().allSatisfy { !$0.allowsFreeform })
    }

    @Test
    func claudeNotificationSubtypeCanIdentifyAwaySummary() throws {
        let data = Data("""
        {
          "cwd": "/tmp/worktree",
          "hook_event_name": "Notification",
          "session_id": "claude-away-summary",
          "subtype": "away_summary",
          "message": "Claude produced an away summary."
        }
        """.utf8)

        let payload = try JSONDecoder().decode(ClaudeHookPayload.self, from: data)

        #expect(payload.subtype == "away_summary")
        #expect(payload.isIdleNotification)
    }

    @Test
    func claudeDefaultJumpTargetForwardsWarpPaneUUID() {
        let payload = ClaudeHookPayload(
            cwd: "/tmp/demo",
            hookEventName: .sessionStart,
            sessionID: "s1",
            terminalApp: "Warp",
            warpPaneUUID: "D1A5DF3027E44FC080FE2656FAF2BA2E"
        )
        #expect(payload.defaultJumpTarget.warpPaneUUID == "D1A5DF3027E44FC080FE2656FAF2BA2E")
    }

    @Test
    func claudeWithRuntimeContextPopulatesWarpPaneUUIDFromResolver() {
        let payload = ClaudeHookPayload(
            cwd: "/Users/u/demo",
            hookEventName: .sessionStart,
            sessionID: "s1"
        ).withRuntimeContext(
            environment: ["WARP_IS_LOCAL_SHELL_SESSION": "1"],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) },
            warpPaneResolver: { cwd in
                cwd == "/Users/u/demo" ? "DEADBEEFDEADBEEFDEADBEEFDEADBEEF" : nil
            }
        )

        #expect(payload.terminalApp == "Warp")
        #expect(payload.warpPaneUUID == "DEADBEEFDEADBEEFDEADBEEFDEADBEEF")
        #expect(payload.defaultJumpTarget.warpPaneUUID == "DEADBEEFDEADBEEFDEADBEEFDEADBEEF")
    }

    @Test
    func claudeWithRuntimeContextSkipsWarpResolverForNonWarpTerminal() {
        var resolverCalls = 0
        let payload = ClaudeHookPayload(
            cwd: "/Users/u/demo",
            hookEventName: .sessionStart,
            sessionID: "s1"
        ).withRuntimeContext(
            environment: ["TERM_PROGRAM": "ghostty"],
            currentTTYProvider: { nil },
            terminalLocatorProvider: { _ in (sessionID: nil, tty: nil, title: nil) },
            warpPaneResolver: { _ in
                resolverCalls += 1
                return "SHOULD-NOT-BE-USED"
            }
        )

        #expect(payload.terminalApp == "Ghostty")
        #expect(payload.warpPaneUUID == nil)
        #expect(resolverCalls == 0)
    }

}

private enum ClaudeHooksTestError: Error {
    case streamEnded
    case noMatchingEvent
}

private actor AgentEventCollector {
    private var events: [AgentEvent] = []

    func append(_ event: AgentEvent) {
        events.append(event)
    }

    func snapshot() -> [AgentEvent] {
        events
    }
}

private func waitForCompletedSessionEvent(
    sessionID: String,
    collector: AgentEventCollector
) async -> [AgentEvent] {
    for _ in 0..<100 {
        let events = await collector.snapshot()
        if events.contains(where: { event in
            if case let .sessionCompleted(payload) = event {
                return payload.sessionID == sessionID && payload.summary == "OK"
            }
            return false
        }) {
            return events
        }

        try? await Task.sleep(for: .milliseconds(10))
    }

    return await collector.snapshot()
}

private func waitForActivityEvent(
    sessionID: String,
    summary: String,
    collector: AgentEventCollector
) async -> [AgentEvent] {
    for _ in 0..<100 {
        let events = await collector.snapshot()
        if events.contains(where: { event in
            if case let .activityUpdated(payload) = event {
                return payload.sessionID == sessionID && payload.summary == summary
            }
            return false
        }) {
            return events
        }

        try? await Task.sleep(for: .milliseconds(10))
    }

    return await collector.snapshot()
}

private func nextEvent(
    from iterator: inout AsyncThrowingStream<AgentEvent, Error>.AsyncIterator
) async throws -> AgentEvent {
    guard let event = try await iterator.next() else {
        throw ClaudeHooksTestError.streamEnded
    }

    return event
}

private func nextMatchingEvent(
    from iterator: inout AsyncThrowingStream<AgentEvent, Error>.AsyncIterator,
    maxEvents: Int,
    predicate: (AgentEvent) -> Bool
) async throws -> AgentEvent {
    for _ in 0..<maxEvents {
        let event = try await nextEvent(from: &iterator)
        if predicate(event) {
            return event
        }
    }

    throw ClaudeHooksTestError.noMatchingEvent
}

private func jsonObject(from data: Data) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: data)
    return object as? [String: Any] ?? [:]
}

private func option(label: String, description: String) -> ClaudeHookJSONValue {
    .object([
        "label": .string(label),
        "description": .string(description),
    ])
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
