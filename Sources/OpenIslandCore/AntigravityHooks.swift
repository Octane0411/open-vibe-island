import Foundation

public enum AntigravityDesktop {
    public static let bundleIdentifier = "com.google.antigravity"
    public static let appName = "Antigravity.app"
    package static let completedTurnSummary = "Antigravity completed the turn."
    static let disconnectedSummary = "Antigravity status unavailable. Waiting for the next update."
    static let sessionRetention: TimeInterval = 86_400

    public static func dataDirectory(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home.appendingPathComponent(".gemini/antigravity", isDirectory: true).standardizedFileURL
    }
}

public enum AntigravityHookEvent: String, Codable, CaseIterable, Sendable {
    case preInvocation = "PreInvocation"
    case preToolUse = "PreToolUse"
    case stop = "Stop"

    public var passThroughOutput: String {
        switch self {
        case .preInvocation: "{}\n"
        case .preToolUse, .stop: "{\"decision\":\"allow\"}\n"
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
    public var initialUserPrompt: String?
    public var lastUserPrompt: String?
    public var modelName: String?
    public var recentToolNames: [String]?
    public var recentToolDetail: String?
    public var replyPreview: String?
    package var turn: AntigravityTurnState?

    public init(
        initialUserPrompt: String? = nil,
        lastUserPrompt: String? = nil,
        modelName: String? = nil,
        recentToolNames: [String]? = nil,
        recentToolDetail: String? = nil,
        replyPreview: String? = nil
    ) {
        self.initialUserPrompt = initialUserPrompt
        self.lastUserPrompt = lastUserPrompt
        self.modelName = modelName
        self.recentToolNames = recentToolNames
        self.recentToolDetail = recentToolDetail
        self.replyPreview = replyPreview
    }

    func preserving(_ previous: Self?) -> Self {
        var result = Self(
            initialUserPrompt: previous?.initialUserPrompt ?? initialUserPrompt,
            lastUserPrompt: lastUserPrompt ?? previous?.lastUserPrompt,
            modelName: modelName ?? previous?.modelName,
            recentToolNames: recentToolNames,
            recentToolDetail: recentToolDetail,
            replyPreview: replyPreview
        )
        result.turn = turn ?? previous?.turn
        return result
    }
}

public struct AntigravityHookPayload: Codable, Equatable, Sendable {
    public let event: AntigravityHookEvent
    public let conversationID: UUID
    public let workingDirectory: String?
    public let fullyIdle: Bool?
    public let executionNumber: Int?
    let firstReplyStepIndex: Int?
    public let terminationReason: String?
    public let hasError: Bool
    public let metadata: AntigravitySessionMetadata?

    private struct Input: Decodable {
        struct ToolCall: Decodable {
            struct Arguments: Decodable {
                let query: String?
            }

            let name: String?
            let args: Arguments?

            private enum CodingKeys: String, CodingKey { case name, args }

            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                name = try values.decodeIfPresent(String.self, forKey: .name)
                args = try? values.decode(Arguments.self, forKey: .args)
            }
        }

        let conversationId: UUID
        let workspacePaths: [String]?
        let transcriptPath: String?
        let artifactDirectoryPath: String?
        let fullyIdle: Bool?
        let executionNum: Int?
        let initialNumSteps: Int?
        let terminationReason: String?
        let error: String?
        let lastUserInput: String?
        let modelName: String?
        let toolCall: ToolCall?
    }

    /// All three Antigravity clients load the same global hook definition.
    /// Use their documented data directories first; an app bundle identifies
    /// the desktop client when the payload has no recognizable path.
    public static func decodeDesktopEvent(
        _ event: AntigravityHookEvent,
        from data: Data,
        bundleIdentifier: String?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> Self? {
        let input = try JSONDecoder().decode(Input.self, from: data)
        let geminiDirectory = homeDirectory.appendingPathComponent(".gemini", isDirectory: true)
        let desktopDirectory = AntigravityDesktop.dataDirectory(home: homeDirectory).path
        let otherDirectories = ["antigravity-cli", "antigravity-ide"].map {
            geminiDirectory.appendingPathComponent($0).standardizedFileURL.path
        }

        let transcriptURL = localURL(input.transcriptPath, homeDirectory: homeDirectory)
        let paths = [transcriptURL, localURL(input.artifactDirectoryPath, homeDirectory: homeDirectory)]
            .compactMap { $0?.path }
        func isInDirectory(_ path: String, _ directory: String) -> Bool {
            path == directory || path.hasPrefix(directory + "/")
        }
        guard !paths.contains(where: { path in
            otherDirectories.contains { isInDirectory(path, $0) }
        }) else { return nil }
        guard bundleIdentifier == AntigravityDesktop.bundleIdentifier
            || paths.contains(where: { isInDirectory($0, desktopDirectory) }) else { return nil }

        let prompt = preview(input.lastUserInput, limit: 600)
        let model = preview(input.modelName, limit: 100)
        let hadError = input.error?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let tool = event == .preToolUse ? input.toolCall?.name.flatMap(validToolName) : nil
        let metadata = AntigravitySessionMetadata(
            initialUserPrompt: prompt,
            lastUserPrompt: prompt,
            modelName: model,
            recentToolNames: tool.map { [$0] },
            recentToolDetail: tool == "search_web" ? preview(input.toolCall?.args?.query, limit: 160) : nil
        )
        return Self(
            event: event,
            conversationID: input.conversationId,
            workingDirectory: input.workspacePaths?.lazy.compactMap {
                localURL($0, homeDirectory: homeDirectory)?.path
            }.first,
            fullyIdle: input.fullyIdle,
            executionNumber: input.executionNum.flatMap { $0 >= 0 ? $0 : nil },
            firstReplyStepIndex: event == .preInvocation
                ? input.initialNumSteps.flatMap { $0 >= 0 ? $0 : nil } : nil,
            terminationReason: input.terminationReason,
            hasError: hadError,
            metadata: metadata
        )
    }

    private static func localURL(_ value: String?, homeDirectory: URL) -> URL? {
        guard let value else { return nil }
        if value.hasPrefix("~/") {
            return homeDirectory.appendingPathComponent(String(value.dropFirst(2))).standardizedFileURL
        }
        if value.hasPrefix("/") {
            return URL(fileURLWithPath: value).standardizedFileURL
        }
        guard let url = URL(string: value), url.isFileURL, url.path.hasPrefix("/"),
              url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
        return url.standardizedFileURL
    }

    private static func validToolName(_ name: String) -> String? {
        guard !name.isEmpty, name.utf8.count <= 80,
              name.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...90).contains(byte)
                      || (97...122).contains(byte) || byte == 95 || byte == 45
              }) else { return nil }
        return name
    }

    static func preview(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        let compact = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !compact.isEmpty else { return nil }
        let prefix = compact.prefix(limit + 1)
        return prefix.count > limit ? String(prefix.prefix(limit)) + "…" : compact
    }

    var sessionID: String { "antigravity:\(conversationID.uuidString.lowercased())" }

    var workspaceName: String {
        workingDirectory.map(WorkspaceNameResolver.workspaceName(for:)) ?? "Antigravity"
    }

    var jumpTarget: JumpTarget {
        JumpTarget(
            terminalApp: AntigravityDesktop.appName,
            workspaceName: workspaceName,
            paneTitle: "Antigravity \(conversationID.uuidString.prefix(8))",
            workingDirectory: workingDirectory
        )
    }

    var canReadCompletedReply: Bool {
        !hasError && terminationReason != "error" && terminationReason != "max_steps_exceeded"
    }

    var completionSummary: String {
        if hasError || terminationReason == "error" {
            return "Antigravity stopped with an error."
        }
        if terminationReason == "max_steps_exceeded" {
            return "Antigravity reached its step limit."
        }
        return AntigravityDesktop.completedTurnSummary
    }
}
