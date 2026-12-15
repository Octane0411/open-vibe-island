import Foundation
import Testing
@testable import OpenIslandApp
import OpenIslandCore

@Suite(.serialized)
struct TerminalJumpServiceTests {
    private final class OpenedArgumentsBox: @unchecked Sendable {
        var values: [[String]] = []
    }

    private final class ProcessInvocationBox: @unchecked Sendable {
        var values: [(String, [String])] = []
    }

    @Test
    func rexBlockMatchPrefersClientOnTargetSessionThenFallsBackToAnyRexClient() {
        typealias P = TerminalJumpService.RexBlockProcess
        let processes: [String: P] = [
            "block:a": P(child: .init(pid: 10), foreground: .init(pid: 11)),
            "block:b": P(child: .init(pid: 20), foreground: .init(pid: 42)),
            "block:c": P(child: .init(pid: 99), foreground: nil),
        ]
        let blockIDs = ["block:gone", "block:a", "block:b", "block:c"]
        func match(_ preferred: Set<Int>, _ pids: Set<Int>) -> String? {
            TerminalJumpService.rexBlockMatch(preferring: preferred, among: pids, blockIDs: blockIDs) { processes[$0] }
                .map { "\($0.blockID)/\($0.pid)" }
        }

        #expect(match([99], [42, 99]) == "block:c/99")
        #expect(match([], [42, 99]) == "block:b/42")
        #expect(match([7], [7]) == nil)
    }

    @Test
    func ghosttyJumpScriptActivatesWindowAndRetriesFocusUntilItSticks() {
        let target = JumpTarget(
            terminalApp: "Ghostty",
            workspaceName: "open-island",
            paneTitle: "codex ~/p/open-island",
            workingDirectory: "/Users/wangruobing/Personal/open-island",
            terminalSessionID: "448D7E28-24FB-46F1-9504-C252F97926C1"
        )

        let script = TerminalJumpService().ghosttyJumpScript(for: target)

        #expect(script.contains("activate"))
        #expect(script.contains("activate window targetWindow"))
        #expect(script.contains("select tab targetTab"))
        #expect(script.contains("focus targetTerminal"))
        #expect(script.contains("repeat 3 times"))
        #expect(script.contains("delay 0.04"))
        #expect(script.contains("delay 0.08"))
        #expect(script.contains("focused terminal of selected tab of front window"))
        #expect(script.contains("repeat with aWindow in windows"))
        #expect(script.contains("repeat with aTab in tabs of aWindow"))
        #expect(script.contains("repeat with aTerminal in terminals of aTab"))
    }

    @Test
    func ghosttyJumpScriptFallsBackToWorkingDirectoryAndTitle() {
        let target = JumpTarget(
            terminalApp: "Ghostty",
            workspaceName: "open-island",
            paneTitle: "codex ~/p/open-island",
            workingDirectory: "/Users/wangruobing/Personal/open-island"
        )

        let script = TerminalJumpService().ghosttyJumpScript(for: target)

        #expect(script.contains("(working directory of aTerminal as text) is \"/Users/wangruobing/Personal/open-island\""))
        #expect(script.contains("(name of aTerminal as text) contains \"codex ~/p/open-island\""))
        #expect(script.contains("if \"\" is \"\" then"))
    }

    @Test
    func ghosttyJumpIntegrationMatchesFocusedTerminalForLiveSurfaces() throws {
        guard ProcessInfo.processInfo.environment["OPEN_ISLAND_RUN_GHOSTTY_JUMP_INTEGRATION"] == "1" else {
            try Test.cancel("Set OPEN_ISLAND_RUN_GHOSTTY_JUMP_INTEGRATION=1 to run live Ghostty jump verification.")
        }

        let terminals = try liveGhosttyTerminals()
        if terminals.isEmpty {
            try Test.cancel("No live Ghostty terminals were found.")
        }

        let service = TerminalJumpService()
        for terminal in terminals {
            var matched = false
            var lastResult = ""
            var lastFocusedID = ""

            for _ in 0..<2 {
                lastResult = try service.jump(
                    to: JumpTarget(
                        terminalApp: "Ghostty",
                        workspaceName: URL(fileURLWithPath: terminal.workingDirectory).lastPathComponent,
                        paneTitle: terminal.title,
                        workingDirectory: terminal.workingDirectory,
                        terminalSessionID: terminal.id
                    )
                )
                lastFocusedID = try focusedGhosttyTerminalID()
                if lastResult == "Focused the matching Ghostty terminal.",
                   lastFocusedID == terminal.id {
                    matched = true
                    break
                }

                Thread.sleep(forTimeInterval: 0.25)
            }

            #expect(
                matched,
                "Ghostty jump did not settle on \(terminal.id). lastResult=\(lastResult) lastFocusedID=\(lastFocusedID)"
            )
        }
    }

    @Test
    func ghosttyJumpDoesNotOpenNewTabWhenPreciseTargetMissesInRunningApp() throws {
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            applicationResolver: { bundleIdentifier in
                bundleIdentifier == "com.mitchellh.ghostty" ? URL(fileURLWithPath: "/Applications/Ghostty.app") : nil
            },
            appRunningChecker: { bundleIdentifier in
                bundleIdentifier == "com.mitchellh.ghostty"
            },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Ghostty",
                workspaceName: "open-island",
                paneTitle: "Claude open-island",
                workingDirectory: "/Users/wangruobing/Personal/open-island",
                terminalTTY: "/dev/ttys002"
            )
        )

        #expect(result == "Activated Ghostty. Exact pane targeting could not find the live terminal.")
        #expect(openedArguments.values == [["-b", "com.mitchellh.ghostty"]])
    }

    @Test
    func antigravityJumpActivatesDesktopApp() throws {
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            applicationResolver: { bundleID in
                bundleID == AntigravityRuntime.desktopBundleIdentifier
                    ? URL(fileURLWithPath: "/Applications/Antigravity.app")
                    : nil
            },
            appRunningChecker: { $0 == AntigravityRuntime.desktopBundleIdentifier },
            openAction: { openedArguments.values.append($0) }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: AntigravityRuntime.desktopAppName,
                workspaceName: "project",
                paneTitle: "Antigravity ec33ebf9",
                workingDirectory: "/tmp/project"
            )
        )
        #expect(result == "Activated Antigravity.app.")
        #expect(openedArguments.values == [["-b", AntigravityRuntime.desktopBundleIdentifier]])
    }

    @Test
    func zellijFallbackChoosesATerminalWhenAntigravityIsRunning() throws {
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            appRunningChecker: {
                $0 == AntigravityRuntime.desktopBundleIdentifier || $0 == "fun.tw93.kaku"
            },
            openAction: { openedArguments.values.append($0) }
        )

        _ = try service.jump(to: JumpTarget(terminalApp: "Zellij", workspaceName: "project", paneTitle: "zellij"))
        #expect(openedArguments.values == [["-b", "fun.tw93.kaku"]])
    }

    @Test
    func cursorJumpActivatesRunningAppWithoutWorkspaceReuse() throws {
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            applicationResolver: { bundleIdentifier in
                bundleIdentifier == "com.todesktop.230313mzl4w4u92" ? URL(fileURLWithPath: "/Applications/Cursor.app") : nil
            },
            appRunningChecker: { bundleIdentifier in
                bundleIdentifier == "com.todesktop.230313mzl4w4u92"
            },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" },
            processRunner: { _, _ in false }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Cursor",
                workspaceName: "open-vibe-island",
                paneTitle: "Cursor abc123",
                workingDirectory: "/Users/test/open-vibe-island"
            )
        )

        #expect(result == "Activated Cursor.")
        #expect(openedArguments.values == [["-b", "com.todesktop.230313mzl4w4u92"]])
    }

    @Test
    func cursorJumpFallsBackToWorkspaceWhenAppNotRunning() throws {
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            applicationResolver: { bundleIdentifier in
                bundleIdentifier == "com.todesktop.230313mzl4w4u92" ? URL(fileURLWithPath: "/Applications/Cursor.app") : nil
            },
            appRunningChecker: { _ in false },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" },
            processRunner: { _, _ in true }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Cursor",
                workspaceName: "open-vibe-island",
                paneTitle: "Cursor abc123",
                workingDirectory: "/Users/test/open-vibe-island"
            )
        )

        #expect(result == "Focused the matching Cursor workspace.")
        #expect(openedArguments.values.isEmpty)
    }

    @Test
    func openCodeDesktopJumpActivatesDesktopApp() throws {
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            applicationResolver: { bundleIdentifier in
                bundleIdentifier == "ai.opencode.desktop" ? URL(fileURLWithPath: "/Applications/OpenCode.app") : nil
            },
            appRunningChecker: { bundleIdentifier in
                bundleIdentifier == "ai.opencode.desktop"
            },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "OpenCode.app",
                workspaceName: "open-vibe-island",
                paneTitle: "OpenCode open-vibe-island",
                workingDirectory: "/Users/test/open-vibe-island"
            )
        )

        #expect(result == "Activated OpenCode.app.")
        #expect(openedArguments.values == [["-b", "ai.opencode.desktop"]])
    }

    @Test
    func warpJumpReturnsImmediatelyWhenAlreadyOnTargetPane() throws {
        let openedArguments = OpenedArgumentsBox()
        let keystroker = KeystrokeInjectorSpy()
        let targetUUID = "D1A5DF3027E44FC080FE2656FAF2BA2E"

        let service = TerminalJumpService(
            applicationResolver: { id in
                id == "dev.warp.Warp-Stable" ? URL(fileURLWithPath: "/Applications/Warp.app") : nil
            },
            appRunningChecker: { id in id == "dev.warp.Warp-Stable" },
            openAction: { arguments in openedArguments.values.append(arguments) },
            appleScriptRunner: { _ in "" },
            warpFocusedPaneReader: { targetUUID },  // already at target
            warpTabCountReader: { 3 },
            warpKeystroker: keystroker,
            warpFrontmostChecker: { true }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Warp",
                workspaceName: "demo",
                paneTitle: "Claude demo",
                workingDirectory: "/Users/u/demo",
                warpPaneUUID: targetUUID
            )
        )

        #expect(result == "Focused the matching Warp tab.")
        #expect(keystroker.callCount == 0)
        #expect(openedArguments.values == [["-b", "dev.warp.Warp-Stable"]])
    }

    @Test
    func warpJumpCyclesThroughTabsUntilTargetIsFocused() throws {
        let openedArguments = OpenedArgumentsBox()
        let keystroker = KeystrokeInjectorSpy()
        let targetUUID = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"

        // Simulate starting on some other tab, then after 2 keystrokes landing on target.
        let readSequence = ReadSequenceBox(values: [
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", // initial
            "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC", // after 1st keystroke
            targetUUID,                         // after 2nd keystroke — match!
        ])

        let service = TerminalJumpService(
            applicationResolver: { id in
                id == "dev.warp.Warp-Stable" ? URL(fileURLWithPath: "/Applications/Warp.app") : nil
            },
            appRunningChecker: { id in id == "dev.warp.Warp-Stable" },
            openAction: { arguments in openedArguments.values.append(arguments) },
            appleScriptRunner: { _ in "" },
            warpFocusedPaneReader: { readSequence.next() },
            warpTabCountReader: { 4 },
            warpKeystroker: keystroker,
            warpFrontmostChecker: { true }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Warp",
                workspaceName: "demo",
                paneTitle: "Claude demo",
                workingDirectory: "/Users/u/demo",
                warpPaneUUID: targetUUID
            )
        )

        #expect(result == "Focused the matching Warp tab.")
        #expect(keystroker.callCount == 2)
        #expect(openedArguments.values == [["-b", "dev.warp.Warp-Stable"]])
    }

    @Test
    func warpJumpCapsOutAfterTabCountPlusTwoAndReturnsBestEffortMessage() throws {
        let keystroker = KeystrokeInjectorSpy()
        let service = TerminalJumpService(
            applicationResolver: { id in
                id == "dev.warp.Warp-Stable" ? URL(fileURLWithPath: "/Applications/Warp.app") : nil
            },
            appRunningChecker: { id in id == "dev.warp.Warp-Stable" },
            openAction: { _ in },
            appleScriptRunner: { _ in "" },
            warpFocusedPaneReader: { "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" },  // never matches
            warpTabCountReader: { 3 },
            warpKeystroker: keystroker,
            warpFrontmostChecker: { true }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Warp",
                workspaceName: "demo",
                paneTitle: "Claude demo",
                workingDirectory: "/Users/u/demo",
                warpPaneUUID: "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"
            )
        )

        #expect(result == "Activated Warp but could not confirm precision focus.")
        #expect(keystroker.callCount == 5)  // tabCount (3) + 2
    }

    @Test
    func warpJumpWithNilWarpPaneUUIDFallsBackToAppActivation() throws {
        let keystroker = KeystrokeInjectorSpy()
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            applicationResolver: { id in
                id == "dev.warp.Warp-Stable" ? URL(fileURLWithPath: "/Applications/Warp.app") : nil
            },
            appRunningChecker: { id in id == "dev.warp.Warp-Stable" },
            openAction: { arguments in openedArguments.values.append(arguments) },
            appleScriptRunner: { _ in "" },
            warpFocusedPaneReader: { "SHOULD-NOT-BE-READ" },
            warpTabCountReader: { 3 },
            warpKeystroker: keystroker,
            warpFrontmostChecker: { true }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Warp",
                workspaceName: "demo",
                paneTitle: "Claude demo",
                workingDirectory: "/Users/u/demo",
                warpPaneUUID: nil
            )
        )

        #expect(result == "Activated Warp. No precise pane mapping available.")
        #expect(keystroker.callCount == 0)
        #expect(openedArguments.values == [["-b", "dev.warp.Warp-Stable"]])
    }

    @Test
    func unknownTerminalAppFallsBackToFinderInsteadOfFirstInstalledTerminal() throws {
        let openedArguments = OpenedArgumentsBox()
        // Pretend iTerm is installed. Without the "unknown" guard in
        // resolveTerminalApp, the silent "first installed known app" fallback
        // would return iTerm's descriptor and the cwd would end up being opened
        // via `open -b com.googlecode.iterm2 /path` (wrong terminal).
        let service = TerminalJumpService(
            applicationResolver: { bundleIdentifier in
                bundleIdentifier == "com.googlecode.iterm2" ? URL(fileURLWithPath: "/Applications/iTerm.app") : nil
            },
            appRunningChecker: { _ in false },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Unknown",
                workspaceName: "my-project",
                paneTitle: "",
                workingDirectory: "/tmp"
            )
        )

        #expect(openedArguments.values == [["/tmp"]])
        #expect(
            result.contains("Finder"),
            "Expected Finder fallback, got: \(result)"
        )
    }

    @Test
    func unrecognizedHostAppIsActivatedByName() throws {
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            applicationResolver: { _ in URL(fileURLWithPath: "/Applications/iTerm.app") },
            appRunningChecker: { _ in true },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" }
        )

        let result = try service.jump(
            to: JumpTarget(terminalApp: "Superset", workspaceName: "my-project", paneTitle: "", workingDirectory: "/tmp")
        )

        #expect(openedArguments.values == [["-a", "Superset"]])
        #expect(result == "Activated Superset.")
    }

    @Test
    func traeJumpActivatesRunningTraeCNApp() throws {
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            applicationResolver: { bundleIdentifier in
                bundleIdentifier == "cn.trae.app" ? URL(fileURLWithPath: "/Applications/Trae CN.app") : nil
            },
            appRunningChecker: { bundleIdentifier in
                bundleIdentifier == "cn.trae.app"
            },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Trae",
                workspaceName: "open-vibe-island",
                paneTitle: "Trae abc123",
                workingDirectory: "/Users/test/open-vibe-island"
            )
        )

        #expect(result == "Activated Trae.")
        #expect(openedArguments.values == [["-b", "cn.trae.app"]])
    }

    @Test
    func traeCNJumpPrefersCNBundleWhenBothTraeVariantsExist() throws {
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            applicationResolver: { bundleIdentifier in
                switch bundleIdentifier {
                case "com.trae.app":
                    return URL(fileURLWithPath: "/Applications/Trae.app")
                case "cn.trae.app":
                    return URL(fileURLWithPath: "/Applications/Trae CN.app")
                default:
                    return nil
                }
            },
            appRunningChecker: { bundleIdentifier in
                bundleIdentifier == "com.trae.app"
            },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Trae CN",
                workspaceName: "open-vibe-island",
                paneTitle: "Trae abc123"
            )
        )

        #expect(result == "Activated Trae. Exact pane targeting is still best-effort.")
        #expect(openedArguments.values == [["-b", "cn.trae.app"]])
    }

    @Test
    func codexAppJumpActivatesCodexDesktopApp() throws {
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            applicationResolver: { bundleIdentifier in
                bundleIdentifier == "com.openai.codex" ? URL(fileURLWithPath: "/Applications/Codex.app") : nil
            },
            appRunningChecker: { bundleIdentifier in
                bundleIdentifier == "com.openai.codex"
            },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Codex.app",
                workspaceName: "my-project",
                paneTitle: "",
                workingDirectory: "/Users/test/my-project"
            )
        )

        #expect(result == "Activated Codex.app.")
        #expect(openedArguments.values == [["-b", "com.openai.codex"]])
    }

    @Test
    func codexAppJumpOpensSpecificThreadWhenThreadIDProvided() throws {
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            applicationResolver: { bundleIdentifier in
                bundleIdentifier == "com.openai.codex" ? URL(fileURLWithPath: "/Applications/Codex.app") : nil
            },
            appRunningChecker: { bundleIdentifier in
                bundleIdentifier == "com.openai.codex"
            },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" }
        )

        let threadID = "019d9a98-d3ab-7060-95b2-0a435912da57"
        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Codex.app",
                workspaceName: "my-project",
                paneTitle: "",
                workingDirectory: "/Users/test/my-project",
                codexThreadID: threadID
            )
        )

        #expect(result == "Focused the Codex.app conversation.")
        #expect(openedArguments.values == [["codex://threads/\(threadID)"]])
    }

    @Test
    func claudeAppJumpOpensSpecificSessionWhenDesktopSessionResolves() throws {
        let openedArguments = OpenedArgumentsBox()
        let cliSessionID = "ef3908a9-1149-44fb-9616-8bf003f93daa"
        let desktopSessionID = "local_eb34f765-d478-44a2-8280-f581778da379"
        let service = TerminalJumpService(
            applicationResolver: { bundleIdentifier in
                bundleIdentifier == "com.anthropic.claudefordesktop"
                    ? URL(fileURLWithPath: "/Applications/Claude.app")
                    : nil
            },
            appRunningChecker: { bundleIdentifier in
                bundleIdentifier == "com.anthropic.claudefordesktop"
            },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" },
            claudeDesktopSessionResolver: { requested in
                requested == cliSessionID ? desktopSessionID : nil
            }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Claude.app",
                workspaceName: "my-project",
                paneTitle: "Claude ef3908a9",
                workingDirectory: "/Users/test/my-project",
                claudeSessionID: cliSessionID
            )
        )

        #expect(result == "Focused the Claude.app session.")
        #expect(openedArguments.values == [["claude://code/continue?session=\(desktopSessionID)"]])
    }

    @Test
    func claudeAppJumpFallsBackToActivationWhenDesktopSessionUnknown() throws {
        let openedArguments = OpenedArgumentsBox()
        let service = TerminalJumpService(
            applicationResolver: { bundleIdentifier in
                bundleIdentifier == "com.anthropic.claudefordesktop"
                    ? URL(fileURLWithPath: "/Applications/Claude.app")
                    : nil
            },
            appRunningChecker: { bundleIdentifier in
                bundleIdentifier == "com.anthropic.claudefordesktop"
            },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" },
            claudeDesktopSessionResolver: { _ in nil }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Claude.app",
                workspaceName: "my-project",
                paneTitle: "Claude ef3908a9",
                workingDirectory: "/Users/test/my-project",
                claudeSessionID: "ef3908a9-1149-44fb-9616-8bf003f93daa"
            )
        )

        #expect(result == "Activated Claude.")
        #expect(openedArguments.values == [["-b", "com.anthropic.claudefordesktop"]])
    }

    @Test
    func traeCNJumpFallsBackToWorkspaceViaTraeCLI() throws {
        let openedArguments = OpenedArgumentsBox()
        let processInvocations = ProcessInvocationBox()
        let service = TerminalJumpService(
            applicationResolver: { bundleIdentifier in
                bundleIdentifier == "cn.trae.app" ? URL(fileURLWithPath: "/Applications/Trae CN.app") : nil
            },
            appRunningChecker: { _ in false },
            openAction: { arguments in
                openedArguments.values.append(arguments)
            },
            appleScriptRunner: { _ in "" },
            processRunner: { executable, arguments in
                processInvocations.values.append((executable, arguments))
                return true
            }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Trae CN",
                workspaceName: "open-vibe-island",
                paneTitle: "Trae abc123",
                workingDirectory: "/Users/test/open-vibe-island"
            )
        )

        #expect(result == "Focused the matching Trae workspace.")
        #expect(openedArguments.values.isEmpty)
        #expect(processInvocations.values.count == 1)
        #expect(processInvocations.values.first?.0 == "trae")
        #expect(processInvocations.values.first?.1 == ["-r", "/Users/test/open-vibe-island"])
    }
}

final class ReadSequenceBox: @unchecked Sendable {
    private var values: [String?]
    init(values: [String?]) { self.values = values }
    func next() -> String? {
        guard !values.isEmpty else { return nil }
        return values.removeFirst()
    }
}

private struct LiveGhosttyTerminal: Equatable {
    let id: String
    let workingDirectory: String
    let title: String
}

private let fieldSeparator = "\u{1f}"
private let recordSeparator = "\u{1e}"

private func liveGhosttyTerminals() throws -> [LiveGhosttyTerminal] {
    let script = """
    tell application "Ghostty"
        if not (it is running) then return ""
        set outputRecords to {}
        repeat with aWindow in windows
            repeat with aTab in tabs of aWindow
                repeat with aTerminal in terminals of aTab
                    set end of outputRecords to (id of aTerminal as text) & "\(fieldSeparator)" & (working directory of aTerminal as text) & "\(fieldSeparator)" & (name of aTerminal as text)
                end repeat
            end repeat
        end repeat
        set previousDelimiters to AppleScript's text item delimiters
        set AppleScript's text item delimiters to "\(recordSeparator)"
        set joinedOutput to outputRecords as text
        set AppleScript's text item delimiters to previousDelimiters
        return joinedOutput
    end tell
    """

    let output = try runAppleScript(script)
    if output.isEmpty {
        return []
    }

    return output
        .components(separatedBy: recordSeparator)
        .compactMap { record in
            let fields = record.components(separatedBy: fieldSeparator)
            guard fields.count == 3 else {
                return nil
            }

            return LiveGhosttyTerminal(id: fields[0], workingDirectory: fields[1], title: fields[2])
        }
}

private func focusedGhosttyTerminalID() throws -> String {
    let script = """
    tell application "Ghostty"
        if not (it is running) then return ""
        return id of focused terminal of selected tab of front window as text
    end tell
    """

    return try runAppleScript(script)
}

private func runAppleScript(_ script: String) throws -> String {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    task.arguments = ["-e", script]

    let outputPipe = Pipe()
    let errorPipe = Pipe()
    task.standardOutput = outputPipe
    task.standardError = errorPipe

    try task.run()
    task.waitUntilExit()

    let output = String(data: outputPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

    guard task.terminationStatus == 0 else {
        let stderr = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let message = stderr.isEmpty ? "AppleScript command failed." : stderr
        throw NSError(
            domain: "TerminalJumpServiceTests",
            code: Int(task.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    return output
}
