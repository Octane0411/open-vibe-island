import Darwin
import Foundation

/// Reads only the tail of the verified desktop conversation's local transcript.
/// Tool output, internal thinking and the supplied hook path are ignored.
enum AntigravityReplyReader {
    struct Reply: Equatable, Sendable {
        let text: String
        let stepIndex: Int?
        let createdAt: Date?
    }

    struct Correlation: Sendable {
        var startedAt: Date?
        var previousCompletion: Date?
        var previousReplyStepIndex: Int?
        var replyAlreadyOnDisk: Reply?

        func accepts(_ reply: Reply) -> Bool {
            if let replyAlreadyOnDisk {
                if let seenStep = replyAlreadyOnDisk.stepIndex, let step = reply.stepIndex {
                    guard step > seenStep else { return false }
                } else if let seenAt = replyAlreadyOnDisk.createdAt, let createdAt = reply.createdAt {
                    guard createdAt > seenAt else { return false }
                } else if reply == replyAlreadyOnDisk {
                    return false
                }
            }

            if let previousReplyStepIndex, let step = reply.stepIndex {
                return step > previousReplyStepIndex
            }
            if let previousCompletion {
                guard let createdAt = reply.createdAt else { return false }
                // Records sometimes omit fractional seconds. The same second
                // cannot disambiguate two turns without trajectory indices.
                return createdAt.timeIntervalSince1970 > floor(previousCompletion.timeIntervalSince1970)
            }
            return startedAt == nil || reply.createdAt != nil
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

    static func reply(
        desktopDirectory: URL,
        conversationID: UUID,
        expectedPrompt: String?,
        startedAt: Date?
    ) -> Reply? {
        let prompt = userPrompt(in: expectedPrompt)
        guard prompt != nil || startedAt != nil else { return nil }
        let brain = desktopDirectory.appendingPathComponent("brain", isDirectory: true).resolvingSymlinksInPath()
        let url = brain.appendingPathComponent(conversationID.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent(".system_generated/logs/transcript.jsonl")
        guard url.resolvingSymlinksInPath().path == url.path else { return nil }
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }

        let maxBytes = 256 * 1024
        guard let size = try? file.seekToEnd() else { return nil }
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        do {
            try file.seek(toOffset: start)
            guard let data = try file.read(upToCount: maxBytes) else { return nil }
            let lines = data.split(separator: 0x0a)
            let completeLines = start > 0 ? lines.dropFirst() : lines[...]
            let decoder = JSONDecoder()
            var reply: Reply?
            var freshByTime = false

            for (index, line) in completeLines.reversed().enumerated() {
                guard let record = try? decoder.decode(Record.self, from: Data(line)) else {
                    if index == 0, data.last != 0x0a { return nil }
                    continue
                }
                if record.type == "USER_INPUT" {
                    if let prompt {
                        return userPrompt(in: record.content) == prompt ? reply : nil
                    }
                    return freshByTime ? reply : nil
                }
                guard reply == nil, record.type == "PLANNER_RESPONSE", record.source == "MODEL" else { continue }
                guard record.status == "DONE", record.toolCalls?.isEmpty != false,
                      let text = AntigravityHookPayload.preview(record.content, limit: 800) else { return nil }
                let createdAt = transcriptDate(record.createdAt)
                if let startedAt, let createdAt {
                    // Timestamps in the transcript may only have seconds.
                    guard createdAt >= startedAt.addingTimeInterval(-1) else { return nil }
                    freshByTime = true
                }
                reply = Reply(text: text, stepIndex: record.stepIndex, createdAt: createdAt)
            }
            // A long turn may start before the bounded window.
            return freshByTime ? reply : nil
        } catch {
            return nil
        }
    }

    private static func userPrompt(in input: String?) -> String? {
        guard let input else { return nil }
        if let start = input.range(of: "<USER_REQUEST>"),
           let end = input.range(of: "</USER_REQUEST>", range: start.upperBound..<input.endIndex) {
            return AntigravityHookPayload.preview(String(input[start.upperBound..<end.lowerBound]), limit: 600)
        }
        return AntigravityHookPayload.preview(input, limit: 600)
    }

    private static func transcriptDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)
    }
}
