import Foundation

/// Antigravity CLI (`agy`) lifecycle hook input.
///
/// `agy` loads named hook definitions from `~/.gemini/config/hooks.json` and
/// sends camelCase JSON on stdin. Antigravity CLI replaces Gemini CLI, so its
/// events are translated into `GeminiHookPayload` and reuse the Gemini session
/// path instead of adding a new agent pipeline.
public struct AntigravityCLIHookPayload: Equatable, Codable, Sendable {
    public var hookEventName: String
    public var conversationID: String?
    public var cwd: String?
    public var workspacePaths: [String]?
    public var transcriptPath: String?
    public var artifactDirectoryPath: String?
    public var lastUserInput: String?
    public var invocationNum: Int?
    public var fullyIdle: Bool?

    private enum CodingKeys: String, CodingKey {
        case hookEventName
        case conversationID = "conversationId"
        case cwd
        case workspacePaths
        case transcriptPath
        case artifactDirectoryPath
        case lastUserInput
        case invocationNum
        case fullyIdle
    }

    public init(
        hookEventName: String,
        conversationID: String?,
        cwd: String? = nil,
        workspacePaths: [String]? = nil,
        transcriptPath: String? = nil,
        artifactDirectoryPath: String? = nil,
        lastUserInput: String? = nil,
        invocationNum: Int? = nil,
        fullyIdle: Bool? = nil
    ) {
        self.hookEventName = hookEventName
        self.conversationID = conversationID
        self.cwd = cwd
        self.workspacePaths = workspacePaths
        self.transcriptPath = transcriptPath
        self.artifactDirectoryPath = artifactDirectoryPath
        self.lastUserInput = lastUserInput
        self.invocationNum = invocationNum
        self.fullyIdle = fullyIdle
    }
}

public enum AntigravityCLIHooks {
    /// Hook events the managed definition subscribes to.
    public static let subscribedEvents = ["SessionStart", "PreInvocation", "Stop"]

    /// `agy` expects a JSON object on stdout. An empty object leaves the
    /// agent's behavior unchanged for every subscribed event.
    public static let passThroughOutput = Data("{}\n".utf8)

    /// The CLI's data directory. Antigravity.app and the IDE load the same
    /// global hooks file but write elsewhere, so events outside this directory
    /// are ignored here.
    public static func dataDirectory(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true).standardizedFileURL
    }

    /// Maps an `agy` event onto the Gemini lifecycle:
    /// `SessionStart` → `SessionStart`, the first `PreInvocation` of a turn →
    /// `BeforeAgent`, and a fully idle `Stop` → `AfterAgent`.
    /// Returns nil for events that should not change session state.
    public static func geminiPayload(
        from input: AntigravityCLIHookPayload,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        replyReader: (String) -> String? = { AntigravityCLITranscript.lastReply(atPath: $0) }
    ) -> GeminiHookPayload? {
        guard let sessionID = nonEmpty(input.conversationID),
              isCLIEvent(input, homeDirectory: homeDirectory) else {
            return nil
        }

        let cwd = nonEmpty(input.cwd)
            ?? input.workspacePaths?.lazy.compactMap(nonEmpty).first
            ?? homeDirectory.path
        var payload = GeminiHookPayload(
            cwd: cwd,
            hookEventName: .sessionStart,
            sessionID: sessionID,
            transcriptPath: localPath(input.transcriptPath, homeDirectory: homeDirectory)
        )

        switch input.hookEventName {
        case "SessionStart":
            payload.source = "startup"
        case "PreInvocation":
            // PreInvocation runs before every model call; the first one
            // (invocationNum 0) starts the turn.
            guard (input.invocationNum ?? 0) == 0 else { return nil }
            payload.hookEventName = .beforeAgent
            payload.prompt = nonEmpty(input.lastUserInput)
        case "Stop":
            // Stop also fires while background work continues.
            guard input.fullyIdle != false else { return nil }
            payload.hookEventName = .afterAgent
            payload.promptResponse = payload.transcriptPath.flatMap(replyReader)
        default:
            return nil
        }

        return payload
    }

    static func isCLIEvent(_ input: AntigravityCLIHookPayload, homeDirectory: URL) -> Bool {
        let directory = dataDirectory(home: homeDirectory).path
        return [input.transcriptPath, input.artifactDirectoryPath]
            .compactMap { localPath($0, homeDirectory: homeDirectory) }
            .contains { $0 == directory || $0.hasPrefix(directory + "/") }
    }

    /// Expands a leading `~` and standardizes the path, so the value used for
    /// the CLI check is also the one the transcript reader opens.
    private static func localPath(_ path: String?, homeDirectory: URL) -> String? {
        guard var path = nonEmpty(path) else { return nil }
        if path == "~" || path.hasPrefix("~/") {
            path = homeDirectory.path + path.dropFirst()
        }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }
}

/// Reads the final model reply from an `agy` transcript
/// (`.../brain/<id>/.system_generated/logs/transcript_full.jsonl`).
public enum AntigravityCLITranscript {
    static let maxBytes = 256 * 1024
    static let maxReplyLength = 2_000

    public static func lastReply(atPath path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.readToEnd() else {
            return nil
        }

        return lastReply(inTranscript: data)
    }

    static func lastReply(inTranscript data: Data) -> String? {
        let lines = data.split(separator: UInt8(ascii: "\n"))
        for line in lines.reversed() {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  object["type"] as? String == "PLANNER_RESPONSE",
                  let content = object["content"] as? String else {
                continue
            }

            let reply = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !reply.isEmpty {
                return String(reply.prefix(maxReplyLength))
            }
        }
        return nil
    }
}
