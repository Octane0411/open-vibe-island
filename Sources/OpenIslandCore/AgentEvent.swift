import Foundation

/// Supplies missing observer context without announcing a new session.
/// AgentSession's persistence codec omits runtime flags, so carry those flags
/// explicitly for transport without changing persisted-session semantics.
public struct SessionContextRestored: Equatable, Codable, Sendable {
    public var session: AgentSession

    public init(session: AgentSession) {
        self.session = session
    }

    private enum CodingKeys: String, CodingKey {
        case session
        case isRemote
        case isHookManaged
        case isCodexAppSession
        case isSessionEnded
        case isProcessAlive
        case processNotSeenCount
        case lastHeartbeatAt
        case heartbeatReconnectStartedAt
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        session = try values.decode(AgentSession.self, forKey: .session)
        session.isRemote = try values.decode(Bool.self, forKey: .isRemote)
        session.isHookManaged = try values.decode(Bool.self, forKey: .isHookManaged)
        session.isCodexAppSession = try values.decode(Bool.self, forKey: .isCodexAppSession)
        session.isSessionEnded = try values.decode(Bool.self, forKey: .isSessionEnded)
        session.isProcessAlive = try values.decode(Bool.self, forKey: .isProcessAlive)
        session.processNotSeenCount = try values.decode(Int.self, forKey: .processNotSeenCount)
        session.lastHeartbeatAt = try values.decodeIfPresent(Date.self, forKey: .lastHeartbeatAt)
        session.heartbeatReconnectStartedAt = try values.decodeIfPresent(Date.self, forKey: .heartbeatReconnectStartedAt)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(session, forKey: .session)
        try values.encode(session.isRemote, forKey: .isRemote)
        try values.encode(session.isHookManaged, forKey: .isHookManaged)
        try values.encode(session.isCodexAppSession, forKey: .isCodexAppSession)
        try values.encode(session.isSessionEnded, forKey: .isSessionEnded)
        try values.encode(session.isProcessAlive, forKey: .isProcessAlive)
        try values.encode(session.processNotSeenCount, forKey: .processNotSeenCount)
        try values.encodeIfPresent(session.lastHeartbeatAt, forKey: .lastHeartbeatAt)
        try values.encodeIfPresent(session.heartbeatReconnectStartedAt, forKey: .heartbeatReconnectStartedAt)
    }
}

public struct SessionStarted: Equatable, Codable, Sendable {
    public var sessionID: String
    public var title: String
    public var tool: AgentTool
    public var origin: SessionOrigin?
    public var initialPhase: SessionPhase
    public var summary: String
    public var timestamp: Date
    public var jumpTarget: JumpTarget?
    public var codexMetadata: CodexSessionMetadata?
    public var claudeMetadata: ClaudeSessionMetadata?
    public var geminiMetadata: GeminiSessionMetadata?
    public var openCodeMetadata: OpenCodeSessionMetadata?
    public var cursorMetadata: CursorSessionMetadata?
    public var piMetadata: PiSessionMetadata?
    public var hermesMetadata: HermesSessionMetadata?
    public var antigravityMetadata: AntigravitySessionMetadata?
    public var isRemote: Bool

    public init(
        sessionID: String,
        title: String,
        tool: AgentTool,
        origin: SessionOrigin? = nil,
        initialPhase: SessionPhase = .running,
        summary: String,
        timestamp: Date,
        jumpTarget: JumpTarget? = nil,
        codexMetadata: CodexSessionMetadata? = nil,
        claudeMetadata: ClaudeSessionMetadata? = nil,
        geminiMetadata: GeminiSessionMetadata? = nil,
        openCodeMetadata: OpenCodeSessionMetadata? = nil,
        cursorMetadata: CursorSessionMetadata? = nil,
        piMetadata: PiSessionMetadata? = nil,
        hermesMetadata: HermesSessionMetadata? = nil,
        antigravityMetadata: AntigravitySessionMetadata? = nil,
        isRemote: Bool = false
    ) {
        self.sessionID = sessionID
        self.title = title
        self.tool = tool
        self.origin = origin
        self.initialPhase = initialPhase
        self.summary = summary
        self.timestamp = timestamp
        self.jumpTarget = jumpTarget
        self.codexMetadata = codexMetadata
        self.claudeMetadata = claudeMetadata
        self.geminiMetadata = geminiMetadata
        self.openCodeMetadata = openCodeMetadata
        self.cursorMetadata = cursorMetadata
        self.piMetadata = piMetadata
        self.hermesMetadata = hermesMetadata
        self.antigravityMetadata = antigravityMetadata
        self.isRemote = isRemote
    }
}

public struct SessionActivityUpdated: Equatable, Codable, Sendable {
    public var sessionID: String
    public var summary: String
    public var phase: SessionPhase
    public var timestamp: Date
    public var antigravityMetadata: AntigravitySessionMetadata?
    /// Set only when this event finishes a specific permission or question.
    public var resolvedRequestID: UUID?
    public var resolvedRequestIssuedAt: Date?
    /// Status receipt time orders presentation but is not production-time activity.
    public var isStatusObservation: Bool?
    public var codexTurnID: String?
    public var startsNewTurn: Bool?
    /// Original start time when a rollout poll folds a whole turn into one snapshot.
    public var codexTurnStartedAt: Date?

    public init(
        sessionID: String,
        summary: String,
        phase: SessionPhase,
        timestamp: Date,
        antigravityMetadata: AntigravitySessionMetadata? = nil,
        resolvedRequestID: UUID? = nil,
        resolvedRequestIssuedAt: Date? = nil,
        isStatusObservation: Bool? = nil,
        codexTurnID: String? = nil,
        startsNewTurn: Bool? = nil,
        codexTurnStartedAt: Date? = nil
    ) {
        self.sessionID = sessionID
        self.summary = summary
        self.phase = phase
        self.timestamp = timestamp
        self.antigravityMetadata = antigravityMetadata
        self.resolvedRequestID = resolvedRequestID
        self.resolvedRequestIssuedAt = resolvedRequestIssuedAt
        self.isStatusObservation = isStatusObservation
        self.codexTurnID = codexTurnID
        self.startsNewTurn = startsNewTurn
        self.codexTurnStartedAt = codexTurnStartedAt
    }
}

public struct PermissionRequested: Equatable, Codable, Sendable {
    public var sessionID: String
    public var request: PermissionRequest
    public var timestamp: Date

    public init(
        sessionID: String,
        request: PermissionRequest,
        timestamp: Date
    ) {
        self.sessionID = sessionID
        self.request = request
        self.timestamp = timestamp
    }
}

public struct QuestionAsked: Equatable, Codable, Sendable {
    public var sessionID: String
    public var prompt: QuestionPrompt
    public var timestamp: Date

    public init(
        sessionID: String,
        prompt: QuestionPrompt,
        timestamp: Date
    ) {
        self.sessionID = sessionID
        self.prompt = prompt
        self.timestamp = timestamp
    }
}

public struct SessionCompleted: Equatable, Codable, Sendable {
    public var sessionID: String
    public var summary: String
    public var timestamp: Date
    public var isInterrupt: Bool?
    /// When `true`, the agent session itself has ended (e.g. Claude Code's
    /// `SessionEnd` hook). Distinguishes a full session teardown from a
    /// turn-level completion (`Stop`/`StopFailure`) where the CLI is still
    /// running and waiting for the next user prompt.
    public var isSessionEnd: Bool?
    public var antigravityMetadata: AntigravitySessionMetadata?
    public var resolvedRequestID: UUID?
    public var resolvedRequestIssuedAt: Date?
    public var codexTurnID: String?
    /// Production completion time when a rollout's display timestamp advances later.
    public var codexTurnCompletedAt: Date?
    /// Retained start evidence distinguishes a missing boundary from a rejected one.
    public var codexTurnStartedAt: Date?

    public init(
        sessionID: String,
        summary: String,
        timestamp: Date,
        isInterrupt: Bool? = nil,
        isSessionEnd: Bool? = nil,
        antigravityMetadata: AntigravitySessionMetadata? = nil,
        resolvedRequestID: UUID? = nil,
        resolvedRequestIssuedAt: Date? = nil,
        codexTurnID: String? = nil,
        codexTurnCompletedAt: Date? = nil,
        codexTurnStartedAt: Date? = nil
    ) {
        self.sessionID = sessionID
        self.summary = summary
        self.timestamp = timestamp
        self.isInterrupt = isInterrupt
        self.isSessionEnd = isSessionEnd
        self.antigravityMetadata = antigravityMetadata
        self.resolvedRequestID = resolvedRequestID
        self.resolvedRequestIssuedAt = resolvedRequestIssuedAt
        self.codexTurnID = codexTurnID
        self.codexTurnCompletedAt = codexTurnCompletedAt
        self.codexTurnStartedAt = codexTurnStartedAt
    }
}

public struct JumpTargetUpdated: Equatable, Codable, Sendable {
    public var sessionID: String
    public var jumpTarget: JumpTarget
    public var timestamp: Date

    public init(
        sessionID: String,
        jumpTarget: JumpTarget,
        timestamp: Date
    ) {
        self.sessionID = sessionID
        self.jumpTarget = jumpTarget
        self.timestamp = timestamp
    }
}

public enum CodexMetadataSource: String, Codable, Sendable {
    case rollout
}

public struct SessionMetadataUpdated: Equatable, Codable, Sendable {
    public var sessionID: String
    public var codexMetadata: CodexSessionMetadata
    public var timestamp: Date
    public var source: CodexMetadataSource?

    public init(
        sessionID: String,
        codexMetadata: CodexSessionMetadata,
        timestamp: Date,
        source: CodexMetadataSource? = nil
    ) {
        self.sessionID = sessionID
        self.codexMetadata = codexMetadata
        self.timestamp = timestamp
        self.source = source
    }
}

public struct ClaudeSessionMetadataUpdated: Equatable, Codable, Sendable {
    public var sessionID: String
    public var claudeMetadata: ClaudeSessionMetadata
    public var timestamp: Date

    public init(
        sessionID: String,
        claudeMetadata: ClaudeSessionMetadata,
        timestamp: Date
    ) {
        self.sessionID = sessionID
        self.claudeMetadata = claudeMetadata
        self.timestamp = timestamp
    }
}

public struct GeminiSessionMetadataUpdated: Equatable, Codable, Sendable {
    public var sessionID: String
    public var geminiMetadata: GeminiSessionMetadata
    public var timestamp: Date

    public init(
        sessionID: String,
        geminiMetadata: GeminiSessionMetadata,
        timestamp: Date
    ) {
        self.sessionID = sessionID
        self.geminiMetadata = geminiMetadata
        self.timestamp = timestamp
    }
}

public struct OpenCodeSessionMetadataUpdated: Equatable, Codable, Sendable {
    public var sessionID: String
    public var openCodeMetadata: OpenCodeSessionMetadata
    public var timestamp: Date

    public init(
        sessionID: String,
        openCodeMetadata: OpenCodeSessionMetadata,
        timestamp: Date
    ) {
        self.sessionID = sessionID
        self.openCodeMetadata = openCodeMetadata
        self.timestamp = timestamp
    }
}

public struct CursorSessionMetadataUpdated: Equatable, Codable, Sendable {
    public var sessionID: String
    public var cursorMetadata: CursorSessionMetadata
    public var timestamp: Date

    public init(
        sessionID: String,
        cursorMetadata: CursorSessionMetadata,
        timestamp: Date
    ) {
        self.sessionID = sessionID
        self.cursorMetadata = cursorMetadata
        self.timestamp = timestamp
    }
}

public struct PiSessionMetadataUpdated: Equatable, Codable, Sendable {
    public var sessionID: String
    public var piMetadata: PiSessionMetadata
    public var timestamp: Date

    public init(
        sessionID: String,
        piMetadata: PiSessionMetadata,
        timestamp: Date
    ) {
        self.sessionID = sessionID
        self.piMetadata = piMetadata
        self.timestamp = timestamp
    }
}

public struct HermesSessionMetadataUpdated: Equatable, Codable, Sendable {
    public var sessionID: String
    public var hermesMetadata: HermesSessionMetadata
    public var jumpTarget: JumpTarget?
    public var timestamp: Date

    public init(
        sessionID: String,
        hermesMetadata: HermesSessionMetadata,
        jumpTarget: JumpTarget? = nil,
        timestamp: Date
    ) {
        self.sessionID = sessionID
        self.hermesMetadata = hermesMetadata
        self.jumpTarget = jumpTarget
        self.timestamp = timestamp
    }
}
public struct SessionHeartbeat: Equatable, Codable, Sendable {
    public var sessionID: String
    public var timestamp: Date
    public var recoverySession: SessionStarted?

    public init(
        sessionID: String,
        timestamp: Date,
        recoverySession: SessionStarted? = nil
    ) {
        self.sessionID = sessionID
        self.timestamp = timestamp
        self.recoverySession = recoverySession
    }
}


public struct ActionableStateResolved: Equatable, Codable, Sendable {
    public var sessionID: String
    public var summary: String
    public var timestamp: Date
    public var resolvedRequestID: UUID?
    public var resolvedRequestIssuedAt: Date?

    public init(
        sessionID: String,
        summary: String,
        timestamp: Date,
        resolvedRequestID: UUID? = nil,
        resolvedRequestIssuedAt: Date? = nil
    ) {
        self.sessionID = sessionID
        self.summary = summary
        self.timestamp = timestamp
        self.resolvedRequestID = resolvedRequestID
        self.resolvedRequestIssuedAt = resolvedRequestIssuedAt
    }
}

public enum AgentEvent: Equatable, Codable, Sendable {
    /// Historical catch-up. Current pending requests are delivered unwrapped.
    indirect case replayed(AgentEvent)
    case sessionContextRestored(SessionContextRestored)
    case sessionStarted(SessionStarted)
    case activityUpdated(SessionActivityUpdated)
    case permissionRequested(PermissionRequested)
    case questionAsked(QuestionAsked)
    case sessionCompleted(SessionCompleted)
    case jumpTargetUpdated(JumpTargetUpdated)
    case sessionMetadataUpdated(SessionMetadataUpdated)
    case claudeSessionMetadataUpdated(ClaudeSessionMetadataUpdated)
    case geminiSessionMetadataUpdated(GeminiSessionMetadataUpdated)
    case openCodeSessionMetadataUpdated(OpenCodeSessionMetadataUpdated)
    case cursorSessionMetadataUpdated(CursorSessionMetadataUpdated)
    case piSessionMetadataUpdated(PiSessionMetadataUpdated)
    case hermesSessionMetadataUpdated(HermesSessionMetadataUpdated)
    case sessionHeartbeat(SessionHeartbeat)
    case actionableStateResolved(ActionableStateResolved)

    public var originalEvent: AgentEvent {
        if case let .replayed(event) = self { return event.originalEvent }
        return self
    }

    public var isReplay: Bool {
        if case .replayed = self { return true }
        return false
    }

    private enum CodingKeys: String, CodingKey {
        case replayed
        case type
        case sessionContextRestored
        case sessionStarted
        case activityUpdated
        case permissionRequested
        case questionAsked
        case sessionCompleted
        case jumpTargetUpdated
        case sessionMetadataUpdated
        case claudeSessionMetadataUpdated
        case geminiSessionMetadataUpdated
        case openCodeSessionMetadataUpdated
        case cursorSessionMetadataUpdated
        case piSessionMetadataUpdated
        case hermesSessionMetadataUpdated
        case sessionHeartbeat
        case actionableStateResolved
    }

    private enum EventType: String, Codable {
        case replayed
        case sessionContextRestored
        case sessionStarted
        case activityUpdated
        case permissionRequested
        case questionAsked
        case sessionCompleted
        case jumpTargetUpdated
        case sessionMetadataUpdated
        case claudeSessionMetadataUpdated
        case geminiSessionMetadataUpdated
        case openCodeSessionMetadataUpdated
        case cursorSessionMetadataUpdated
        case piSessionMetadataUpdated
        case hermesSessionMetadataUpdated
        case sessionHeartbeat
        case actionableStateResolved
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(EventType.self, forKey: .type)

        switch type {
        case .replayed:
            self = .replayed(try container.decode(AgentEvent.self, forKey: .replayed))
        case .sessionContextRestored:
            self = .sessionContextRestored(try container.decode(SessionContextRestored.self, forKey: .sessionContextRestored))
        case .sessionStarted:
            self = .sessionStarted(try container.decode(SessionStarted.self, forKey: .sessionStarted))
        case .activityUpdated:
            self = .activityUpdated(try container.decode(SessionActivityUpdated.self, forKey: .activityUpdated))
        case .permissionRequested:
            self = .permissionRequested(try container.decode(PermissionRequested.self, forKey: .permissionRequested))
        case .questionAsked:
            self = .questionAsked(try container.decode(QuestionAsked.self, forKey: .questionAsked))
        case .sessionCompleted:
            self = .sessionCompleted(try container.decode(SessionCompleted.self, forKey: .sessionCompleted))
        case .jumpTargetUpdated:
            self = .jumpTargetUpdated(try container.decode(JumpTargetUpdated.self, forKey: .jumpTargetUpdated))
        case .sessionMetadataUpdated:
            self = .sessionMetadataUpdated(try container.decode(SessionMetadataUpdated.self, forKey: .sessionMetadataUpdated))
        case .claudeSessionMetadataUpdated:
            self = .claudeSessionMetadataUpdated(
                try container.decode(ClaudeSessionMetadataUpdated.self, forKey: .claudeSessionMetadataUpdated)
            )
        case .geminiSessionMetadataUpdated:
            self = .geminiSessionMetadataUpdated(
                try container.decode(GeminiSessionMetadataUpdated.self, forKey: .geminiSessionMetadataUpdated)
            )
        case .openCodeSessionMetadataUpdated:
            self = .openCodeSessionMetadataUpdated(
                try container.decode(OpenCodeSessionMetadataUpdated.self, forKey: .openCodeSessionMetadataUpdated)
            )
        case .cursorSessionMetadataUpdated:
            self = .cursorSessionMetadataUpdated(
                try container.decode(CursorSessionMetadataUpdated.self, forKey: .cursorSessionMetadataUpdated)
            )
        case .piSessionMetadataUpdated:
            self = .piSessionMetadataUpdated(
                try container.decode(PiSessionMetadataUpdated.self, forKey: .piSessionMetadataUpdated)
            )
        case .hermesSessionMetadataUpdated:
            self = .hermesSessionMetadataUpdated(
                try container.decode(HermesSessionMetadataUpdated.self, forKey: .hermesSessionMetadataUpdated)
            )
        case .sessionHeartbeat:
            self = .sessionHeartbeat(
                try container.decode(SessionHeartbeat.self, forKey: .sessionHeartbeat)
            )
        case .actionableStateResolved:
            self = .actionableStateResolved(
                try container.decode(ActionableStateResolved.self, forKey: .actionableStateResolved)
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        switch self {
        case let .replayed(event):
            try container.encode(EventType.replayed, forKey: .type)
            try container.encode(event, forKey: .replayed)
        case let .sessionContextRestored(payload):
            try container.encode(EventType.sessionContextRestored, forKey: .type)
            try container.encode(payload, forKey: .sessionContextRestored)
        case let .sessionStarted(payload):
            try container.encode(EventType.sessionStarted, forKey: .type)
            try container.encode(payload, forKey: .sessionStarted)
        case let .activityUpdated(payload):
            try container.encode(EventType.activityUpdated, forKey: .type)
            try container.encode(payload, forKey: .activityUpdated)
        case let .permissionRequested(payload):
            try container.encode(EventType.permissionRequested, forKey: .type)
            try container.encode(payload, forKey: .permissionRequested)
        case let .questionAsked(payload):
            try container.encode(EventType.questionAsked, forKey: .type)
            try container.encode(payload, forKey: .questionAsked)
        case let .sessionCompleted(payload):
            try container.encode(EventType.sessionCompleted, forKey: .type)
            try container.encode(payload, forKey: .sessionCompleted)
        case let .jumpTargetUpdated(payload):
            try container.encode(EventType.jumpTargetUpdated, forKey: .type)
            try container.encode(payload, forKey: .jumpTargetUpdated)
        case let .sessionMetadataUpdated(payload):
            try container.encode(EventType.sessionMetadataUpdated, forKey: .type)
            try container.encode(payload, forKey: .sessionMetadataUpdated)
        case let .claudeSessionMetadataUpdated(payload):
            try container.encode(EventType.claudeSessionMetadataUpdated, forKey: .type)
            try container.encode(payload, forKey: .claudeSessionMetadataUpdated)
        case let .geminiSessionMetadataUpdated(payload):
            try container.encode(EventType.geminiSessionMetadataUpdated, forKey: .type)
            try container.encode(payload, forKey: .geminiSessionMetadataUpdated)
        case let .openCodeSessionMetadataUpdated(payload):
            try container.encode(EventType.openCodeSessionMetadataUpdated, forKey: .type)
            try container.encode(payload, forKey: .openCodeSessionMetadataUpdated)
        case let .cursorSessionMetadataUpdated(payload):
            try container.encode(EventType.cursorSessionMetadataUpdated, forKey: .type)
            try container.encode(payload, forKey: .cursorSessionMetadataUpdated)
        case let .piSessionMetadataUpdated(payload):
            try container.encode(EventType.piSessionMetadataUpdated, forKey: .type)
            try container.encode(payload, forKey: .piSessionMetadataUpdated)
        case let .hermesSessionMetadataUpdated(payload):
            try container.encode(EventType.hermesSessionMetadataUpdated, forKey: .type)
            try container.encode(payload, forKey: .hermesSessionMetadataUpdated)
        case let .sessionHeartbeat(payload):
            try container.encode(EventType.sessionHeartbeat, forKey: .type)
            try container.encode(payload, forKey: .sessionHeartbeat)
        case let .actionableStateResolved(payload):
            try container.encode(EventType.actionableStateResolved, forKey: .type)
            try container.encode(payload, forKey: .actionableStateResolved)
        }
    }
}

public struct ScheduledAgentEvent: Equatable, Sendable {
    public var delay: TimeInterval
    public var event: AgentEvent

    public init(delay: TimeInterval, event: AgentEvent) {
        self.delay = delay
        self.event = event
    }
}
