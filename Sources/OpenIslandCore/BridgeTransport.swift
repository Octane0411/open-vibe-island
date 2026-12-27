import Darwin
import Foundation

public enum BridgeSocketLocation {
    /// Stable per-user socket directory under ~/Library/Application Support.
    /// Unlike /tmp, this directory is not subject to periodic system cleanup.
    private static var stableDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("OpenIsland")
    }

    public static var defaultURL: URL {
        stableDirectoryURL.appendingPathComponent("bridge.sock")
    }

    /// Legacy path for backward compatibility with older hook binaries.
    public static var legacyURL: URL {
        URL(fileURLWithPath: "/tmp/open-island-\(getuid()).sock")
    }

    public static func currentURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = environment["OPEN_ISLAND_SOCKET_PATH"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }

        if let legacyPath = environment["VIBE_ISLAND_SOCKET_PATH"], !legacyPath.isEmpty {
            return URL(fileURLWithPath: legacyPath)
        }

        return defaultURL
    }

    public static func uniqueTestURL() -> URL {
        URL(fileURLWithPath: "/tmp/open-island-test-\(UUID().uuidString).sock")
    }
}

public enum BridgeTransportError: Error, LocalizedError {
    case alreadyConnected
    case notConnected
    case malformedEnvelope
    case responseTimedOut
    case requestTimedOut
    case listenerFailed(String)
    case socketPathTooLong
    case systemCallFailed(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .alreadyConnected:
            "The bridge client is already connected."
        case .notConnected:
            "The bridge client is not connected."
        case .malformedEnvelope:
            "The bridge transport received malformed data."
        case .responseTimedOut:
            "The local bridge timed out while waiting for a response."
        case .requestTimedOut:
            "The local bridge timed out while sending a request."
        case let .listenerFailed(message):
            "The local bridge listener failed: \(message)"
        case .socketPathTooLong:
            "The Unix socket path is too long for `sockaddr_un`."
        case let .systemCallFailed(name, code):
            "\(name) failed with errno \(code)."
        }
    }
}

public struct BridgeHello: Equatable, Codable, Sendable {
    public var protocolVersion: Int
    public var serverLabel: String

    public init(protocolVersion: Int = 1, serverLabel: String = "local-bridge") {
        self.protocolVersion = protocolVersion
        self.serverLabel = serverLabel
    }
}

public enum BridgeClientRole: String, Codable, Sendable {
    case observer
}

public enum BridgeCommand: Equatable, Codable, Sendable {
    case registerClient(role: BridgeClientRole)
    case requestQuestion(sessionID: String, prompt: QuestionPrompt)
    case resolvePermission(sessionID: String, resolution: PermissionResolution, requestID: UUID?)
    case answerQuestion(sessionID: String, response: QuestionPromptResponse, requestID: UUID?)
    case processCodexHook(CodexHookPayload)
    case processClaudeHook(ClaudeHookPayload)
    case processOpenCodeHook(OpenCodeHookPayload)
    case processCursorHook(CursorHookPayload)
    case processGeminiHook(GeminiHookPayload)
    case processAntigravityHook(AntigravityHookPayload)
    case processGrokHook(GrokHookPayload)
    case processPiHook(PiHookPayload)
    case processHermesHook(HermesHookPayload)

    private enum CodingKeys: String, CodingKey {
        case type
        case role
        case sessionID
        case requestID
        case prompt
        case resolution
        case response
        case codexHook
        case claudeHook
        case openCodeHook
        case cursorHook
        case geminiHook
        case antigravityHook
        case grokHook
        case piHook
        case hermesHook
    }

    private enum CommandType: String, Codable {
        case registerClient
        case requestQuestion
        case resolvePermission
        case answerQuestion
        case processCodexHook
        case processClaudeHook
        case processOpenCodeHook
        case processCursorHook
        case processGeminiHook
        case processAntigravityHook
        case processGrokHook
        case processPiHook
        case processHermesHook
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(CommandType.self, forKey: .type)

        switch type {
        case .registerClient:
            self = .registerClient(role: try container.decode(BridgeClientRole.self, forKey: .role))
        case .requestQuestion:
            self = .requestQuestion(
                sessionID: try container.decode(String.self, forKey: .sessionID),
                prompt: try container.decode(QuestionPrompt.self, forKey: .prompt)
            )
        case .resolvePermission:
            self = .resolvePermission(
                sessionID: try container.decode(String.self, forKey: .sessionID),
                resolution: try container.decode(PermissionResolution.self, forKey: .resolution),
                requestID: try container.decodeIfPresent(UUID.self, forKey: .requestID)
            )
        case .answerQuestion:
            self = .answerQuestion(
                sessionID: try container.decode(String.self, forKey: .sessionID),
                response: try container.decode(QuestionPromptResponse.self, forKey: .response),
                requestID: try container.decodeIfPresent(UUID.self, forKey: .requestID)
            )
        case .processCodexHook:
            self = .processCodexHook(try container.decode(CodexHookPayload.self, forKey: .codexHook))
        case .processClaudeHook:
            self = .processClaudeHook(try container.decode(ClaudeHookPayload.self, forKey: .claudeHook))
        case .processOpenCodeHook:
            self = .processOpenCodeHook(try container.decode(OpenCodeHookPayload.self, forKey: .openCodeHook))
        case .processCursorHook:
            self = .processCursorHook(try container.decode(CursorHookPayload.self, forKey: .cursorHook))
        case .processGeminiHook:
            self = .processGeminiHook(try container.decode(GeminiHookPayload.self, forKey: .geminiHook))
        case .processAntigravityHook:
            self = .processAntigravityHook(try container.decode(AntigravityHookPayload.self, forKey: .antigravityHook))
        case .processGrokHook:
            self = .processGrokHook(try container.decode(GrokHookPayload.self, forKey: .grokHook))
        case .processPiHook:
            self = .processPiHook(try container.decode(PiHookPayload.self, forKey: .piHook))
        case .processHermesHook:
            self = .processHermesHook(try container.decode(HermesHookPayload.self, forKey: .hermesHook))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case let .registerClient(role):
            try container.encode(CommandType.registerClient, forKey: .type)
            try container.encode(role, forKey: .role)
        case let .requestQuestion(sessionID, prompt):
            try container.encode(CommandType.requestQuestion, forKey: .type)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(prompt, forKey: .prompt)
        case let .resolvePermission(sessionID, resolution, requestID):
            try container.encode(CommandType.resolvePermission, forKey: .type)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(resolution, forKey: .resolution)
            try container.encodeIfPresent(requestID, forKey: .requestID)
        case let .answerQuestion(sessionID, response, requestID):
            try container.encode(CommandType.answerQuestion, forKey: .type)
            try container.encode(sessionID, forKey: .sessionID)
            try container.encode(response, forKey: .response)
            try container.encodeIfPresent(requestID, forKey: .requestID)
        case let .processCodexHook(payload):
            try container.encode(CommandType.processCodexHook, forKey: .type)
            try container.encode(payload, forKey: .codexHook)
        case let .processClaudeHook(payload):
            try container.encode(CommandType.processClaudeHook, forKey: .type)
            try container.encode(payload, forKey: .claudeHook)
        case let .processOpenCodeHook(payload):
            try container.encode(CommandType.processOpenCodeHook, forKey: .type)
            try container.encode(payload, forKey: .openCodeHook)
        case let .processCursorHook(payload):
            try container.encode(CommandType.processCursorHook, forKey: .type)
            try container.encode(payload, forKey: .cursorHook)
        case let .processGeminiHook(payload):
            try container.encode(CommandType.processGeminiHook, forKey: .type)
            try container.encode(payload, forKey: .geminiHook)
        case let .processAntigravityHook(payload):
            try container.encode(CommandType.processAntigravityHook, forKey: .type)
            try container.encode(payload, forKey: .antigravityHook)
        case let .processGrokHook(payload):
            try container.encode(CommandType.processGrokHook, forKey: .type)
            try container.encode(payload, forKey: .grokHook)
        case let .processPiHook(payload):
            try container.encode(CommandType.processPiHook, forKey: .type)
            try container.encode(payload, forKey: .piHook)
        case let .processHermesHook(payload):
            try container.encode(CommandType.processHermesHook, forKey: .type)
            try container.encode(payload, forKey: .hermesHook)
        }
    }
}

public enum BridgeResponse: Equatable, Codable, Sendable {
    case acknowledged
    case codexHookDirective(CodexHookDirective)
    case claudeHookDirective(ClaudeHookDirective)
    case openCodeHookDirective(OpenCodeHookDirective)
    case cursorHookDirective(CursorHookDirective)

    private enum CodingKeys: String, CodingKey {
        case type
        case directive
    }

    private enum ResponseType: String, Codable {
        case acknowledged
        case codexHookDirective
        case claudeHookDirective
        case openCodeHookDirective
        case cursorHookDirective
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(ResponseType.self, forKey: .type)

        switch type {
        case .acknowledged:
            self = .acknowledged
        case .codexHookDirective:
            self = .codexHookDirective(try container.decode(CodexHookDirective.self, forKey: .directive))
        case .claudeHookDirective:
            self = .claudeHookDirective(try container.decode(ClaudeHookDirective.self, forKey: .directive))
        case .openCodeHookDirective:
            self = .openCodeHookDirective(try container.decode(OpenCodeHookDirective.self, forKey: .directive))
        case .cursorHookDirective:
            self = .cursorHookDirective(try container.decode(CursorHookDirective.self, forKey: .directive))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case .acknowledged:
            try container.encode(ResponseType.acknowledged, forKey: .type)
        case let .codexHookDirective(directive):
            try container.encode(ResponseType.codexHookDirective, forKey: .type)
            try container.encode(directive, forKey: .directive)
        case let .claudeHookDirective(directive):
            try container.encode(ResponseType.claudeHookDirective, forKey: .type)
            try container.encode(directive, forKey: .directive)
        case let .openCodeHookDirective(directive):
            try container.encode(ResponseType.openCodeHookDirective, forKey: .type)
            try container.encode(directive, forKey: .directive)
        case let .cursorHookDirective(directive):
            try container.encode(ResponseType.cursorHookDirective, forKey: .type)
            try container.encode(directive, forKey: .directive)
        }
    }
}

public enum BridgeEnvelope: Equatable, Codable, Sendable {
    case hello(BridgeHello)
    case event(AgentEvent)
    case command(BridgeCommand)
    case response(BridgeResponse)

    private enum CodingKeys: String, CodingKey {
        case type
        case hello
        case event
        case command
        case response
    }

    private enum EnvelopeType: String, Codable {
        case hello
        case event
        case command
        case response
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(EnvelopeType.self, forKey: .type)

        switch type {
        case .hello:
            self = .hello(try container.decode(BridgeHello.self, forKey: .hello))
        case .event:
            self = .event(try container.decode(AgentEvent.self, forKey: .event))
        case .command:
            self = .command(try container.decode(BridgeCommand.self, forKey: .command))
        case .response:
            self = .response(try container.decode(BridgeResponse.self, forKey: .response))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case let .hello(payload):
            try container.encode(EnvelopeType.hello, forKey: .type)
            try container.encode(payload, forKey: .hello)
        case let .event(payload):
            try container.encode(EnvelopeType.event, forKey: .type)
            try container.encode(payload, forKey: .event)
        case let .command(payload):
            try container.encode(EnvelopeType.command, forKey: .type)
            try container.encode(payload, forKey: .command)
        case let .response(payload):
            try container.encode(EnvelopeType.response, forKey: .type)
            try container.encode(payload, forKey: .response)
        }
    }
}

public enum BridgeCodec {
    private static let newline = UInt8(ascii: "\n")

    public static func encodeLine(_ envelope: BridgeEnvelope) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970

        var data = try encoder.encode(envelope)
        data.append(newline)
        return data
    }

    /// Decodes every complete newline-delimited envelope in `buffer`, leaving any
    /// trailing partial line buffered for the next call.
    ///
    /// `scanCursor` pairs with `buffer` across calls: it records how many leading
    /// bytes have already been scanned without finding a newline. Resuming there
    /// keeps a large line that arrives as many small reads linear; restarting from
    /// the front on every call was O(n²) and burned seconds of CPU per multi-megabyte
    /// payload. Callers must reset the cursor to zero whenever they clear `buffer`.
    public static func decodeLines(from buffer: inout Data, scanCursor: inout Int) throws -> [BridgeEnvelope] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970

        var messages: [BridgeEnvelope] = []

        while let newlineIndex = firstNewline(in: buffer, scanCursor: &scanCursor) {
            let line = buffer.prefix(upTo: newlineIndex)
            buffer.removeSubrange(...newlineIndex)

            // Bytes past the consumed newline have not been scanned yet.
            scanCursor = 0

            guard !line.isEmpty else {
                continue
            }

            do {
                let message = try decoder.decode(BridgeEnvelope.self, from: Data(line))
                messages.append(message)
            } catch {
                throw BridgeTransportError.malformedEnvelope
            }
        }

        return messages
    }

    private static func firstNewline(in buffer: Data, scanCursor: inout Int) -> Data.Index? {
        let scannedByteCount = min(max(scanCursor, 0), buffer.count)
        let searchStart = buffer.index(buffer.startIndex, offsetBy: scannedByteCount)

        guard let newlineIndex = buffer[searchStart...].firstIndex(of: newline) else {
            scanCursor = buffer.count
            return nil
        }

        return newlineIndex
    }
}

func withUnixSocketAddress<T>(
    path: String,
    _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> T
) throws -> T {
    var address = sockaddr_un()
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    address.sun_family = sa_family_t(AF_UNIX)

    let pathBytes = Array(path.utf8)
    let maxPathLength = MemoryLayout.size(ofValue: address.sun_path)

    guard pathBytes.count < maxPathLength else {
        throw BridgeTransportError.socketPathTooLong
    }

    withUnsafeMutableBytes(of: &address.sun_path) { rawBuffer in
        rawBuffer.initializeMemory(as: UInt8.self, repeating: 0)

        for (index, byte) in pathBytes.enumerated() {
            rawBuffer[index] = byte
        }
    }

    let length = socklen_t(
        MemoryLayout.size(ofValue: address.sun_len) +
        MemoryLayout.size(ofValue: address.sun_family) +
        pathBytes.count + 1
    )

    return try withUnsafePointer(to: &address) { pointer in
        try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
            try body(sockaddrPointer, length)
        }
    }
}

func makeSocketNonBlocking(_ fileDescriptor: Int32) throws {
    let currentFlags = fcntl(fileDescriptor, F_GETFL)
    guard currentFlags != -1 else {
        throw BridgeTransportError.systemCallFailed("fcntl(F_GETFL)", errno)
    }

    guard fcntl(fileDescriptor, F_SETFL, currentFlags | O_NONBLOCK) != -1 else {
        throw BridgeTransportError.systemCallFailed("fcntl(F_SETFL)", errno)
    }
}

func disableSocketSigPipe(_ fileDescriptor: Int32) throws {
    var enabled: Int32 = 1
    guard setsockopt(
        fileDescriptor,
        SOL_SOCKET,
        SO_NOSIGPIPE,
        &enabled,
        socklen_t(MemoryLayout<Int32>.size)
    ) != -1 else {
        throw BridgeTransportError.systemCallFailed("setsockopt(SO_NOSIGPIPE)", errno)
    }
}

/// Writes all of `data`, retrying while the socket buffer is full.
///
/// Without a deadline it waits for the peer as long as it takes. With one, it
/// throws `requestTimedOut` once the deadline has passed with data still
/// unwritten. Deadline-bearing writes temporarily use nonblocking mode so
/// progress by a slow reader cannot extend an individual write indefinitely.
func writeAll(_ data: Data, to fileDescriptor: Int32, deadline: Date? = nil) throws {
    let originalFlags = deadline == nil ? nil : fcntl(fileDescriptor, F_GETFL)
    if let originalFlags {
        guard originalFlags != -1,
              fcntl(fileDescriptor, F_SETFL, originalFlags | O_NONBLOCK) != -1 else {
            throw BridgeTransportError.systemCallFailed("fcntl", errno)
        }
    }
    defer {
        if let originalFlags { _ = fcntl(fileDescriptor, F_SETFL, originalFlags) }
    }
    var remaining = data[...]

    while !remaining.isEmpty {
        if let deadline, Date() >= deadline {
            throw BridgeTransportError.requestTimedOut
        }

        let bytesWritten = remaining.withUnsafeBytes { rawBuffer -> Int in
            let baseAddress = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self)
            return write(fileDescriptor, baseAddress, rawBuffer.count)
        }

        if bytesWritten > 0 {
            remaining.removeFirst(bytesWritten)
            continue
        }

        if bytesWritten == -1 && errno == EINTR { continue }
        if bytesWritten == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) {
            if let deadline {
                let budget = deadline.timeIntervalSinceNow
                guard budget > 0 else { throw BridgeTransportError.requestTimedOut }
                var descriptor = pollfd(fd: fileDescriptor, events: Int16(POLLOUT), revents: 0)
                let milliseconds = Int32(min(Double(Int32.max), max(1, ceil(budget * 1_000))))
                let result = poll(&descriptor, 1, milliseconds)
                if result == -1 && errno != EINTR {
                    throw BridgeTransportError.systemCallFailed("poll", errno)
                }
                if result > 0 && descriptor.revents & Int16(POLLNVAL) != 0 {
                    throw BridgeTransportError.systemCallFailed("poll", EBADF)
                }
                if result > 0 && descriptor.revents & Int16(POLLERR | POLLHUP) != 0 {
                    throw BridgeTransportError.systemCallFailed("write", EPIPE)
                }
            } else {
                usleep(1_000)
            }
            continue
        }

        throw BridgeTransportError.systemCallFailed("write", errno)
    }
    if let originalFlags, fcntl(fileDescriptor, F_SETFL, originalFlags) == -1 {
        throw BridgeTransportError.systemCallFailed("fcntl", errno)
    }
}
