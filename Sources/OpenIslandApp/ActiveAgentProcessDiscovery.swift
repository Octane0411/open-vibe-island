import Foundation
import OpenIslandCore

struct ActiveAgentProcessDiscovery {
    private static let processCommandTimeout: TimeInterval = 0.5
    private static let lsofCommandTimeout: TimeInterval = 0.2

    private final class OutputBox: @unchecked Sendable {
        var data = Data()
    }

    struct ProcessSnapshot: Equatable, Sendable {
        var tool: AgentTool
        var sessionID: String?
        var workingDirectory: String?
        var terminalTTY: String?
        var terminalApp: String?
        var transcriptPath: String?
        var tmuxTarget: String?
        var tmuxSocketPath: String?

        init(
            tool: AgentTool,
            sessionID: String?,
            workingDirectory: String?,
            terminalTTY: String?,
            terminalApp: String? = nil,
            transcriptPath: String? = nil,
            tmuxTarget: String? = nil,
            tmuxSocketPath: String? = nil
        ) {
            self.tool = tool
            self.sessionID = sessionID
            self.workingDirectory = workingDirectory
            self.terminalTTY = terminalTTY
            self.terminalApp = terminalApp
            self.transcriptPath = transcriptPath
            self.tmuxTarget = tmuxTarget
            self.tmuxSocketPath = tmuxSocketPath
        }
    }

    private struct RunningProcess {
        var pid: String
        var parentPID: String
        var terminalTTY: String?
        var command: String
    }

    typealias CommandRunner = @Sendable (_ executablePath: String, _ arguments: [String]) -> String?

    private let commandRunner: CommandRunner

    init(commandRunner: @escaping CommandRunner = Self.commandOutput) {
        self.commandRunner = commandRunner
    }

    func discover() -> [ProcessSnapshot] {
        let processes = runningProcesses()
        guard !processes.isEmpty else {
            return []
        }

        let processesByPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0) })

        var snapshots: [ProcessSnapshot] = []
        var claimedKeys: Set<String> = []

        for process in processes {
            // Most agent detection requires a TTY (terminal-attached process).
            // OpenCode is an exception: it can run inside IDE integrated terminals
            // that don't expose a TTY in `ps` output. Let OpenCode processes
            // through so the liveness fallback can keep their sessions alive.
            // Hermes TUI/gateway processes are also TTY-less, so without this
            // exemption they would be filtered out and their hook-managed
            // sessions could be evicted by the liveness polls.
            // ZCode is an Electron app whose processes never carry a TTY.
            if process.terminalTTY == nil
                && !isOpenCodeProcess(command: process.command)
                && !isHermesProcess(command: process.command)
                && !isZcodeProcess(command: process.command)
                && antigravityProcessSurface(command: process.command) == nil {
                continue
            }

            if isCodexProcess(command: process.command) {
                guard let snapshot = codexSnapshot(for: process, processesByPID: processesByPID) else {
                    continue
                }

                let claimKey = "codex:\(snapshot.sessionID ?? process.pid)"
                guard claimedKeys.insert(claimKey).inserted else {
                    continue
                }

                snapshots.append(snapshot)
                continue
            }

            if isClaudeProcess(command: process.command) {
                guard let snapshot = claudeSnapshot(for: process, processesByPID: processesByPID) else {
                    continue
                }

                let claimKey = "claude:\(snapshot.sessionID ?? snapshot.terminalTTY ?? snapshot.workingDirectory ?? process.pid)"
                guard claimedKeys.insert(claimKey).inserted else {
                    continue
                }

                snapshots.append(snapshot)
                continue
            }

            if isCursorAgentProcess(command: process.command) {
                guard let snapshot = cursorSnapshot(for: process, processesByPID: processesByPID) else {
                    continue
                }

                let claimKey: String
                if let sessionID = snapshot.sessionID {
                    claimKey = "cursor:\(sessionID)"
                } else {
                    claimKey = [
                        "cursor",
                        snapshot.terminalTTY,
                        snapshot.workingDirectory,
                        process.pid,
                    ]
                    .compactMap { $0 }
                    .joined(separator: ":")
                }
                guard claimedKeys.insert(claimKey).inserted else {
                    continue
                }

                snapshots.append(snapshot)
                continue
            }

            if isOpenCodeProcess(command: process.command) {
                let lsofOutput = lsofOutput(pid: process.pid)
                let cwd = lsofOutput.flatMap(workingDirectory(from:))

                // Deduplicate by TTY and working directory instead of PID.
                // Wrappers like `npm exec` and their child `node` process share the same TTY and CWD.
                // Treat a missing cwd as a wildcard for the TTY to match existing claims, but let concrete cwd overwrite wildcard.
                let ttyId = process.terminalTTY ?? process.pid
                
                if cwd == nil {
                    // Only insert wildcard if no concrete claim exists for this TTY.
                    if claimedKeys.contains(where: { $0.hasPrefix("opencode:\(ttyId):") && $0 != "opencode:\(ttyId):" }) {
                        continue
                    }
                } else {
                    // Concrete CWD: remove any existing wildcard claim for this TTY before claiming.
                    if claimedKeys.remove("opencode:\(ttyId):") != nil {
                        // Also remove the orphaned snapshot that was previously appended.
                        snapshots.removeAll {
                            $0.tool == .openCode && $0.terminalTTY == process.terminalTTY && $0.workingDirectory == nil
                        }
                    }
                }

                let claimKey = "opencode:\(ttyId):\(cwd ?? "")"
                guard claimedKeys.insert(claimKey).inserted else {
                    continue
                }

                var snapshot = ProcessSnapshot(
                    tool: .openCode,
                    sessionID: nil,
                    workingDirectory: cwd,
                    terminalTTY: process.terminalTTY,
                    terminalApp: terminalApp(for: process, processesByPID: processesByPID)
                )

                if snapshot.terminalApp == nil, let agentTTY = process.terminalTTY {
                    if let (tmuxTarget, hostTerminalApp, socketPath) = resolveTmuxInfo(
                        agentTTY: agentTTY,
                        processes: processesByPID.values.map { $0 },
                        processesByPID: processesByPID
                    ) {
                        snapshot.terminalApp = hostTerminalApp
                        snapshot.tmuxTarget = tmuxTarget
                        snapshot.tmuxSocketPath = socketPath
                    }
                }

                snapshots.append(snapshot)
                continue
            }

            if isGeminiProcess(command: process.command) {
                let claimKey = "gemini:\(process.pid)"
                guard claimedKeys.insert(claimKey).inserted else {
                    continue
                }

                let lsofOutput = lsofOutput(pid: process.pid)
                snapshots.append(ProcessSnapshot(
                    tool: .geminiCLI,
                    sessionID: nil,
                    workingDirectory: lsofOutput.flatMap(workingDirectory(from:)),
                    terminalTTY: process.terminalTTY,
                    terminalApp: terminalApp(for: process, processesByPID: processesByPID)
                ))
                continue
            }

            if isKimiProcess(command: process.command) {
                let claimKey = "kimi:\(process.pid)"
                guard claimedKeys.insert(claimKey).inserted else {
                    continue
                }

                let lsofOutput = lsofOutput(pid: process.pid)
                snapshots.append(ProcessSnapshot(
                    tool: .kimiCLI,
                    sessionID: nil,
                    workingDirectory: lsofOutput.flatMap(workingDirectory(from:)),
                    terminalTTY: process.terminalTTY,
                    terminalApp: terminalApp(for: process, processesByPID: processesByPID)
                ))
                continue
            }

            if let antigravitySurface = antigravityProcessSurface(command: process.command) {
                let claimKey = "antigravity:\(antigravitySurface.rawValue):\(process.pid)"
                guard claimedKeys.insert(claimKey).inserted else {
                    continue
                }

                switch antigravitySurface {
                case .desktop:
                    snapshots.append(ProcessSnapshot(
                        tool: .antigravity,
                        sessionID: nil,
                        workingDirectory: nil,
                        terminalTTY: nil,
                        terminalApp: AntigravityRuntime.desktopAppName
                    ))
                case .ide:
                    snapshots.append(ProcessSnapshot(
                        tool: .antigravity,
                        sessionID: nil,
                        workingDirectory: nil,
                        terminalTTY: nil,
                        terminalApp: AntigravityRuntime.ideAppName
                    ))
                case .cli:
                    let lsofOutput = lsofOutput(pid: process.pid)
                    snapshots.append(ProcessSnapshot(
                        tool: .antigravity,
                        sessionID: nil,
                        workingDirectory: lsofOutput.flatMap(workingDirectory(from:)),
                        terminalTTY: process.terminalTTY,
                        terminalApp: terminalApp(for: process, processesByPID: processesByPID)
                    ))
                }
                continue
            }

            if isGrokProcess(command: process.command) {
                let claimKey = "grok:\(process.pid)"
                guard claimedKeys.insert(claimKey).inserted else {
                    continue
                }

                let lsofOutput = lsofOutput(pid: process.pid)
                snapshots.append(ProcessSnapshot(
                    tool: .grokBuild,
                    sessionID: nil,
                    workingDirectory: lsofOutput.flatMap(workingDirectory(from:)),
                    terminalTTY: process.terminalTTY,
                    terminalApp: terminalApp(for: process, processesByPID: processesByPID)
                ))
                continue
            }

            if isZcodeProcess(command: process.command) {
                // One snapshot for the whole app: every ZCode session lives in
                // the same Electron process, so per-session liveness is
                // hook-driven (same fallback shape as Kimi).
                let claimKey = "zcode:\(process.pid)"
                guard claimedKeys.insert(claimKey).inserted else {
                    continue
                }

                snapshots.append(ProcessSnapshot(
                    tool: .zcode,
                    sessionID: nil,
                    workingDirectory: nil,
                    terminalTTY: nil,
                    terminalApp: terminalApp(for: process, processesByPID: processesByPID)
                ))
                continue
            }

            if isHermesProcess(command: process.command) {
                let claimKey = "hermes:\(process.pid)"
                guard claimedKeys.insert(claimKey).inserted else {
                    continue
                }

                let lsofOutput = lsofOutput(pid: process.pid)
                snapshots.append(ProcessSnapshot(
                    tool: .hermes,
                    sessionID: nil,
                    workingDirectory: lsofOutput.flatMap(workingDirectory(from:)),
                    terminalTTY: process.terminalTTY,
                    terminalApp: terminalApp(for: process, processesByPID: processesByPID)
                ))
                continue
            }

            if let piAgent = piAgentVariant(command: process.command) {
                let claimKey = "\(piAgent.rawValue):\(process.pid)"
                guard claimedKeys.insert(claimKey).inserted else {
                    continue
                }

                let lsofOutput = lsofOutput(pid: process.pid)
                snapshots.append(ProcessSnapshot(
                    tool: piAgent.tool,
                    sessionID: nil,
                    workingDirectory: lsofOutput.flatMap(workingDirectory(from:)),
                    terminalTTY: process.terminalTTY,
                    terminalApp: terminalApp(for: process, processesByPID: processesByPID)
                ))
                continue
            }
        }

        return snapshots
    }

    private func runningProcesses() -> [RunningProcess] {
        guard let output = commandRunner("/bin/ps", ["-Ao", "pid=,ppid=,tty=,command="]) else {
            return []
        }

        return output
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> RunningProcess? in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    return nil
                }

                let components = trimmed.split(maxSplits: 3, whereSeparator: \.isWhitespace)
                guard components.count == 4 else {
                    return nil
                }

                let pid = String(components[0])
                let parentPID = String(components[1])
                let tty = normalizedTTY(String(components[2]))
                let command = String(components[3]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !command.isEmpty else {
                    return nil
                }

                return RunningProcess(pid: pid, parentPID: parentPID, terminalTTY: tty, command: command)
            }
    }

    private func codexSnapshot(
        for process: RunningProcess,
        processesByPID: [String: RunningProcess]
    ) -> ProcessSnapshot? {
        guard let lsofOutput = lsofOutput(pid: process.pid),
              let transcriptPath = bestCodexTranscriptPath(in: lsofOutput),
              let sessionID = firstUUID(in: transcriptPath) else {
            return nil
        }

        var snapshot = ProcessSnapshot(
            tool: .codex,
            sessionID: sessionID,
            workingDirectory: workingDirectory(from: lsofOutput),
            terminalTTY: process.terminalTTY,
            terminalApp: terminalApp(for: process, processesByPID: processesByPID)
        )

        // If terminalApp is nil and we have a TTY, try to resolve tmux info
        if snapshot.terminalApp == nil, let agentTTY = process.terminalTTY {
            if let (tmuxTarget, hostTerminalApp, socketPath) = resolveTmuxInfo(
                agentTTY: agentTTY,
                processes: processesByPID.values.map { $0 },
                processesByPID: processesByPID
            ) {
                snapshot.terminalApp = hostTerminalApp
                snapshot.tmuxTarget = tmuxTarget
                snapshot.tmuxSocketPath = socketPath
            }
        }

        return snapshot
    }

    private func cursorSnapshot(
        for process: RunningProcess,
        processesByPID: [String: RunningProcess]
    ) -> ProcessSnapshot? {
        let lsofOutput = lsofOutput(pid: process.pid)
        let workingDirectory = lsofOutput.flatMap(workingDirectory(from:))
        let sessionID = lsofOutput.flatMap(cursorConversationID(in:))

        guard workingDirectory != nil || sessionID != nil else {
            return nil
        }

        var snapshot = ProcessSnapshot(
            tool: .cursor,
            sessionID: sessionID,
            workingDirectory: workingDirectory,
            terminalTTY: process.terminalTTY,
            terminalApp: terminalApp(for: process, processesByPID: processesByPID)
        )

        if snapshot.terminalApp == nil, let agentTTY = process.terminalTTY {
            if let (tmuxTarget, hostTerminalApp, socketPath) = resolveTmuxInfo(
                agentTTY: agentTTY,
                processes: processesByPID.values.map { $0 },
                processesByPID: processesByPID
            ) {
                snapshot.terminalApp = hostTerminalApp
                snapshot.tmuxTarget = tmuxTarget
                snapshot.tmuxSocketPath = socketPath
            }
        }

        return snapshot
    }

    private func bestCodexTranscriptPath(in lsofOutput: String) -> String? {
        let paths = allMatchingPaths(in: lsofOutput, containing: "/.codex/sessions/", suffix: ".jsonl")
        guard !paths.isEmpty else {
            return nil
        }

        return paths.max {
            codexRolloutSortKey(for: $0) < codexRolloutSortKey(for: $1)
        }
    }

    private func codexRolloutSortKey(for path: String) -> String {
        URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }

    private func isClaudeSubagentWorktree(_ path: String) -> Bool {
        path.contains("/.claude/worktrees/agent-")
    }

    private func claudeSnapshot(
        for process: RunningProcess,
        processesByPID: [String: RunningProcess]
    ) -> ProcessSnapshot? {
        let lsofOutput = lsofOutput(pid: process.pid)
        let workingDirectory = lsofOutput.flatMap(workingDirectory(from:))

        // Subagent processes run in .claude/worktrees/agent-*/ directories.
        // They are tracked as metadata on the parent session, not as separate sessions.
        if let cwd = workingDirectory, isClaudeSubagentWorktree(cwd) {
            return nil
        }

        let transcriptPath = lsofOutput.flatMap {
            bestClaudeTranscriptPath(in: $0, workingDirectory: workingDirectory)
        }
        let sessionID = transcriptPath.flatMap(firstUUID(in:))
            ?? claudeSessionID(from: process.command)

        guard workingDirectory != nil || sessionID != nil else {
            return nil
        }

        var snapshot = ProcessSnapshot(
            tool: .claudeCode,
            sessionID: sessionID,
            workingDirectory: workingDirectory,
            terminalTTY: process.terminalTTY,
            terminalApp: terminalApp(for: process, processesByPID: processesByPID),
            transcriptPath: transcriptPath
        )

        // If terminalApp is nil and we have a TTY, try to resolve tmux info
        if snapshot.terminalApp == nil, let agentTTY = process.terminalTTY {
            if let (tmuxTarget, hostTerminalApp, socketPath) = resolveTmuxInfo(
                agentTTY: agentTTY,
                processes: processesByPID.values.map { $0 },
                processesByPID: processesByPID
            ) {
                snapshot.terminalApp = hostTerminalApp
                snapshot.tmuxTarget = tmuxTarget
                snapshot.tmuxSocketPath = socketPath
            }
        }

        return snapshot
    }

    private func bestClaudeTranscriptPath(in lsofOutput: String, workingDirectory: String?) -> String? {
        let paths = allMatchingPaths(in: lsofOutput, containing: "/.claude/projects/", suffix: ".jsonl")
        guard !paths.isEmpty else {
            return nil
        }

        if paths.count == 1 {
            return paths[0]
        }

        if let cwd = workingDirectory {
            let encodedCWD = cwd.replacingOccurrences(of: "/", with: "-")
            if let preferred = paths.first(where: { $0.contains(encodedCWD) }) {
                return preferred
            }
        }

        return paths.first
    }

    private func allMatchingPaths(in lsofOutput: String, containing fragment: String, suffix: String) -> [String] {
        var results: [String] = []
        for line in lsofOutput.split(whereSeparator: \.isNewline) {
            guard line.first == "n" else {
                continue
            }

            let value = String(line.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.contains(fragment), value.hasSuffix(suffix) else {
                continue
            }

            results.append(value)
        }

        return results
    }

    private func cursorConversationID(in lsofOutput: String) -> String? {
        for line in lsofOutput.split(whereSeparator: \.isNewline) {
            guard line.first == "n" else {
                continue
            }

            let value = String(line.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.contains("/.cursor/chats/"),
                  value.contains("/store.db"),
                  let conversationID = firstUUID(in: value) else {
                continue
            }

            return conversationID
        }

        return nil
    }

    private func terminalApp(
        for process: RunningProcess,
        processesByPID: [String: RunningProcess]
    ) -> String? {
        var currentParentPID = process.parentPID
        var visited: Set<String> = []

        while !currentParentPID.isEmpty,
              currentParentPID != "0",
              currentParentPID != "1",
              visited.insert(currentParentPID).inserted,
              let parent = processesByPID[currentParentPID] {
            if let terminalApp = recognizedTerminalApp(for: parent.command) {
                return terminalApp
            }

            currentParentPID = parent.parentPID
        }

        return nil
    }

    private func recognizedTerminalApp(for command: String) -> String? {
        let lowered = command.lowercased()

        if lowered.contains("/codex.app/contents/macos/") {
            return "Codex.app"
        }

        if lowered.contains("/cmux.app/contents/macos/cmux") {
            return "cmux"
        }

        // Rex shells are children of the Rex Server process, not Rex.app.
        if lowered.contains("/rex server.app/contents/macos/rex") {
            return "Rex"
        }

        if lowered.contains("/ghostty.app/contents/macos/ghostty") || lowered.hasSuffix("/ghostty") {
            return "Ghostty"
        }

        if lowered.contains("/terminal.app/contents/macos/terminal") {
            return "Terminal"
        }

        if lowered.contains("/iterm.app/contents/macos/iterm2") {
            return "iTerm"
        }

        if lowered.contains("/kaku.app/contents/macos/kaku-gui") || lowered.hasSuffix("/kaku-gui") {
            return "Kaku"
        }

        if lowered.contains("/wezterm.app/contents/macos/wezterm-gui") || lowered.hasSuffix("/wezterm-gui") {
            return "WezTerm"
        }

        if lowered.contains("/warp.app/") || lowered.hasSuffix("/warp") {
            return "Warp"
        }

        if lowered.hasSuffix("/zellij") {
            return "Zellij"
        }

        // VS Code family — check forks BEFORE plain VS Code so fork apps that
        // retain the upstream "Code Helper" naming inside their Electron
        // framework aren't misidentified as VS Code (#415).
        if lowered.contains("/antigravity ide.app/") {
            return AntigravityRuntime.ideAppName
        }
        if lowered.contains("/antigravity.app/") {
            return AntigravityRuntime.desktopAppName
        }
        if lowered.contains("/cursor.app/") {
            return "Cursor"
        }
        if lowered.contains("/windsurf.app/") {
            return "Windsurf"
        }
        if lowered.contains("/trae.app/") {
            return "Trae"
        }
        // Zed ships as Zed.app / Zed Preview.app; both live under …/Zed*.app/
        if lowered.contains("/zed.app/")
            || lowered.contains("/zed preview.app/")
            || lowered.hasSuffix("/zed") {
            return "Zed"
        }
        // Conductor's agents run under the conductor-runtime sidecar and the
        // Conductor.app bundle, not a terminal.
        if lowered.contains("/conductor.app/contents/macos/")
            || lowered.contains("/com.conductor.app/") {
            return "Conductor"
        }
        // T3 Code (stable and Nightly) runs its server, and the agents it
        // spawns, from inside the app bundle rather than a terminal.
        if lowered.contains("/t3 code.app/contents/")
            || lowered.contains("/t3 code (nightly).app/contents/") {
            return "T3 Code"
        }
        if lowered.contains("/qoder.app/") {
            return "Qoder"
        }
        if lowered.contains("/zcode.app/contents/macos/zcode") {
            return "ZCode"
        }
        if lowered.contains("/codebuddy.app/") {
            return "CodeBuddy"
        }
        if lowered.contains("/visual studio code - insiders.app/") {
            return "VS Code Insiders"
        }
        if lowered.contains("/visual studio code.app/") {
            return "VS Code"
        }

        // JetBrains IDEs
        if lowered.contains("/intellij idea.app/") || lowered.contains("/idea.app/") {
            return "IntelliJ IDEA"
        }
        if lowered.contains("/webstorm.app/") {
            return "WebStorm"
        }
        if lowered.contains("/pycharm.app/") {
            return "PyCharm"
        }
        if lowered.contains("/goland.app/") {
            return "GoLand"
        }
        if lowered.contains("/clion.app/") {
            return "CLion"
        }
        if lowered.contains("/rubymine.app/") {
            return "RubyMine"
        }
        if lowered.contains("/phpstorm.app/") {
            return "PhpStorm"
        }
        if lowered.contains("/rider.app/") {
            return "Rider"
        }
        if lowered.contains("/rustrover.app/") {
            return "RustRover"
        }

        return nil
    }

    private func lsofOutput(pid: String) -> String? {
        commandRunner("/usr/sbin/lsof", ["-a", "-p", pid, "-Fn"])
    }

    private func workingDirectory(from lsofOutput: String) -> String? {
        let lines = lsofOutput.split(whereSeparator: \.isNewline).map(String.init)
        for index in lines.indices {
            guard lines[index] == "fcwd",
                  lines.indices.contains(index + 1) else {
                continue
            }

            let nextLine = lines[index + 1]
            guard nextLine.first == "n" else {
                continue
            }

            let value = String(nextLine.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            let decoded = HexEscapedUTF8.decodeIfNeeded(value)
            if decoded.hasPrefix("/") {
                return decoded
            }
        }

        return nil
    }

    private func firstUUID(in text: String) -> String? {
        let pattern = #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }

        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let matchRange = Range(match.range, in: text) else {
            return nil
        }

        return String(text[matchRange]).lowercased()
    }

    private func claudeSessionID(from command: String) -> String? {
        let tokens = command.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else {
            return nil
        }

        for index in tokens.indices {
            let token = tokens[index]

            if token == "--resume" || token == "-r" || token == "--session-id" {
                let nextIndex = tokens.index(after: index)
                guard tokens.indices.contains(nextIndex) else {
                    continue
                }

                if let sessionID = firstUUID(in: tokens[nextIndex]) {
                    return sessionID
                }
            }

            if token.hasPrefix("--resume=") || token.hasPrefix("--session-id=") {
                let value = String(token.split(separator: "=", maxSplits: 1).last ?? "")
                if let sessionID = firstUUID(in: value) {
                    return sessionID
                }
            }
        }

        return nil
    }

    private func normalizedTTY(_ rawValue: String?) -> String? {
        guard let rawValue else {
            return nil
        }

        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "??" else {
            return nil
        }

        if trimmed.hasPrefix("/dev/") {
            return trimmed
        }

        return "/dev/\(trimmed)"
    }

    private func isCodexProcess(command: String) -> Bool {
        let lowered = command.lowercased()
        guard let firstToken = lowered.split(separator: " ").first.map(String.init) else {
            return false
        }

        return firstToken == "codex"
            || firstToken.hasSuffix("/codex")
            || lowered.contains("/codex/codex")
    }

    private func isCursorAgentProcess(command: String) -> Bool {
        let lowered = command.lowercased()
        guard let firstToken = lowered.split(separator: " ").first.map(String.init) else {
            return false
        }

        return firstToken == "cursor-agent"
            || firstToken.hasSuffix("/cursor-agent")
    }

    private func isOpenCodeProcess(command: String) -> Bool {
        let lowered = command.lowercased()

        guard let firstToken = lowered.split(separator: " ").first.map(String.init) else {
            return false
        }

        // Fast path: explicitly launched as opencode or opencode-ai
        if firstToken == "opencode"
            || firstToken == "opencode-ai"
            || firstToken.hasSuffix("/opencode")
            || firstToken.hasSuffix("/opencode-ai")
        {
            return true
        }

        guard lowered.contains("opencode") else {
            return false
        }

        // Wrappers: npx, npm exec, yarn, pnpm dlx, bunx
        let isPackageRunner = firstToken == "npx" || firstToken.hasSuffix("/npx")
            || firstToken == "pnpx" || firstToken.hasSuffix("/pnpx")
            || firstToken == "bunx" || firstToken.hasSuffix("/bunx")
            || ((firstToken == "npm" || firstToken.hasSuffix("/npm")) && (lowered.contains(" exec ") || lowered.contains(" run ")))
            || ((firstToken == "pnpm" || firstToken.hasSuffix("/pnpm")) && (lowered.contains(" dlx ") || lowered.contains(" exec ") || lowered.contains(" run ")))
            || firstToken == "yarn" || firstToken.hasSuffix("/yarn")

        if isPackageRunner {
            let tokens = lowered.split(separator: " ")
            let packageIndex = tokens.firstIndex { token in
                if token.hasPrefix("@opencode-ai/") {
                    return true
                }
                let baseToken = token.hasPrefix("@") ? String(token) : (token.split(separator: "@").first.map(String.init) ?? String(token))
                return baseToken == "opencode" || baseToken == "opencode-ai"
            }
            
            if let packageIndex = packageIndex {
                let installLike: Set<Substring> = ["install", "i", "add", "remove", "rm", "uninstall", "update", "upgrade", "up", "unlink"]
                let isInstallCommand = tokens[..<packageIndex].contains(where: { installLike.contains($0) })
                if !isInstallCommand {
                    return true
                }
            }
        }

        // Node / Bun executing the specific CLI script
        let isNode = firstToken == "node" || firstToken.hasSuffix("/node") || firstToken == "bun" || firstToken.hasSuffix("/bun")
        if isNode && (
            lowered.contains("/opencode-ai/")
            || lowered.contains("/@opencode-ai/")
            || lowered.contains("/node_modules/opencode/")
            || lowered.contains("/node_modules/opencode-ai/")
            || lowered.contains("/node_modules/@opencode-ai/")
            || lowered.hasSuffix("/.bin/opencode")
            || lowered.contains("/.bin/opencode ")
            || lowered.hasSuffix("/.bin/opencode-ai")
            || lowered.contains("/.bin/opencode-ai ")
            || lowered.hasSuffix("/.bin/@opencode-ai")
            || lowered.contains("/.bin/@opencode-ai ")
        ) {
            return true
        }

        return false
    }

    /// Matches Antigravity Desktop App, Antigravity IDE, and Antigravity CLI (`agy`)
    /// executables strictly so unrelated scripts whose arguments mention
    /// `~/.gemini/antigravity/...` or names like `vagy`/`agyx`/`agy.py` do not match.
    private func antigravityProcessSurface(command: String) -> AntigravitySurface? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()

        if lowered.contains("/antigravity ide.app/contents/macos/")
            && !lowered.contains(" helper") {
            return .ide
        }
        if lowered.contains("/antigravity.app/contents/macos/antigravity")
            && !lowered.contains(" helper") {
            return .desktop
        }
        if let firstToken = lowered.split(separator: " ").first.map(String.init) {
            let binaryName = (firstToken as NSString).lastPathComponent
            if binaryName == "agy", firstToken == "agy" || firstToken.hasSuffix("/agy") {
                return .cli
            }
            if binaryName == "language_server" {
                let tokens = lowered.split(separator: " ").map(String.init)
                for (index, token) in tokens.enumerated() {
                    let value: String?
                    if token == "--app_data_dir", tokens.indices.contains(index + 1) {
                        value = tokens[index + 1]
                    } else if token.hasPrefix("--app_data_dir=") {
                        value = String(token.dropFirst("--app_data_dir=".count))
                    } else {
                        value = nil
                    }
                    switch value {
                    case "antigravity-cli": return .cli
                    case "antigravity-ide": return .ide
                    case "antigravity": return .desktop
                    default: break
                    }
                }
            }
        }
        return nil
    }

    private func isGeminiProcess(command: String) -> Bool {
        let lowered = command.lowercased()
        guard let firstToken = lowered.split(separator: " ").first.map(String.init) else {
            return false
        }

        return firstToken == "gemini"
            || firstToken.hasSuffix("/gemini")
            || lowered.contains("/bin/gemini")
            || lowered.contains("/google/gemini-cli")
            || lowered.contains("/@google/gemini-cli")
    }

    /// Matches the `kimi` CLI (Moonshot) entry-point. `kimi-info` / `kimi-mcp` /
    /// `kimi-term` / `kimi-vis` / `kimi-web` are auxiliary subcommands shipped
    /// alongside the main binary and must not be picked up as agent sessions.
    private func isKimiProcess(command: String) -> Bool {
        let lowered = command.lowercased()
        guard let firstToken = lowered.split(separator: " ").first.map(String.init) else {
            return false
        }

        let binaryName = (firstToken as NSString).lastPathComponent
        guard binaryName == "kimi" else {
            return false
        }

        return firstToken == "kimi" || firstToken.hasSuffix("/kimi")
    }

    /// Matches the Grok Build / Grok CLI entry-point (`grok` under `~/.grok/bin`
    /// or on PATH). Avoids matching incidental paths that merely contain the
    /// substring "grok".
    private func isGrokProcess(command: String) -> Bool {
        let lowered = command.lowercased()
        guard let firstToken = lowered.split(separator: " ").first.map(String.init) else {
            return false
        }

        let binaryName = (firstToken as NSString).lastPathComponent
        guard binaryName == "grok" else {
            return false
        }

        return firstToken == "grok" || firstToken.hasSuffix("/grok")
    }

    /// Matches ZCode sessions. ZCode is an Electron desktop app: all sessions
    /// run inside one app process whose command embeds the agent engine at
    /// `…/ZCode.app/Contents/Resources/glm/zcode.cjs`. The Electron helper
    /// processes share the framework naming and are matched by the same
    /// bundle-path substring.
    private func isZcodeProcess(command: String) -> Bool {
        let lowered = command.lowercased()
        return lowered.contains("/zcode.app/contents/resources/glm/zcode.cjs")
            || (lowered.hasSuffix("/zcode") && lowered.contains("/zcode.app/contents/macos/"))
    }

    /// Matches the Hermes Agent gateway (`python -m tui_gateway.entry`) and the
    /// Hermes TUI process (`node .../ui-tui/dist/entry.js`). Both run TTY-less
    /// under iTerm2/Terminal, and ps/lsof cannot recover Hermes' session ID,
    /// so the snapshot only anchors liveness — session identity comes from
    /// the hook channel.
    private func isHermesProcess(command: String) -> Bool {
        let lowered = command.lowercased()
        let tokens = lowered.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let executable = tokens.first else {
            return false
        }
        let executableName = (executable as NSString).lastPathComponent

        // The gateway runs as `python|python3[.x] -m tui_gateway.entry`; a bare
        // substring match would also admit unrelated commands such as
        // `grep tui_gateway.entry file`, which then keep sessions alive.
        if executableName == "python" || executableName.hasPrefix("python3") {
            for index in tokens.indices.dropLast()
            where tokens[index] == "-m" && tokens[index + 1] == "tui_gateway.entry" {
                return true
            }
            return false
        }

        guard lowered.contains("/ui-tui/dist/entry.js") else {
            return false
        }
        return executableName == "node"
    }

    private func piAgentVariant(command: String) -> PiAgentVariant? {
        let lowered = command.lowercased()
        guard let firstToken = lowered.split(separator: " ").first.map(String.init) else {
            return nil
        }
        let binaryName = (firstToken as NSString).lastPathComponent

        if binaryName == "omp"
            || lowered.contains("/@oh-my-pi/pi-coding-agent/")
            || lowered.contains("/node_modules/@oh-my-pi/pi-coding-agent/")
        {
            return .ohMyPi
        }

        if binaryName == "pi"
            || lowered.contains("/@earendil-works/pi-coding-agent/")
            || lowered.contains("/node_modules/@earendil-works/pi-coding-agent/")
        {
            return .pi
        }

        return nil
    }

    /// Returns `true` when the given `ps` command string belongs to a Claude Code process.
    /// Matches the official `~/.local/bin/claude` path as well as any absolute path whose
    /// last component is `claude` (e.g. `~/.codefuse/.../claude`).
    private func isClaudeProcess(command: String) -> Bool {
        let lowered = command.lowercased()
        if lowered.contains("/.local/bin/claude") {
            return true
        }

        guard let firstToken = lowered.split(separator: " ").first.map(String.init) else {
            return false
        }

        return firstToken == "claude"
            || firstToken.hasSuffix("/claude")
    }

    private static func commandOutput(executablePath: String, arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = Pipe()
        let completionGroup = DispatchGroup()
        completionGroup.enter()
        process.terminationHandler = { _ in
            completionGroup.leave()
        }
        let outputGroup = DispatchGroup()
        outputGroup.enter()
        let outputBox = OutputBox()
        DispatchQueue.global(qos: .utility).async {
            outputBox.data = outputPipe.fileHandleForReading.readDataToEndOfFile()
            outputGroup.leave()
        }
        let timeout: TimeInterval = executablePath.hasSuffix("/lsof")
            ? Self.lsofCommandTimeout
            : Self.processCommandTimeout

        do {
            try process.run()
        } catch {
            return nil
        }

        let waitResult = completionGroup.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            process.terminate()
            _ = completionGroup.wait(timeout: .now() + 0.1)
            return nil
        }

        guard process.terminationStatus == 0 else {
            return nil
        }

        _ = outputGroup.wait(timeout: .now() + 0.1)
        guard let output = String(data: outputBox.data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !output.isEmpty else {
            return nil
        }

        return output
    }

    // MARK: - Tmux support

    private func resolveTmuxPath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/tmux",
            "/usr/local/bin/tmux",
            "/usr/bin/tmux",
        ]

        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return found
        }

        // Fallback to 'which'
        guard let output = commandRunner("/usr/bin/which", ["tmux"]) else {
            return nil
        }

        let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    private func resolveTmuxInfo(
        agentTTY: String,
        processes: [RunningProcess],
        processesByPID: [String: RunningProcess]
    ) -> (target: String, hostTerminalApp: String?, socketPath: String?)? {
        guard let tmuxPath = resolveTmuxPath() else {
            return nil
        }

        // Find tmux-server process to extract socket path if custom
        var socketPath: String? = nil
        for process in processes {
            if isTmuxServerProcess(command: process.command) {
                // Extract socket path from tmux-server command line
                let parts = process.command.split(separator: " ").map(String.init)
                for (index, part) in parts.enumerated() {
                    if (part == "-S" || part == "-L"), parts.indices.contains(index + 1) {
                        socketPath = String(parts[index + 1])
                        break
                    }
                }
                break
            }
        }

        // Query tmux list-panes to find the pane matching our TTY
        guard let tmuxTarget = queryTmuxTarget(agentTTY: agentTTY, tmuxPath: tmuxPath, socketPath: socketPath) else {
            return nil
        }

        // Find the terminal app hosting the tmux client connected to this pane
        let sessionName = tmuxTarget.split(separator: ":").first.map(String.init)
        guard let hostTerminalApp = findTmuxClientTerminal(tmuxPath: tmuxPath, socketPath: socketPath, processesByPID: processesByPID, sessionName: sessionName) else {
            return nil
        }

        return (tmuxTarget, hostTerminalApp, socketPath)
    }

    private func queryTmuxTarget(agentTTY: String, tmuxPath: String, socketPath: String?) -> String? {
        var args: [String] = ["list-panes", "-a", "-F", "#{pane_tty}\t#{session_name}:#{window_index}.#{pane_index}"]

        if let socketPath = socketPath {
            args = ["-S", socketPath] + args
        }

        guard let output = commandRunner(tmuxPath, args) else {
            return nil
        }

        for line in output.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2 else {
                continue
            }

            let ptrTTY = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let target = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)

            if ptrTTY == agentTTY {
                return target
            }
        }

        return nil
    }

    private func findTmuxClientTerminal(
        tmuxPath: String,
        socketPath: String?,
        processesByPID: [String: RunningProcess],
        sessionName: String? = nil
    ) -> String? {
        // When we know the session, filter clients to that session — there may
        // be multiple tmux clients from different host terminals attached to
        // different sessions, and picking the wrong one resolves the wrong
        // terminal app.
        var args: [String] = ["list-clients", "-F", "#{client_tty}"]
        if let sessionName {
            args = ["list-clients", "-t", sessionName, "-F", "#{client_tty}"]
        }

        if let socketPath {
            args = ["-S", socketPath] + args
        }

        guard let output = commandRunner(tmuxPath, args) else {
            return nil
        }

        for clientTTYLine in output.split(separator: "\n") {
            let clientTTY = clientTTYLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clientTTY.isEmpty else {
                continue
            }

            // Find the process whose TTY matches this client TTY, then walk its parents
            for process in processesByPID.values {
                if process.terminalTTY == clientTTY {
                    if let terminalApp = terminalApp(for: process, processesByPID: processesByPID) {
                        return terminalApp
                    }
                }
            }
        }

        return nil
    }

    private func isTmuxServerProcess(command: String) -> Bool {
        let lowered = command.lowercased()
        return lowered.contains("tmux") && lowered.contains("new-session")
            || lowered.hasSuffix("tmux-server")
            || lowered.contains("tmux") && lowered.contains("server")
    }
}
