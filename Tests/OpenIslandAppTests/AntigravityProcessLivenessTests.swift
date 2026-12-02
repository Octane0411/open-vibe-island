import Foundation
import Testing
@testable import OpenIslandApp
@testable import OpenIslandCore

@MainActor
struct AntigravityProcessLivenessTests {
    @Test
    func discoveryDetectsAgyCLIBinaryAndIgnoresUnrelatedProcesses() {
        let discovery = ActiveAgentProcessDiscovery { executablePath, arguments in
            if executablePath == "/bin/ps" {
                return """
                  501 401 ttys003 /opt/homebrew/bin/agy
                  502 1 ?? /Users/user/.gemini/config/plugins/agy-floating-hud/macos/AgyFloatingHud
                  401 900 ttys003 -/bin/zsh
                  900 1 ?? /Applications/Ghostty.app/Contents/MacOS/ghostty
                """
            }

            guard executablePath == "/usr/sbin/lsof",
                  arguments.dropFirst(2).first == "501" else {
                return nil
            }

            return """
            fcwd
            n/tmp/agy-work
            """
        }

        let snapshots = discovery.discover().filter { $0.tool == .antigravity }
        #expect(snapshots == [
            .init(
                tool: .antigravity,
                sessionID: nil,
                workingDirectory: "/tmp/agy-work",
                terminalTTY: "/dev/ttys003",
                terminalApp: "Ghostty"
            ),
        ])
    }

    @Test
    func desktopSessionStaysAliveWhileAppRunningUntilStale() {
        let coordinator = ProcessMonitoringCoordinator()
        var state = SessionState()
        let freshDate = Date.now.addingTimeInterval(-30)
        let staleDate = Date.now.addingTimeInterval(-900)

        state.apply(
            .sessionStarted(
                SessionStarted(
                    sessionID: "ag-fresh",
                    title: "Antigravity · repo",
                    tool: .antigravity,
                    origin: .live,
                    initialPhase: .completed,
                    summary: "Done",
                    timestamp: freshDate,
                    jumpTarget: JumpTarget(
                        terminalApp: "Antigravity",
                        workspaceName: "repo",
                        paneTitle: "Antigravity ag-fresh",
                        workingDirectory: "/tmp/repo"
                    )
                )
            )
        )
        state.apply(
            .sessionStarted(
                SessionStarted(
                    sessionID: "ag-stale",
                    title: "Antigravity · old",
                    tool: .antigravity,
                    origin: .live,
                    initialPhase: .completed,
                    summary: "Old",
                    timestamp: staleDate,
                    jumpTarget: JumpTarget(
                        terminalApp: "Antigravity",
                        workspaceName: "old",
                        paneTitle: "Antigravity ag-stale",
                        workingDirectory: "/tmp/old"
                    )
                )
            )
        )
        coordinator.stateAccessor = { state }

        let aliveWhileRunning = coordinator.sessionIDsWithAliveProcesses(
            activeProcesses: [],
            isCodexAppRunning: false,
            isOpenCodeAppRunning: false,
            isAntigravityAppRunning: true
        )
        #expect(aliveWhileRunning.contains("ag-fresh"))
        #expect(!aliveWhileRunning.contains("ag-stale"))

        let aliveWhenQuit = coordinator.sessionIDsWithAliveProcesses(
            activeProcesses: [],
            isCodexAppRunning: false,
            isOpenCodeAppRunning: false,
            isAntigravityAppRunning: false
        )
        #expect(!aliveWhenQuit.contains("ag-fresh"))
    }

    @Test
    func agyCLISessionFollowsProcessPresenceNotDesktopApp() {
        let coordinator = ProcessMonitoringCoordinator()
        var state = SessionState()
        state.apply(
            .sessionStarted(
                SessionStarted(
                    sessionID: "agy-cli-1",
                    title: "Antigravity · cli",
                    tool: .antigravity,
                    origin: .live,
                    initialPhase: .running,
                    summary: "Working",
                    timestamp: .now,
                    jumpTarget: JumpTarget(
                        terminalApp: "Ghostty",
                        workspaceName: "cli",
                        paneTitle: "agy",
                        workingDirectory: "/tmp/cli",
                        terminalTTY: "/dev/ttys003"
                    )
                )
            )
        )
        coordinator.stateAccessor = { state }

        let withoutProcess = coordinator.sessionIDsWithAliveProcesses(
            activeProcesses: [],
            isCodexAppRunning: false,
            isOpenCodeAppRunning: false,
            isAntigravityAppRunning: true
        )
        #expect(!withoutProcess.contains("agy-cli-1"))

        let withProcess = coordinator.sessionIDsWithAliveProcesses(
            activeProcesses: [
                .init(
                    tool: .antigravity,
                    sessionID: nil,
                    workingDirectory: "/tmp/cli",
                    terminalTTY: "/dev/ttys003",
                    terminalApp: "Ghostty"
                ),
            ],
            isCodexAppRunning: false,
            isOpenCodeAppRunning: false,
            isAntigravityAppRunning: false
        )
        #expect(withProcess.contains("agy-cli-1"))
    }

    @Test
    func jumpServiceActivatesAntigravityByBundleIdentifier() throws {
        final class OpenedArgsBox: @unchecked Sendable {
            var calls: [[String]] = []
        }

        let opened = OpenedArgsBox()
        let service = TerminalJumpService(
            applicationResolver: { bundleID in
                bundleID == "com.google.antigravity"
                    ? URL(fileURLWithPath: "/Applications/Antigravity.app")
                    : nil
            },
            appRunningChecker: { $0 == "com.google.antigravity" },
            openAction: { args in
                opened.calls.append(args)
            }
        )

        let result = try service.jump(
            to: JumpTarget(
                terminalApp: "Antigravity",
                workspaceName: "repo",
                paneTitle: "Antigravity conv-1",
                workingDirectory: "/tmp/repo"
            )
        )

        #expect(result == "Activated Antigravity.")
        #expect(opened.calls == [["-b", "com.google.antigravity"]])
    }
}
