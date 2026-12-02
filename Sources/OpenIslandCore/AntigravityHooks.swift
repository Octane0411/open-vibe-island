import Darwin
import Foundation

/// Lifecycle events emitted by Google Antigravity (`hooks.json`).
public enum AntigravityHookEventName: String, Codable, Sendable, CaseIterable {
    case sessionStart = "SessionStart"
    case preInvocation = "PreInvocation"
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case postInvocation = "PostInvocation"
    case stop = "Stop"

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if let exact = Self(rawValue: raw) {
            self = exact
            return
        }

        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "")
            .lowercased()

        switch normalized {
        case "sessionstart":
            self = .sessionStart
        case "preinvocation":
            self = .preInvocation
        case "pretooluse":
            self = .preToolUse
        case "posttooluse":
            self = .postToolUse
        case "postinvocation":
            self = .postInvocation
        case "stop":
            self = .stop
        default:
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unknown Antigravity hookEventName: \(raw)"
            )
        }
    }
}

/// Tool call metadata included on Antigravity `PreToolUse` and `PostToolUse` hook payloads.
public struct AntigravityToolCall: Equatable, Codable, Sendable {
    public var id: String?
    public var name: String?
    public var args: CodexHookJSONValue?

    public init(id: String? = nil, name: String? = nil, args: CodexHookJSONValue? = nil) {
        self.id = id
        self.name = name
        self.args = args
    }
}

/// Payload Antigravity sends on stdin to command hooks (camelCase protojson).
public struct AntigravityHookPayload: Equatable, Codable, Sendable {
    public var hookEventName: AntigravityHookEventName
    public var conversationId: String
    public var workspacePaths: [String]?
    public var cwd: String
    public var transcriptPath: String?
    public var artifactDirectoryPath: String?
    public var modelName: String?
    public var lastUserInput: String?
    public var toolCall: AntigravityToolCall?
    public var stepIdx: Int?
    public var error: String?
    public var invocationNum: Int?
    public var initialNumSteps: Int?
    public var executionNum: Int?
    public var terminationReason: String?
    public var fullyIdle: Bool?
    public var continuationActive: Bool?

    // Enriched locally by OpenIslandHooksCLI before forwarding over the Unix socket.
    public var terminalApp: String?
    public var terminalSessionID: String?
    public var terminalTTY: String?
    public var terminalTitle: String?
    public var tmuxTarget: String?
    public var tmuxSocketPath: String?

    private enum CodingKeys: String, CodingKey {
        case hookEventName
        case conversationId
        case workspacePaths
        case cwd
        case transcriptPath
        case artifactDirectoryPath
        case modelName
        case lastUserInput
        case toolCall
        case stepIdx
        case error
        case invocationNum
        case initialNumSteps
        case executionNum
        case terminationReason
        case fullyIdle
        case continuationActive
        case terminalApp
        case terminalSessionID
        case terminalTTY
        case terminalTitle
        case tmuxTarget
        case tmuxSocketPath
    }

    public init(
        hookEventName: AntigravityHookEventName,
        conversationId: String,
        workspacePaths: [String]? = nil,
        cwd: String = "",
        transcriptPath: String? = nil,
        artifactDirectoryPath: String? = nil,
        modelName: String? = nil,
        lastUserInput: String? = nil,
        toolCall: AntigravityToolCall? = nil,
        stepIdx: Int? = nil,
        error: String? = nil,
        invocationNum: Int? = nil,
        initialNumSteps: Int? = nil,
        executionNum: Int? = nil,
        terminationReason: String? = nil,
        fullyIdle: Bool? = nil,
        continuationActive: Bool? = nil,
        terminalApp: String? = nil,
        terminalSessionID: String? = nil,
        terminalTTY: String? = nil,
        terminalTitle: String? = nil,
        tmuxTarget: String? = nil,
        tmuxSocketPath: String? = nil
    ) {
        self.hookEventName = hookEventName
        self.conversationId = conversationId
        self.workspacePaths = workspacePaths
        self.cwd = cwd.isEmpty ? (workspacePaths?.first ?? "") : cwd
        self.transcriptPath = transcriptPath
        self.artifactDirectoryPath = artifactDirectoryPath
        self.modelName = modelName
        self.lastUserInput = lastUserInput
        self.toolCall = toolCall
        self.stepIdx = stepIdx
        self.error = error
        self.invocationNum = invocationNum
        self.initialNumSteps = initialNumSteps
        self.executionNum = executionNum
        self.terminationReason = terminationReason
        self.fullyIdle = fullyIdle
        self.continuationActive = continuationActive
        self.terminalApp = terminalApp
        self.terminalSessionID = terminalSessionID
        self.terminalTTY = terminalTTY
        self.terminalTitle = terminalTitle
        self.tmuxTarget = tmuxTarget
        self.tmuxSocketPath = tmuxSocketPath
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hookEventName = try container.decode(AntigravityHookEventName.self, forKey: .hookEventName)
        conversationId = try container.decodeIfPresent(String.self, forKey: .conversationId) ?? "unknown"
        workspacePaths = try container.decodeIfPresent([String].self, forKey: .workspacePaths)
        let decodedCwd = try container.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        cwd = decodedCwd.isEmpty ? (workspacePaths?.first ?? "") : decodedCwd
        transcriptPath = try container.decodeIfPresent(String.self, forKey: .transcriptPath)
        artifactDirectoryPath = try container.decodeIfPresent(String.self, forKey: .artifactDirectoryPath)
        modelName = try container.decodeIfPresent(String.self, forKey: .modelName)
        lastUserInput = try container.decodeIfPresent(String.self, forKey: .lastUserInput)
        toolCall = try? container.decodeIfPresent(AntigravityToolCall.self, forKey: .toolCall)
        stepIdx = try container.decodeIfPresent(Int.self, forKey: .stepIdx)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        invocationNum = try container.decodeIfPresent(Int.self, forKey: .invocationNum)
        initialNumSteps = try container.decodeIfPresent(Int.self, forKey: .initialNumSteps)
        executionNum = try container.decodeIfPresent(Int.self, forKey: .executionNum)
        terminationReason = try container.decodeIfPresent(String.self, forKey: .terminationReason)
        fullyIdle = try container.decodeIfPresent(Bool.self, forKey: .fullyIdle)
        continuationActive = try container.decodeIfPresent(Bool.self, forKey: .continuationActive)
        terminalApp = try container.decodeIfPresent(String.self, forKey: .terminalApp)
        terminalSessionID = try container.decodeIfPresent(String.self, forKey: .terminalSessionID)
        terminalTTY = try container.decodeIfPresent(String.self, forKey: .terminalTTY)
        terminalTitle = try container.decodeIfPresent(String.self, forKey: .terminalTitle)
        tmuxTarget = try container.decodeIfPresent(String.self, forKey: .tmuxTarget)
        tmuxSocketPath = try container.decodeIfPresent(String.self, forKey: .tmuxSocketPath)
    }

    public static func decode(_ data: Data) throws -> AntigravityHookPayload {
        try JSONDecoder().decode(AntigravityHookPayload.self, from: data)
    }
}

/// Persisted session metadata for Antigravity conversations.
public struct AntigravitySessionMetadata: Equatable, Codable, Sendable {
    public var transcriptPath: String?
    public var artifactDirectoryPath: String?
    public var modelName: String?
    public var initialUserPrompt: String?
    public var lastUserPrompt: String?
    public var lastAssistantMessage: String?
    public var lastAssistantMessageBody: String?
    public var currentTool: String?
    public var currentToolInputPreview: String?

    public init(
        transcriptPath: String? = nil,
        artifactDirectoryPath: String? = nil,
        modelName: String? = nil,
        initialUserPrompt: String? = nil,
        lastUserPrompt: String? = nil,
        lastAssistantMessage: String? = nil,
        lastAssistantMessageBody: String? = nil,
        currentTool: String? = nil,
        currentToolInputPreview: String? = nil
    ) {
        self.transcriptPath = transcriptPath
        self.artifactDirectoryPath = artifactDirectoryPath
        self.modelName = modelName
        self.initialUserPrompt = initialUserPrompt
        self.lastUserPrompt = lastUserPrompt
        self.lastAssistantMessage = lastAssistantMessage
        self.lastAssistantMessageBody = lastAssistantMessageBody
        self.currentTool = currentTool
        self.currentToolInputPreview = currentToolInputPreview
    }

    public var isEmpty: Bool {
        transcriptPath == nil
            && artifactDirectoryPath == nil
            && modelName == nil
            && initialUserPrompt == nil
            && lastUserPrompt == nil
            && lastAssistantMessage == nil
            && lastAssistantMessageBody == nil
            && currentTool == nil
            && currentToolInputPreview == nil
    }
}

/// Extracts the current turn's final assistant reply from Antigravity's JSONL transcript.
public enum AntigravityTranscriptReader {
    private static let tailReadBytes = 65_536

    public static func latestAssistantReply(at path: String, bodyLimit: Int = 20_000) -> String? {
        guard !path.isEmpty,
              let handle = FileHandle(forReadingAtPath: path) else {
            return nil
        }
        defer { handle.closeFile() }

        let fileSize = handle.seekToEndOfFile()
        guard fileSize > 0 else {
            return nil
        }

        let offset = fileSize > UInt64(tailReadBytes) ? fileSize - UInt64(tailReadBytes) : 0
        handle.seek(toFileOffset: offset)
        let data = handle.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            return nil
        }

        var lines = text.split(whereSeparator: \.isNewline).map(String.init)
        // If we sought mid-file, drop the potentially truncated leading line.
        if offset > 0, !lines.isEmpty {
            lines.removeFirst()
        }

        for line in lines.reversed() {
            guard let lineData = line.data(using: .utf8),
                  let entry = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }

            let entryType = entry["type"] as? String
            if entryType == "USER_INPUT" {
                // Stop at the boundary of the current turn so a failed or
                // tool-only turn does not surface the previous turn's reply.
                return nil
            }

            guard entryType == "PLANNER_RESPONSE",
                  (entry["source"] as? String) == "MODEL",
                  (entry["status"] as? String) == "DONE",
                  let content = entry["content"] as? String else {
                continue
            }

            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                continue
            }

            if trimmed.count <= bodyLimit {
                return trimmed
            }
            return "\(trimmed.prefix(max(1, bodyLimit - 1)))…"
        }

        return nil
    }
}

// MARK: - Convenience & Runtime Context

public extension AntigravityHookPayload {
    var sessionID: String {
        conversationId.isEmpty ? "unknown" : conversationId
    }

    var effectiveWorkspacePath: String {
        if !cwd.isEmpty {
            return cwd
        }
        return workspacePaths?.first(where: { !$0.isEmpty }) ?? ""
    }

    var workspaceName: String {
        WorkspaceNameResolver.workspaceName(for: effectiveWorkspacePath)
    }

    var sessionTitle: String {
        "Antigravity · \(workspaceName)"
    }

    var defaultJumpTarget: JumpTarget {
        let resolvedApp = terminalApp ?? (terminalTTY == nil ? "Antigravity" : "Terminal")
        return JumpTarget(
            terminalApp: resolvedApp,
            workspaceName: workspaceName,
            paneTitle: terminalTitle ?? "Antigravity \(sessionID.prefix(8))",
            workingDirectory: effectiveWorkspacePath.isEmpty ? nil : effectiveWorkspacePath,
            terminalSessionID: terminalSessionID,
            terminalTTY: terminalTTY,
            tmuxTarget: tmuxTarget,
            tmuxSocketPath: tmuxSocketPath
        )
    }

    /// True when the Stop hook represents a user cancellation (`USER_CANCELED`).
    var isUserCanceled: Bool {
        hookEventName == .stop && terminationReason?.uppercased() == "USER_CANCELED"
    }

    /// Cleans wrapper tags (`<USER_REQUEST>`, `<ADDITIONAL_METADATA>`, etc.)
    /// injected into Antigravity's `lastUserInput`.
    var cleanedUserInput: String? {
        guard let raw = lastUserInput?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }

        if let extracted = extractTagContent("USER_REQUEST", from: raw) {
            return extracted
        }

        var stripped = raw
        for tag in ["ADDITIONAL_METADATA", "USER_SETTINGS_CHANGE", "SYSTEM_MESSAGE"] {
            stripped = removingTagBlock(tag, from: stripped)
        }
        // Handle truncated trailing metadata blocks without closing tags.
        if let metaStart = stripped.range(of: "<ADDITIONAL_METADATA>", options: .caseInsensitive) {
            stripped = String(stripped[..<metaStart.lowerBound])
        }
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var userPromptPreview: String? {
        clipped(cleanedUserInput)
    }

    var toolInputPreview: String? {
        guard let args = toolCall?.args else {
            return nil
        }

        if case let .object(obj) = args {
            let keyPriority = [
                "toolSummary",
                "CommandLine",
                "command",
                "Path",
                "TargetFile",
                "ScriptPath",
                "path",
                "file_path",
                "query",
                "Role",
                "TypeName",
                "Prompt",
                "prompt",
                "Description",
                "description",
                "url",
            ]
            for key in keyPriority {
                if let raw = unwrappedArgString(obj[key]), !raw.isEmpty {
                    if ["Path", "TargetFile", "ScriptPath", "path", "file_path"].contains(key) {
                        let baseName = URL(fileURLWithPath: raw).lastPathComponent
                        if !baseName.isEmpty {
                            return clipped(baseName)
                        }
                    }
                    return clipped(raw)
                }
            }
        }

        return clipped(stringValue(for: args))
    }

    func defaultAntigravityMetadata(assistantReply: String? = nil) -> AntigravitySessionMetadata {
        let replyTrimmed = assistantReply?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyReply = (replyTrimmed?.isEmpty == false) ? replyTrimmed : nil

        return AntigravitySessionMetadata(
            transcriptPath: transcriptPath,
            artifactDirectoryPath: artifactDirectoryPath,
            modelName: modelName,
            initialUserPrompt: userPromptPreview,
            lastUserPrompt: userPromptPreview,
            lastAssistantMessage: clipped(nonEmptyReply),
            lastAssistantMessageBody: preserveNewlinesFromStart(nonEmptyReply, limit: 20_000),
            currentTool: hookEventName == .preToolUse ? toolCall?.name : nil,
            currentToolInputPreview: hookEventName == .preToolUse ? toolInputPreview : nil
        )
    }

    func implicitSummary(assistantMessage: String? = nil) -> String {
        switch hookEventName {
        case .sessionStart:
            return "Started Antigravity session in \(workspaceName)."
        case .preInvocation:
            return userPromptPreview.map { "Prompt: \($0)" }
                ?? "Antigravity is thinking in \(workspaceName)."
        case .preToolUse:
            let tool = toolCall?.name ?? "a tool"
            return toolInputPreview.map { "Running \(tool): \($0)" }
                ?? "Running \(tool) in \(workspaceName)."
        case .postToolUse:
            let tool = toolCall?.name ?? "tool"
            if let error, !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Tool failed (\(tool)): \(clipped(error, limit: 80) ?? error)"
            }
            return toolInputPreview.map { "Finished \(tool): \($0)" }
                ?? "Finished \(tool) in \(workspaceName)."
        case .postInvocation:
            return "Antigravity finished tool step in \(workspaceName)."
        case .stop:
            if let assistantPreview = clipped(assistantMessage) {
                return assistantPreview
            }
            if isUserCanceled {
                return "Antigravity turn interrupted in \(workspaceName)."
            }
            if let error, !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Antigravity stopped with error: \(clipped(error, limit: 80) ?? error)"
            }
            if let reason = terminationReason?.uppercased(),
               !reason.isEmpty,
               reason != "NO_TOOL_CALL",
               reason != "TERMINAL_STEP_TYPE",
               reason != "INJECTED_RESPONSE" {
                return "Antigravity stopped (\(reason)) in \(workspaceName)."
            }
            return "Antigravity completed a turn in \(workspaceName)."
        }
    }

    func withRuntimeContext(environment: [String: String]) -> AntigravityHookPayload {
        withRuntimeContext(
            environment: environment,
            currentTTYProvider: { currentTTY() },
            terminalLocatorProvider: { terminalLocator(for: $0) },
            tmuxResolverProvider: { Self.tmuxResolver() }
        )
    }

    func withRuntimeContext(
        environment: [String: String],
        currentTTYProvider: @escaping () -> String?,
        terminalLocatorProvider: @escaping (String) -> (sessionID: String?, tty: String?, title: String?)
    ) -> AntigravityHookPayload {
        withRuntimeContext(
            environment: environment,
            currentTTYProvider: currentTTYProvider,
            terminalLocatorProvider: terminalLocatorProvider,
            tmuxResolverProvider: { nil }
        )
    }

    internal func withRuntimeContext(
        environment: [String: String],
        currentTTYProvider: @escaping () -> String?,
        terminalLocatorProvider: @escaping (String) -> (sessionID: String?, tty: String?, title: String?),
        tmuxResolverProvider: @escaping () -> (any TmuxPaneResolverProtocol)?,
        ancestorTTYProvider: @escaping ([Int]) -> [String] = { Self.ancestorTTYs(pids: $0) },
        parentPIDProvider: @escaping () -> [Int] = { Self.ancestorPIDs() }
    ) -> AntigravityHookPayload {
        var payload = self

        // $TMUX is set only inside a tmux pane; when present, tmux owns terminal identity.
        if environment["TMUX"] != nil,
           let tmux = tmuxResolverProvider(),
           let pane = Self.resolvedTmuxPane(
               resolver: tmux,
               tmuxPaneID: environment["TMUX_PANE"],
               currentTTYProvider: currentTTYProvider,
               ancestorTTYProvider: ancestorTTYProvider,
               parentPIDProvider: parentPIDProvider
           ) {
            payload.tmuxTarget = pane.target
            payload.tmuxSocketPath = tmux.socketPath
            payload.terminalTTY = pane.tty
            let sessionName = pane.target.split(separator: ":").first.map(String.init)
            if let hostApp = tmux.hostTerminalApp(forSession: sessionName) {
                payload.terminalApp = hostApp
            }
            payload.terminalSessionID = nil
            payload.terminalTitle = nil
            return payload
        }

        if payload.terminalApp == nil {
            payload.terminalApp = inferTerminalApp(from: environment)
        }

        if payload.terminalApp == "Rex", payload.terminalSessionID == nil {
            payload.terminalSessionID = environment["REX_BLOCK"]
        }

        if isCmuxTerminalApp(payload.terminalApp), payload.terminalSessionID == nil {
            payload.terminalSessionID = environment["CMUX_SURFACE_ID"]
        }

        if isZellijTerminalApp(payload.terminalApp), payload.terminalSessionID == nil {
            let paneID = environment["ZELLIJ_PANE_ID"] ?? ""
            let sessionName = environment["ZELLIJ_SESSION_NAME"] ?? ""
            if !paneID.isEmpty {
                payload.terminalSessionID = "\(paneID):\(sessionName)"
            }
        }

        if payload.terminalTTY == nil {
            payload.terminalTTY = currentTTYProvider()
        }

        let useLocator: Bool
        if isCmuxTerminalApp(payload.terminalApp) || isZellijTerminalApp(payload.terminalApp) {
            useLocator = false
        } else if let terminalApp = payload.terminalApp, isGhosttyTerminalApp(terminalApp) {
            switch payload.hookEventName {
            case .sessionStart, .preInvocation:
                useLocator = true
            case .preToolUse, .postToolUse, .postInvocation, .stop:
                payload.terminalSessionID = nil
                payload.terminalTitle = nil
                useLocator = false
            }
        } else {
            useLocator = shouldUseFocusedTerminalLocator(for: payload.terminalApp ?? "")
        }

        if useLocator, let terminalApp = payload.terminalApp {
            let locator = terminalLocatorProvider(terminalApp)
            if payload.terminalSessionID == nil {
                payload.terminalSessionID = locator.sessionID
            }
            if payload.terminalTTY == nil {
                payload.terminalTTY = locator.tty
            }
            if payload.terminalTitle == nil {
                payload.terminalTitle = locator.title
            }
        }

        return payload
    }

    // MARK: - Helpers

    private static let noLocatorTerminalApps: Set<String> = [
        "antigravity", "cmux", "kaku", "rex", "wezterm", "zellij",
        "vs code", "vs code insiders", "cursor", "windsurf", "trae",
        "intellij idea", "webstorm", "pycharm", "goland", "clion",
        "rubymine", "phpstorm", "rider", "rustrover",
    ]

    private func shouldUseFocusedTerminalLocator(for terminalApp: String) -> Bool {
        let lower = terminalApp.lowercased()
        if lower.isEmpty || lower.contains("ghostty") || lower.contains("jetbrains") {
            return false
        }
        return !Self.noLocatorTerminalApps.contains(lower)
    }

    private func isGhosttyTerminalApp(_ terminalApp: String?) -> Bool {
        terminalApp?.lowercased().contains("ghostty") == true
    }

    private func isCmuxTerminalApp(_ terminalApp: String?) -> Bool {
        terminalApp?.lowercased() == "cmux"
    }

    private func isZellijTerminalApp(_ terminalApp: String?) -> Bool {
        terminalApp?.lowercased() == "zellij"
    }

    private func extractTagContent(_ tag: String, from text: String) -> String? {
        let pattern = "<\(tag)>([\\s\\S]*?)</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let innerRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        let value = String(text[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func removingTagBlock(_ tag: String, from text: String) -> String {
        let pattern = "<\(tag)>[\\s\\S]*?</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
    }

    private func unwrappedArgString(_ value: CodexHookJSONValue?) -> String? {
        guard case let .string(raw)? = value else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2, trimmed.first == "\"", trimmed.last == "\"",
           let data = trimmed.data(using: .utf8),
           let unquoted = try? JSONDecoder().decode(String.self, from: data) {
            return unquoted.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    private func clipped(_ value: String?, limit: Int = 110) -> String? {
        guard let value else { return nil }

        let collapsed = value
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true)
            .joined(separator: " ")

        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > limit else { return collapsed }

        let endIndex = collapsed.index(collapsed.startIndex, offsetBy: limit - 1)
        return "\(collapsed[..<endIndex])…"
    }

    private func preserveNewlinesFromStart(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.count <= limit {
            return trimmed
        }
        let endIndex = trimmed.index(trimmed.startIndex, offsetBy: max(1, limit - 1))
        return "\(trimmed[..<endIndex])…"
    }

    private func stringValue(for value: CodexHookJSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case let .string(text): return text
        case let .number(number): return String(number)
        case let .boolean(flag): return flag ? "true" : "false"
        case .null: return nil
        case let .array(items):
            return "[\(items.compactMap { stringValue(for: $0) }.joined(separator: ", "))]"
        case let .object(object):
            let rendered = object.keys.sorted().compactMap { key -> String? in
                guard let renderedVal = stringValue(for: object[key]) else { return nil }
                return "\(key): \(renderedVal)"
            }.joined(separator: ", ")
            return rendered.isEmpty ? nil : "{\(rendered)}"
        }
    }

    private func inferTerminalApp(from environment: [String: String]) -> String? {
        if environment["CMUX_WORKSPACE_ID"] != nil || environment["CMUX_SOCKET_PATH"] != nil {
            return "cmux"
        }
        if environment["ZELLIJ"] != nil {
            return "Zellij"
        }

        if let termProgram = environment["TERM_PROGRAM"]?.lowercased(), !termProgram.isEmpty {
            switch termProgram {
            case "apple_terminal": return "Terminal"
            case "iterm.app", "iterm2": return "iTerm"
            case let value where value.contains("warp"): return "Warp"
            case let value where value.contains("ghostty"): return "Ghostty"
            case "kaku": return "Kaku"
            case "rex": return "Rex"
            case "wezterm": return "WezTerm"
            case "vscode":
                if environment["CURSOR_TRACE_ID"] != nil { return "Cursor" }
                return "VS Code"
            case "vscode-insiders": return "VS Code Insiders"
            case "windsurf": return "Windsurf"
            case "trae": return "Trae"
            default: break
            }
        }

        if environment["ITERM_SESSION_ID"] != nil || environment["LC_TERMINAL"] == "iTerm2" {
            return "iTerm"
        }
        if environment["WARP_IS_LOCAL_SHELL_SESSION"] != nil {
            return "Warp"
        }
        if environment["GHOSTTY_RESOURCES_DIR"] != nil {
            return "Ghostty"
        }

        if let terminalEmulator = environment["TERMINAL_EMULATOR"]?.lowercased(),
           terminalEmulator.contains("jetbrains") {
            if let bundleID = environment["__CFBundleIdentifier"]?.lowercased() {
                if bundleID.contains("webstorm") { return "WebStorm" }
                if bundleID.contains("pycharm") { return "PyCharm" }
                if bundleID.contains("goland") { return "GoLand" }
                if bundleID.contains("clion") { return "CLion" }
                if bundleID.contains("rubymine") { return "RubyMine" }
                if bundleID.contains("phpstorm") { return "PhpStorm" }
                if bundleID.contains("rider") { return "Rider" }
                if bundleID.contains("rustrover") { return "RustRover" }
                if bundleID.contains("intellij") { return "IntelliJ IDEA" }
            }
            return "IntelliJ IDEA"
        }

        return nil
    }

    private func currentTTY() -> String? {
        if let tty = Self.processOutput(executablePath: "/usr/bin/tty", arguments: []),
           !tty.contains("not a tty") {
            return tty
        }
        return Self.ancestorTTYs(pids: [Int(getppid())]).first
    }

    static func tmuxResolver() -> (any TmuxPaneResolverProtocol)? {
        TmuxPaneResolver()
    }

    private struct ResolvedPane {
        var target: String
        var tty: String
    }

    private static func resolvedTmuxPane(
        resolver: any TmuxPaneResolverProtocol,
        tmuxPaneID: String? = nil,
        currentTTYProvider: () -> String?,
        ancestorTTYProvider: ([Int]) -> [String],
        parentPIDProvider: () -> [Int]
    ) -> ResolvedPane? {
        if let tmuxPaneID, tmuxPaneID.hasPrefix("%"),
           let pane = resolver.pane(forPaneID: tmuxPaneID),
           let tty = pane.tty, !tty.isEmpty {
            return ResolvedPane(target: pane.target, tty: tty)
        }

        if let direct = currentTTYProvider(),
           let pane = resolver.pane(forTTY: direct) {
            return ResolvedPane(target: pane.target, tty: direct)
        }

        for tty in ancestorTTYProvider(parentPIDProvider()) {
            if let pane = resolver.pane(forTTY: tty) {
                return ResolvedPane(target: pane.target, tty: tty)
            }
        }

        return nil
    }

    static func ancestorPIDs() -> [Int] {
        var pids: [Int] = []
        var pid = Int(getppid())
        var visited: Set<Int> = []
        while pid > 1, visited.insert(pid).inserted, pids.count < 4 {
            pids.append(pid)
            guard let parent = ProcessInfo.processInfo.parentPID(of: pid) else {
                break
            }
            pid = parent
        }
        return pids
    }

    static func ancestorTTYs(pids: [Int]) -> [String] {
        pids.compactMap { pid in
            guard let raw = processOutput(
                executablePath: "/bin/ps",
                arguments: ["-p", "\(pid)", "-o", "tty="]
            ) else {
                return nil
            }
            let tty = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tty.isEmpty, tty != "??", tty != "-", tty != "?" else {
                return nil
            }
            return tty.hasPrefix("/dev/") ? tty : "/dev/\(tty)"
        }
    }

    private func terminalLocator(for terminalApp: String) -> (sessionID: String?, tty: String?, title: String?) {
        let normalized = terminalApp.lowercased()

        if normalized.contains("iterm") {
            let values = osascriptValues(script: """
            tell application "iTerm"
                if not (it is running) then return ""
                tell current session of current window
                    return (id as text) & (ASCII character 31) & (tty as text) & (ASCII character 31) & (name as text)
                end tell
            end tell
            """)
            return (sessionID: values[safe: 0], tty: values[safe: 1], title: values[safe: 2])
        }

        if normalized.contains("ghostty") {
            let values = osascriptValues(script: """
            tell application "Ghostty"
                if not (it is running) then return ""
                tell focused terminal of selected tab of front window
                    return (id as text) & (ASCII character 31) & (working directory as text) & (ASCII character 31) & (name as text)
                end tell
            end tell
            """)
            return (sessionID: values[safe: 0], tty: nil, title: values[safe: 2])
        }

        if normalized.contains("terminal") {
            let values = osascriptValues(script: """
            tell application "Terminal"
                if not (it is running) then return ""
                tell selected tab of front window
                    return (tty as text) & (ASCII character 31) & (custom title as text)
                end tell
            end tell
            """)
            return (sessionID: nil, tty: values[safe: 0], title: values[safe: 1])
        }

        return (nil, nil, nil)
    }

    private func osascriptValues(script: String) -> [String] {
        guard let raw = Self.processOutput(executablePath: "/usr/bin/osascript", arguments: ["-e", script]) else {
            return []
        }

        let separator = String(UnicodeScalar(31)!)
        return raw
            .components(separatedBy: separator)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private static func processOutput(executablePath: String, arguments: [String]) -> String? {
        guard let result = SubprocessRunner.run(executablePath: executablePath, arguments: arguments),
              result.exitStatus == 0 else {
            return nil
        }
        let trimmed = result.standardOutput?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
