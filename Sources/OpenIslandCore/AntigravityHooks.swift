import Foundation

/// Runtime constants shared across Antigravity surfaces (Desktop App, CLI `agy`, IDE).
public enum AntigravityRuntime {
    public static let desktopBundleIdentifier = "com.google.antigravity"
    public static let ideBundleIdentifier = "com.google.antigravity.ide"
    public static let desktopAppName = "Antigravity.app"
    public static let ideAppName = "Antigravity IDE"
    public static let completedTurnSummary = "Antigravity completed the turn."
    public static let backgroundWorkSummary = "Antigravity has background work."
    public static let workingSummary = "Antigravity is working."
    public static let disconnectedSummary = "Antigravity status unavailable. Waiting for the next update."
    public static let sessionRetention: TimeInterval = 86_400

    public static func dataDirectory(
        for surface: AntigravitySurface = .desktop,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home
            .appendingPathComponent(".gemini", isDirectory: true)
            .appendingPathComponent(surface.dataDirectoryName, isDirectory: true)
            .standardizedFileURL
    }
}

/// Distinguishes which Antigravity client emitted a hook event from the shared
/// global `~/.gemini/config/hooks.json` configuration.
public enum AntigravitySurface: String, Codable, CaseIterable, Sendable {
    case desktop
    case cli
    case ide

    public var dataDirectoryName: String {
        switch self {
        case .desktop: "antigravity"
        case .cli: "antigravity-cli"
        case .ide: "antigravity-ide"
        }
    }
}

/// Lifecycle hook events supported by Google Antigravity (`~/.gemini/config/hooks.json`).
public enum AntigravityHookEvent: String, Codable, CaseIterable, Sendable {
    case sessionStart = "SessionStart"
    case preInvocation = "PreInvocation"
    case postInvocation = "PostInvocation"
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case stop = "Stop"

    /// Low-noise event set installed by Open Island's managed hook definition.
    /// `PostInvocation` is omitted to avoid spawning an extra synchronous hook
    /// on every model step, while still being decoded gracefully if manually configured.
    public static let managedEvents: [AntigravityHookEvent] = [
        .sessionStart,
        .preInvocation,
        .preToolUse,
        .postToolUse,
        .stop,
    ]

    /// Whether Antigravity expects the grouped `{"matcher": "*", "hooks": [...]}` schema.
    public var usesMatcherGroup: Bool {
        switch self {
        case .preToolUse, .postToolUse:
            true
        case .sessionStart, .preInvocation, .postInvocation, .stop:
            false
        }
    }

    /// Valid fail-open JSON written to stdout so Antigravity continues with its
    /// normal permission/stop policy and never reports a hook-format error.
    ///
    /// Note: For `PreToolUse`, `"allow"` delegates to the next hook or default
    /// policy (unlike `"auto_approve"`, which bypasses confirmation prompts).
    public var passThroughOutput: String {
        switch self {
        case .preToolUse, .stop:
            "{\"decision\":\"allow\"}\n"
        case .sessionStart, .preInvocation, .postInvocation, .postToolUse:
            "{}\n"
        }
    }
}

package struct AntigravityTurnState: Codable, Equatable, Sendable {
    var startedAt: Date?
    package var completedAt: Date?
    var completedExecutionNumber: Int?
    var completedReplyStepIndex: Int?
    var activeExecutionNumber: Int?
    var firstReplyStepIndex: Int?
    var completedPrompt: String?
    var lastConfirmedReplyStepIndex: Int?
    var completedTurnID: UUID?

    var confirmedReplyStepIndex: Int? {
        lastConfirmedReplyStepIndex ?? completedReplyStepIndex
    }
}

public struct AntigravitySessionMetadata: Codable, Equatable, Sendable {
    public var surface: AntigravitySurface?
    public var initialUserPrompt: String?
    public var lastUserPrompt: String?
    public var modelName: String?
    public var transcriptPath: String?
    public var currentTool: String?
    public var currentToolInputPreview: String?
    public var lastAssistantMessage: String?
    public var lastAssistantMessageBody: String?
    package var turn: AntigravityTurnState?

    public init(
        surface: AntigravitySurface? = nil,
        initialUserPrompt: String? = nil,
        lastUserPrompt: String? = nil,
        modelName: String? = nil,
        transcriptPath: String? = nil,
        currentTool: String? = nil,
        currentToolInputPreview: String? = nil,
        lastAssistantMessage: String? = nil,
        lastAssistantMessageBody: String? = nil
    ) {
        self.surface = surface
        self.initialUserPrompt = initialUserPrompt
        self.lastUserPrompt = lastUserPrompt
        self.modelName = modelName
        self.transcriptPath = transcriptPath
        self.currentTool = currentTool
        self.currentToolInputPreview = currentToolInputPreview
        self.lastAssistantMessage = lastAssistantMessage
        self.lastAssistantMessageBody = lastAssistantMessageBody
    }

    public var isEmpty: Bool {
        surface == nil
            && initialUserPrompt == nil
            && lastUserPrompt == nil
            && modelName == nil
            && transcriptPath == nil
            && currentTool == nil
            && currentToolInputPreview == nil
            && lastAssistantMessage == nil
            && lastAssistantMessageBody == nil
            && turn == nil
    }

    func preserving(_ previous: Self?) -> Self {
        var result = Self(
            surface: surface ?? previous?.surface,
            initialUserPrompt: previous?.initialUserPrompt ?? initialUserPrompt,
            lastUserPrompt: lastUserPrompt ?? previous?.lastUserPrompt,
            modelName: modelName ?? previous?.modelName,
            transcriptPath: transcriptPath ?? previous?.transcriptPath,
            currentTool: currentTool,
            currentToolInputPreview: currentToolInputPreview,
            lastAssistantMessage: lastAssistantMessage,
            lastAssistantMessageBody: lastAssistantMessageBody
        )
        result.turn = turn ?? previous?.turn
        return result
    }
}

/// Decoded Antigravity lifecycle hook payload forwarded over the local bridge socket.
public struct AntigravityHookPayload: Codable, Equatable, Sendable {
    public var event: AntigravityHookEvent
    public var surface: AntigravitySurface
    public var conversationID: String
    public var workingDirectory: String?
    public var transcriptPath: String?
    public var invocationNumber: Int?
    public var fullyIdle: Bool?
    public var continuationActive: Bool?
    public var executionNumber: Int?
    public var firstReplyStepIndex: Int?
    public var terminationReason: String?
    public var errorMessage: String?
    public var toolName: String?
    public var toolInput: CodexHookJSONValue?
    public var metadata: AntigravitySessionMetadata?
    public var terminalApp: String?
    public var terminalSessionID: String?
    public var terminalTTY: String?
    public var terminalTitle: String?
    public var tmuxTarget: String?
    public var tmuxSocketPath: String?

    public init(
        event: AntigravityHookEvent,
        surface: AntigravitySurface = .desktop,
        conversationID: String,
        workingDirectory: String? = nil,
        transcriptPath: String? = nil,
        invocationNumber: Int? = nil,
        fullyIdle: Bool? = nil,
        continuationActive: Bool? = nil,
        executionNumber: Int? = nil,
        firstReplyStepIndex: Int? = nil,
        terminationReason: String? = nil,
        errorMessage: String? = nil,
        toolName: String? = nil,
        toolInput: CodexHookJSONValue? = nil,
        metadata: AntigravitySessionMetadata? = nil,
        terminalApp: String? = nil,
        terminalSessionID: String? = nil,
        terminalTTY: String? = nil,
        terminalTitle: String? = nil,
        tmuxTarget: String? = nil,
        tmuxSocketPath: String? = nil
    ) {
        self.event = event
        self.surface = surface
        self.conversationID = conversationID
        self.workingDirectory = workingDirectory
        self.transcriptPath = transcriptPath
        self.invocationNumber = invocationNumber
        self.fullyIdle = fullyIdle
        self.continuationActive = continuationActive
        self.executionNumber = executionNumber
        self.firstReplyStepIndex = firstReplyStepIndex
        self.terminationReason = terminationReason
        self.errorMessage = errorMessage
        self.toolName = toolName
        self.toolInput = toolInput
        self.metadata = metadata
        self.terminalApp = terminalApp
        self.terminalSessionID = terminalSessionID
        self.terminalTTY = terminalTTY
        self.terminalTitle = terminalTitle
        self.tmuxTarget = tmuxTarget
        self.tmuxSocketPath = tmuxSocketPath
    }

    private struct WireInput: Decodable {
        struct ToolCall: Decodable {
            let id: String?
            let name: String?
            let args: CodexHookJSONValue?

            private enum CodingKeys: String, CodingKey {
                case id, name, args
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                id = try container.decodeIfPresent(String.self, forKey: .id)
                name = try container.decodeIfPresent(String.self, forKey: .name)
                args = try? container.decodeIfPresent(CodexHookJSONValue.self, forKey: .args)
            }
        }

        let hookEventName: String?
        let conversationId: String?
        let cwd: String?
        let workspacePaths: [String]?
        let transcriptPath: String?
        let artifactDirectoryPath: String?
        let invocationNum: Int?
        let initialNumSteps: Int?
        let executionNum: Int?
        let fullyIdle: Bool?
        let continuationActive: Bool?
        let terminationReason: String?
        let error: String?
        let lastUserInput: String?
        let modelName: String?
        let toolCall: ToolCall?
    }

    /// Decodes a raw camelCase JSON payload piped by Antigravity (Desktop, CLI `agy`, or IDE).
    ///
    /// If `explicitEvent` is provided (from `--event <Event>`), it takes precedence;
    /// otherwise `hookEventName` in the JSON body is used.
    public static func decode(
        from data: Data,
        explicitEvent: AntigravityHookEvent? = nil,
        bundleIdentifier: String? = nil,
        environment: [String: String] = [:],
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> Self? {
        let input = try JSONDecoder().decode(WireInput.self, from: data)
        guard let event = explicitEvent ?? input.hookEventName.flatMap(AntigravityHookEvent.init(rawValue:)) else {
            return nil
        }
        guard let rawConversationID = input.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawConversationID.isEmpty else {
            return nil
        }

        let normalizedConversationID = UUID(uuidString: rawConversationID)?.uuidString.lowercased()
            ?? rawConversationID

        let transcriptURL = localURL(input.transcriptPath, homeDirectory: homeDirectory)
        let artifactURL = localURL(input.artifactDirectoryPath, homeDirectory: homeDirectory)
        let surface = detectSurface(
            paths: [transcriptURL?.path, artifactURL?.path].compactMap { $0 },
            bundleIdentifier: bundleIdentifier,
            environment: environment,
            homeDirectory: homeDirectory
        )

        let workingDirectory = localURL(input.cwd, homeDirectory: homeDirectory)?.path
            ?? input.workspacePaths?.lazy.compactMap {
                localURL($0, homeDirectory: homeDirectory)?.path
            }.first

        let prompt = unwrapUserRequest(input.lastUserInput, limit: 600)
        let model = preview(input.modelName, limit: 100)
        let trimmedError = preview(input.error, limit: 240)
        let validTool = input.toolCall?.name.flatMap(validToolName)
        let activeTool = event == .preToolUse ? validTool : nil
        let toolPreview = activeTool.flatMap { toolInputPreview(toolName: $0, args: input.toolCall?.args) }

        let metadata = AntigravitySessionMetadata(
            surface: surface,
            initialUserPrompt: prompt,
            lastUserPrompt: prompt,
            modelName: model,
            transcriptPath: transcriptURL?.path,
            currentTool: activeTool,
            currentToolInputPreview: toolPreview
        )

        return Self(
            event: event,
            surface: surface,
            conversationID: normalizedConversationID,
            workingDirectory: workingDirectory,
            transcriptPath: transcriptURL?.path,
            invocationNumber: input.invocationNum.flatMap { $0 >= 0 ? $0 : nil },
            fullyIdle: input.fullyIdle,
            continuationActive: input.continuationActive,
            executionNumber: input.executionNum.flatMap { $0 >= 0 ? $0 : nil },
            firstReplyStepIndex: event == .preInvocation
                ? input.initialNumSteps.flatMap { $0 >= 0 ? $0 : nil }
                : nil,
            terminationReason: input.terminationReason?.trimmingCharacters(in: .whitespacesAndNewlines),
            errorMessage: trimmedError,
            toolName: validTool,
            toolInput: event == .preToolUse && validTool == "ask_question" ? input.toolCall?.args : nil,
            metadata: metadata
        )
    }

    /// Detects the active Antigravity surface using documented data directories first,
    /// then macOS bundle identifier, then terminal environment variables.
    static func detectSurface(
        paths: [String],
        bundleIdentifier: String?,
        environment: [String: String],
        homeDirectory: URL
    ) -> AntigravitySurface {
        let cliDir = AntigravityRuntime.dataDirectory(for: .cli, home: homeDirectory).path
        let ideDir = AntigravityRuntime.dataDirectory(for: .ide, home: homeDirectory).path
        let desktopDir = AntigravityRuntime.dataDirectory(for: .desktop, home: homeDirectory).path

        func isInside(_ path: String, _ directory: String) -> Bool {
            path == directory || path.hasPrefix(directory + "/")
        }

        if paths.contains(where: { isInside($0, cliDir) }) {
            return .cli
        }
        if paths.contains(where: { isInside($0, ideDir) }) {
            return .ide
        }
        if paths.contains(where: { isInside($0, desktopDir) }) {
            return .desktop
        }
        if let appData = localURL(environment["ANTIGRAVITY_APP_DATA_DIR"], homeDirectory: homeDirectory)?.path {
            if isInside(appData, cliDir) { return .cli }
            if isInside(appData, ideDir) { return .ide }
            if isInside(appData, desktopDir) { return .desktop }
        }
        if bundleIdentifier == AntigravityRuntime.ideBundleIdentifier {
            return .ide
        }
        if bundleIdentifier == AntigravityRuntime.desktopBundleIdentifier {
            return .desktop
        }
        if hasTerminalEnvironment(environment) {
            return .cli
        }
        return .desktop
    }

    private static func hasTerminalEnvironment(_ environment: [String: String]) -> Bool {
        if let termProgram = environment["TERM_PROGRAM"], !termProgram.isEmpty {
            return true
        }
        let terminalKeys = [
            "ITERM_SESSION_ID",
            "GHOSTTY_RESOURCES_DIR",
            "CMUX_WORKSPACE_ID",
            "CMUX_SOCKET_PATH",
            "REX_BLOCK",
            "TMUX",
            "ZELLIJ",
            "WARP_IS_LOCAL_SHELL_SESSION",
            "WEZTERM_PANE",
        ]
        return terminalKeys.contains { key in
            environment[key]?.isEmpty == false
        }
    }

    /// Enriches jump-back metadata appropriately for the detected surface.
    ///
    /// Desktop hooks skip TTY/AppleScript terminal probing entirely so synchronous
    /// hooks stay near-instant. CLI hooks reuse `GeminiHookPayload`'s terminal
    /// detection (only running focused-terminal AppleScript on `SessionStart` and
    /// the first `PreInvocation` of a turn) plus optional tmux pane resolution.
    public func withRuntimeContext(
        environment: [String: String],
        hostAppNameProvider: () -> String? = { HostAppResolver.hostAppName() },
        tmuxResolverProvider: () -> (any TmuxPaneResolverProtocol)? = { TmuxPaneResolver() }
    ) -> Self {
        var copy = self
        switch surface {
        case .desktop:
            copy.terminalApp = copy.terminalApp ?? AntigravityRuntime.desktopAppName
        case .ide:
            copy.terminalApp = copy.terminalApp ?? hostAppNameProvider() ?? AntigravityRuntime.ideAppName
        case .cli:
            let shouldLocateFocusedTerminal = event == .sessionStart
                || (event == .preInvocation && (invocationNumber ?? 0) == 0)
            let probeEvent: GeminiHookEventName = shouldLocateFocusedTerminal ? .beforeAgent : .afterAgent
            let probe = GeminiHookPayload(
                cwd: workingDirectory ?? "",
                hookEventName: probeEvent,
                sessionID: conversationID
            ).withRuntimeContext(
                environment: environment,
                allowFocusedTerminalLocator: shouldLocateFocusedTerminal
            )

            copy.terminalApp = copy.terminalApp ?? probe.terminalApp ?? hostAppNameProvider()
            copy.terminalSessionID = copy.terminalSessionID ?? probe.terminalSessionID
            copy.terminalTTY = copy.terminalTTY ?? probe.terminalTTY
            copy.terminalTitle = copy.terminalTitle ?? probe.terminalTitle

            if let tmuxEnv = environment["TMUX"], !tmuxEnv.isEmpty {
                let socketPath = tmuxEnv.split(separator: ",", maxSplits: 1).first.map(String.init)
                if copy.tmuxSocketPath == nil, let socketPath, !socketPath.isEmpty {
                    copy.tmuxSocketPath = socketPath
                }
                if copy.tmuxTarget == nil, let resolver = tmuxResolverProvider() {
                    let pane = environment["TMUX_PANE"].flatMap { resolver.pane(forPaneID: $0) }
                        ?? copy.terminalTTY.flatMap { resolver.pane(forTTY: $0) }
                    if let pane {
                        copy.tmuxTarget = pane.target
                    }
                }
            }
        }
        return copy
    }

    /// Unwraps `<USER_REQUEST>...</USER_REQUEST>` tags when Antigravity includes
    /// structured wrapper markup, otherwise compacts whitespace directly.
    static func unwrapUserRequest(_ input: String?, limit: Int) -> String? {
        guard let input else { return nil }
        if let start = input.range(of: "<USER_REQUEST>"),
           let end = input.range(of: "</USER_REQUEST>", range: start.upperBound..<input.endIndex) {
            return preview(String(input[start.upperBound..<end.lowerBound]), limit: limit)
        }
        return preview(input, limit: limit)
    }

    static func preview(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        let compact = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !compact.isEmpty else { return nil }
        guard compact.count > limit else { return compact }
        return String(compact.prefix(limit)) + "…"
    }

    static func preserveNewlines(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard trimmed.count > limit else { return trimmed }
        return String(trimmed.prefix(limit)) + "…"
    }

    static func localURL(_ value: String?, homeDirectory: URL) -> URL? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if raw == "~" {
            return homeDirectory.standardizedFileURL
        }
        if raw.hasPrefix("~/") {
            return homeDirectory.appendingPathComponent(String(raw.dropFirst(2))).standardizedFileURL
        }
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw).standardizedFileURL
        }
        guard let url = URL(string: raw),
              url.isFileURL,
              url.path.hasPrefix("/"),
              url.host == nil || url.host == "" || url.host == "localhost" else {
            return nil
        }
        return url.standardizedFileURL
    }

    private static func validToolName(_ name: String) -> String? {
        guard !name.isEmpty, name.utf8.count <= 80,
              name.utf8.allSatisfy({ byte in
                  (48...57).contains(byte)
                      || (65...90).contains(byte)
                      || (97...122).contains(byte)
                      || byte == 95
                      || byte == 45
              }) else {
            return nil
        }
        return name
    }

    private static func toolInputPreview(toolName: String, args: CodexHookJSONValue?) -> String? {
        guard case let .object(map) = args else { return nil }
        switch toolName {
        case "run_command":
            if let summary = preview(map["toolSummary"]?.stringValue, limit: 120) {
                return summary
            }
            return preview(map["CommandLine"]?.stringValue ?? map["command"]?.stringValue, limit: 120)
        case "read_file", "write_file", "edit_file":
            if let path = map["Path"]?.stringValue ?? map["path"]?.stringValue,
               !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return preview(URL(fileURLWithPath: path).lastPathComponent, limit: 120)
            }
            return nil
        case "search_web":
            return preview(map["query"]?.stringValue, limit: 160)
        case "invoke_subagent":
            if let role = preview(map["Role"]?.stringValue, limit: 100) {
                return role
            }
            if case let .array(specs) = map["Subagents"],
               case let .object(first) = specs.first {
                return preview(first["Role"]?.stringValue ?? first["TypeName"]?.stringValue, limit: 100)
            }
            return nil
        case "call_mcp_tool":
            let server = map["ServerName"]?.stringValue
            let tool = map["ToolName"]?.stringValue
            let combined = [server, tool].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "/")
            return preview(combined, limit: 120)
        case "ask_question":
            if case let .array(questions) = map["questions"],
               case let .object(first) = questions.first {
                return preview(first["question"]?.stringValue, limit: 140)
            }
            return nil
        case "generate_image":
            return preview(map["Prompt"]?.stringValue, limit: 120)
        case "manage_task":
            return preview(map["Action"]?.stringValue, limit: 60)
        case "schedule":
            return preview(map["Prompt"]?.stringValue, limit: 120)
        default:
            return nil
        }
    }

    public var sessionID: String {
        "antigravity:\(conversationID)"
    }

    public var workspaceName: String {
        workingDirectory.map(WorkspaceNameResolver.workspaceName(for:)) ?? "Antigravity"
    }

    public var jumpTarget: JumpTarget {
        let resolvedApp: String
        if let terminalApp, !terminalApp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedApp = terminalApp
        } else {
            switch surface {
            case .desktop: resolvedApp = AntigravityRuntime.desktopAppName
            case .ide: resolvedApp = AntigravityRuntime.ideAppName
            case .cli: resolvedApp = "Terminal"
            }
        }
        return JumpTarget(
            terminalApp: resolvedApp,
            workspaceName: workspaceName,
            paneTitle: terminalTitle ?? "Antigravity \(conversationID.prefix(8))",
            workingDirectory: workingDirectory,
            terminalSessionID: terminalSessionID,
            terminalTTY: terminalTTY,
            tmuxTarget: tmuxTarget,
            tmuxSocketPath: tmuxSocketPath
        )
    }

    /// Structured HITL question card when Antigravity calls `ask_question`.
    /// Hooks remain non-blocking so Antigravity can display its native prompt;
    /// `PostToolUse` (or the next `PreInvocation`/`Stop`) clears the state.
    public var hitlQuestionPrompt: QuestionPrompt? {
        guard event == .preToolUse,
              toolName == "ask_question",
              case let .object(root) = toolInput,
              case let .array(rawQuestions) = root["questions"] else {
            return nil
        }

        let questions = rawQuestions.compactMap { rawQuestion -> QuestionPromptItem? in
            guard case let .object(questionObject) = rawQuestion,
                  let questionText = Self.preview(questionObject["question"]?.stringValue, limit: 300),
                  case let .array(rawOptions) = questionObject["options"] else {
                return nil
            }

            let options = rawOptions.compactMap { rawOption -> QuestionOption? in
                switch rawOption {
                case let .string(label):
                    let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? nil : QuestionOption(label: trimmed, description: "")
                case let .object(optionObject):
                    guard let label = optionObject["label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !label.isEmpty else {
                        return nil
                    }
                    return QuestionOption(
                        label: label,
                        description: optionObject["description"]?.stringValue ?? ""
                    )
                default:
                    return nil
                }
            }

            guard !options.isEmpty else { return nil }

            var resolvedOptions = options
            resolvedOptions.append(
                QuestionOption(label: "Other", description: "", allowsFreeform: true)
            )

            let isMultiSelect: Bool = {
                for key in ["is_multi_select", "isMultiSelect", "multi_select", "multiSelect"] {
                    if case let .boolean(value) = questionObject[key] {
                        return value
                    }
                }
                return false
            }()

            return QuestionPromptItem(
                question: questionText,
                header: questionObject["header"]?.stringValue ?? "",
                options: resolvedOptions,
                multiSelect: isMultiSelect
            )
        }

        guard !questions.isEmpty else { return nil }

        let title: String
        if questions.count == 1, let firstQuestion = questions.first?.question {
            title = firstQuestion
        } else {
            title = "Antigravity has \(questions.count) questions for you."
        }
        return QuestionPrompt(title: title, options: [], questions: questions)
    }

    public var hasError: Bool {
        errorMessage != nil
    }

    private var normalizedTerminationReason: String? {
        guard let raw = terminationReason, !raw.isEmpty else { return nil }
        return raw.uppercased()
    }

    public var isUserCanceled: Bool {
        normalizedTerminationReason == "USER_CANCELED"
    }

    public var hasExplicitTerminalFailure: Bool {
        if hasError { return true }
        switch normalizedTerminationReason {
        case "ERROR", "USER_CANCELED", "MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS",
             "MAX_STEPS_EXCEEDED", "MAX_TOKEN_BUDGET_EXCEEDED", "TERMINAL_CUSTOM_HOOK":
            return true
        default:
            return false
        }
    }

    public var canReadCompletedReply: Bool {
        !hasExplicitTerminalFailure
    }

    public var completionSummary: String {
        if isUserCanceled {
            return "Antigravity turn was canceled."
        }
        if hasError || normalizedTerminationReason == "ERROR" {
            if let errorMessage {
                return "Antigravity error: \(errorMessage)"
            }
            return "Antigravity stopped with an error."
        }
        switch normalizedTerminationReason {
        case "MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS", "MAX_STEPS_EXCEEDED":
            return "Antigravity reached its invocation limit."
        case "MAX_TOKEN_BUDGET_EXCEEDED":
            return "Antigravity reached its token budget."
        case "TERMINAL_CUSTOM_HOOK":
            return "Antigravity was stopped by a hook."
        default:
            return AntigravityRuntime.completedTurnSummary
        }
    }
}

private extension CodexHookJSONValue {
    var stringValue: String? {
        if case let .string(value) = self {
            return value
        }
        return nil
    }
}
