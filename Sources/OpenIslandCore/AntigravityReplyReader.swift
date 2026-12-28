import Darwin
import Foundation

/// Reads only the bounded tail of a verified Antigravity conversation transcript.
/// Internal thinking, tool output, symlinks, and paths outside the client's
/// `<dataDir>/brain/<conversationID>/` directory are rejected.
enum AntigravityReplyReader {
    struct Reply: Equatable, Sendable {
        let preview: String
        let body: String
        let stepIndex: Int?
        let createdAt: Date?
    }

    /// Distinguishes an existing readable transcript with no matching reply from
    /// an unreadable or missing file so baseline correlation never confuses the two.
    enum ReadResult: Equatable, Sendable {
        case reply(Reply)
        case empty
        case unreadable
    }

    struct Correlation: Sendable {
        var startedAt: Date?
        var firstReplyStepIndex: Int?
        var previousCompletion: Date?
        var lastConfirmedReplyStepIndex: Int?
        var previousTurnHadReply: Bool
        var baseline: ReadResult

        init(
            startedAt: Date? = nil,
            firstReplyStepIndex: Int? = nil,
            previousCompletion: Date? = nil,
            lastConfirmedReplyStepIndex: Int? = nil,
            previousTurnHadReply: Bool = false,
            baseline: ReadResult = .unreadable
        ) {
            self.startedAt = startedAt
            self.firstReplyStepIndex = firstReplyStepIndex
            self.previousCompletion = previousCompletion
            self.lastConfirmedReplyStepIndex = lastConfirmedReplyStepIndex
            self.previousTurnHadReply = previousTurnHadReply
            self.baseline = baseline
        }

        func accepts(_ reply: Reply) -> Bool {
            if let bound = lastConfirmedReplyStepIndex, let step = reply.stepIndex, step <= bound {
                return false
            }
            if let firstReplyStepIndex, let step = reply.stepIndex {
                return step >= firstReplyStepIndex
            }
            if let startedAt {
                // Whole-second timestamps rounded down to the same second as the
                // start can belong to an earlier turn; step indices above handle
                // sub-second turns unambiguously.
                return reply.createdAt.map { $0 >= startedAt } ?? false
            }
            if previousTurnHadReply, lastConfirmedReplyStepIndex != nil, reply.stepIndex != nil {
                return true
            }
            if let previousCompletion {
                return reply.createdAt.map { $0 > previousCompletion } ?? false
            }

            // No prior bridge history (missed start hook on a cold session).
            // Require strictly new evidence relative to the baseline captured at Stop
            // rather than trusting an arbitrary wall-clock window that could match
            // a previous turn with the same prompt.
            switch baseline {
            case .empty:
                return true
            case let .reply(previous):
                if let previousStep = previous.stepIndex, let step = reply.stepIndex {
                    return step > previousStep
                }
                if let previousDate = previous.createdAt, let currentDate = reply.createdAt {
                    return currentDate > previousDate
                }
                return reply.body != previous.body
            case .unreadable:
                return false
            }
        }
    }

    private struct Record: Decodable {
        struct ToolCall: Decodable {}

        let type: String
        let source: String?
        let status: String?
        let content: String?
        let createdAt: String?
        let stepIndex: Int?
        let toolCalls: [ToolCall]?

        private enum CodingKeys: String, CodingKey {
            case type, source, status, content
            case createdAt = "created_at"
            case stepIndex = "step_index"
            case toolCalls = "tool_calls"
        }
    }

    static let maxTailBytes = 256 * 1024

    private enum CandidateResolution {
        case file(URL)
        case missing
        case rejected
    }

    static func read(
        homeDirectory: URL,
        surface: AntigravitySurface,
        conversationID: String,
        suppliedTranscriptPath: String? = nil,
        expectedPrompt: String?,
        startedAt: Date?
    ) -> ReadResult {
        let prompt = AntigravityHookPayload.unwrapUserRequest(expectedPrompt, limit: 600)
        guard prompt != nil || startedAt != nil else { return .unreadable }
        let url: URL
        switch resolveTranscriptCandidate(
            homeDirectory: homeDirectory,
            surface: surface,
            conversationID: conversationID,
            suppliedTranscriptPath: suppliedTranscriptPath
        ) {
        case let .file(resolved):
            url = resolved
        case .missing:
            return .empty
        case .rejected:
            return .unreadable
        }

        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            return errno == ENOENT ? .empty : .unreadable
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }

        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            return .unreadable
        }

        guard let size = try? file.seekToEnd() else { return .unreadable }
        if size == 0 { return .empty }
        let start = size > UInt64(maxTailBytes) ? size - UInt64(maxTailBytes) : 0
        do {
            try file.seek(toOffset: start)
            guard let data = try file.read(upToCount: maxTailBytes) else { return .unreadable }
            return parseTail(data, startsMidFile: start > 0, expectedPrompt: prompt, allowWindowCutoff: startedAt != nil)
        } catch {
            return .unreadable
        }
    }

    /// Resolves a verified regular transcript path inside `<dataDir>/brain/<conversationID>/`.
    /// Accepts `transcript.jsonl` or `transcript_full.jsonl` when supplied by the hook,
    /// rejecting symlinks and path traversal segments.
    private static func resolveTranscriptCandidate(
        homeDirectory: URL,
        surface: AntigravitySurface,
        conversationID: String,
        suppliedTranscriptPath: String?
    ) -> CandidateResolution {
        guard isSafeConversationID(conversationID) else { return .rejected }
        let dataDirectory = AntigravityRuntime.dataDirectory(for: surface, home: homeDirectory)
        let brainRoot = dataDirectory
            .appendingPathComponent("brain", isDirectory: true)
            .resolvingSymlinksInPath()
        let conversationRoot = brainRoot
            .appendingPathComponent(conversationID, isDirectory: true)
        guard conversationRoot.resolvingSymlinksInPath().path == conversationRoot.path else {
            return .rejected
        }

        let logsDirectory = conversationRoot
            .appendingPathComponent(".system_generated/logs", isDirectory: true)
        let defaultURL = logsDirectory.appendingPathComponent("transcript.jsonl")

        var candidates: [URL] = []
        let expectedPrefix = conversationRoot.path + "/"
        if let rawSupplied = suppliedTranscriptPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawSupplied.isEmpty,
           let supplied = AntigravityHookPayload.localURL(rawSupplied, homeDirectory: homeDirectory) {
            let fileName = supplied.lastPathComponent
            let resolvedSupplied = supplied.resolvingSymlinksInPath()
            if supplied.path.hasPrefix(expectedPrefix) && resolvedSupplied.path != supplied.path {
                return .rejected
            }
            if (fileName == "transcript.jsonl" || fileName == "transcript_full.jsonl"),
               resolvedSupplied.path == supplied.path,
               resolvedSupplied.path.hasPrefix(expectedPrefix) {
                candidates.append(resolvedSupplied)
            }
        }
        if !candidates.contains(defaultURL) {
            candidates.append(defaultURL)
        }
        let fullURL = logsDirectory.appendingPathComponent("transcript_full.jsonl")
        if !candidates.contains(fullURL) {
            candidates.append(fullURL)
        }

        for candidate in candidates {
            guard candidate.resolvingSymlinksInPath().path == candidate.path else {
                return .rejected
            }
            var info = stat()
            if lstat(candidate.path, &info) == 0 {
                if info.st_mode & S_IFMT == S_IFREG {
                    return .file(candidate)
                }
                return .rejected
            }
            if errno != ENOENT && errno != ENOTDIR {
                return .rejected
            }
        }
        return .missing
    }

    private static func isSafeConversationID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128, value != ".", value != ".." else {
            return false
        }
        return !value.contains("/") && !value.contains("\\") && !value.contains("\0")
    }

    private static func parseTail(
        _ data: Data,
        startsMidFile: Bool,
        expectedPrompt: String?,
        allowWindowCutoff: Bool
    ) -> ReadResult {
        let lines = data.split(separator: 0x0a)
        let completeLines = startsMidFile ? lines.dropFirst() : lines[...]
        let decoder = JSONDecoder()
        var reply: Reply?

        for (index, line) in completeLines.reversed().enumerated() {
            guard let record = try? decoder.decode(Record.self, from: Data(line)) else {
                // Trailing line without newline may still be mid-flush; wait for retry.
                if index == 0, data.last != 0x0a { return .empty }
                continue
            }
            if record.type == "USER_INPUT" {
                if let expectedPrompt {
                    guard AntigravityHookPayload.unwrapUserRequest(record.content, limit: 600) == expectedPrompt else {
                        return .empty
                    }
                    return reply.map(ReadResult.reply) ?? .empty
                }
                return reply.map(ReadResult.reply) ?? .empty
            }
            guard reply == nil, record.type == "PLANNER_RESPONSE" else { continue }
            if let source = record.source, source != "MODEL" { continue }
            if let status = record.status, status != "DONE" { return .empty }
            guard record.toolCalls?.isEmpty != false else { return .empty }
            guard let preview = AntigravityHookPayload.preview(record.content, limit: 800),
                  let body = AntigravityHookPayload.preserveNewlines(record.content, limit: 4_000) else {
                return .empty
            }
            reply = Reply(
                preview: preview,
                body: body,
                stepIndex: record.stepIndex,
                createdAt: transcriptDate(record.createdAt)
            )
        }

        // A long turn may start before the bounded 256 KiB tail window.
        if allowWindowCutoff, let reply {
            return .reply(reply)
        }
        return .empty
    }

    private static func transcriptDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)
    }
}
