import Foundation

public enum AgentTool: String, CaseIterable, Codable, Sendable {
    case claudeCode
    case codex
    case geminiCLI
    case antigravity
    case openCode
    case qoder
    case qwenCode
    case factory
    case codebuddy
    case cursor
    case kimiCLI
    case grokBuild
    case pi
    case ohMyPi
    case zcode
    case hermes

    public var displayName: String {
        switch self {
        case .claudeCode:
            "Claude Code"
        case .codex:
            "Codex"
        case .geminiCLI:
            "Gemini CLI"
        case .antigravity:
            "Antigravity"
        case .openCode:
            "OpenCode"
        case .qoder:
            "Qoder"
        case .qwenCode:
            "Qwen Code"
        case .factory:
            "Factory"
        case .codebuddy:
            "CodeBuddy"
        case .cursor:
            "Cursor"
        case .kimiCLI:
            "Kimi CLI"
        case .grokBuild:
            "Grok"
        case .pi:
            "Pi"
        case .ohMyPi:
            "Oh My Pi"
        case .zcode:
            "ZCode"
        case .hermes:
            "Hermes"
        }
    }

    public var shortName: String {
        switch self {
        case .claudeCode:
            "CLAUDE"
        case .codex:
            "CODEX"
        case .geminiCLI:
            "GEMINI"
        case .antigravity:
            "AGY"
        case .openCode:
            "OPENCODE"
        case .qoder:
            "QODER"
        case .qwenCode:
            "QWEN"
        case .factory:
            "FACTORY"
        case .codebuddy:
            "CODEBUDDY"
        case .cursor:
            "CURSOR"
        case .kimiCLI:
            "KIMI"
        case .grokBuild:
            "GROK"
        case .pi:
            "PI"
        case .ohMyPi:
            "OMP"
        case .zcode:
            "ZCODE"
        case .hermes:
            "HERMES"
        }
    }

    public var isClaudeCodeFork: Bool {
        switch self {
        case .claudeCode, .qoder, .qwenCode, .factory, .codebuddy, .kimiCLI:
            true
        default:
            false
        }
    }

    /// Per-tool brand color used by the closed island right-slot "agents"
    /// variant (and reused by v7 session rows / notifications later).
    /// Palette is hard-coded from the v6 Claude Design handoff so every
    /// surface that tags an agent by color agrees.
    public var brandColorHex: String {
        switch self {
        case .claudeCode: "#d97742"
        case .codex:      "#4aa3df"
        case .cursor:     "#7a5cff"
        case .geminiCLI:  "#42e86b"
        case .antigravity: "#e879f9"
        case .openCode:   "#ffb547"
        case .qoder:      "#ff6b9f"
        case .qwenCode:   "#c084fc"
        case .factory:    "#6e9fff"
        case .codebuddy:  "#fca5a5"
        case .kimiCLI:    "#fde047"
        case .grokBuild:  "#22d3ee"
        case .pi:         "#a3e635"
        case .ohMyPi:     "#f472b6"
        case .zcode:      "#2dd4bf"
        case .hermes:     "#38bdf8"
        }
    }
}

public enum SessionOrigin: String, Codable, Sendable {
    case live
    case demo
}

public enum SessionAttachmentState: String, Codable, Sendable {
    case attached
    case stale
    case detached

    public var isLive: Bool {
        self == .attached
    }
}

public enum SessionPhase: String, Codable, Sendable, CaseIterable {
    case running
    case waitingForApproval
    case waitingForAnswer
    case completed

    public var displayName: String {
        switch self {
        case .running:
            "Running"
        case .waitingForApproval:
            "Needs approval"
        case .waitingForAnswer:
            "Needs answer"
        case .completed:
            "Completed"
        }
    }

    public var requiresAttention: Bool {
        switch self {
        case .waitingForApproval, .waitingForAnswer:
            true
        case .running, .completed:
            false
        }
    }
}

public struct JumpTarget: Equatable, Codable, Sendable {
    public var terminalApp: String
    public var workspaceName: String
    public var paneTitle: String
    public var workingDirectory: String?
    public var terminalSessionID: String?
    public var terminalTTY: String?
    public var tmuxTarget: String?
    public var tmuxSocketPath: String?
    public var warpPaneUUID: String?
    /// Codex.app thread/conversation ID.  When set and `terminalApp` is
    /// `"Codex.app"`, the jump uses the `codex://threads/<id>` URL scheme
    /// to open the conversation directly rather than just activating the app.
    public var codexThreadID: String?

    public init(
        terminalApp: String,
        workspaceName: String,
        paneTitle: String,
        workingDirectory: String? = nil,
        terminalSessionID: String? = nil,
        terminalTTY: String? = nil,
        tmuxTarget: String? = nil,
        tmuxSocketPath: String? = nil,
        warpPaneUUID: String? = nil,
        codexThreadID: String? = nil
    ) {
        self.terminalApp = terminalApp
        self.workspaceName = workspaceName
        self.paneTitle = paneTitle
        self.workingDirectory = workingDirectory
        self.terminalSessionID = terminalSessionID
        self.terminalTTY = terminalTTY
        self.tmuxTarget = tmuxTarget
        self.tmuxSocketPath = tmuxSocketPath
        self.warpPaneUUID = warpPaneUUID
        self.codexThreadID = codexThreadID
    }
}

public struct PermissionRequest: Equatable, Identifiable, Codable, Sendable {
    public var id: UUID
    public var title: String
    public var summary: String
    public var affectedPath: String
    public var primaryActionTitle: String
    public var secondaryActionTitle: String
    public var toolName: String?
    public var toolUseID: String?
    public var suggestedUpdates: [ClaudePermissionUpdate]
    public var requiresTerminalApproval: Bool
    /// A waiting-status hint has no authoritative hook request identity.
    public var isStatusPlaceholder: Bool?

    public init(
        id: UUID = UUID(),
        title: String,
        summary: String,
        affectedPath: String,
        primaryActionTitle: String = "Allow",
        secondaryActionTitle: String = "Deny",
        toolName: String? = nil,
        toolUseID: String? = nil,
        suggestedUpdates: [ClaudePermissionUpdate] = [],
        requiresTerminalApproval: Bool = false,
        isStatusPlaceholder: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.affectedPath = affectedPath
        self.primaryActionTitle = primaryActionTitle
        self.secondaryActionTitle = secondaryActionTitle
        self.toolName = toolName
        self.toolUseID = toolUseID
        self.suggestedUpdates = suggestedUpdates
        self.requiresTerminalApproval = requiresTerminalApproval
        self.isStatusPlaceholder = isStatusPlaceholder
    }
}

/// A single selectable option within a structured question prompt.
public struct QuestionOption: Equatable, Identifiable, Codable, Sendable {
    public var id: UUID
    public var label: String
    public var description: String
    /// When true, the submitted answer is the user's typed text, not the label.
    public var allowsFreeform: Bool

    public init(
        id: UUID = UUID(),
        label: String,
        description: String = "",
        allowsFreeform: Bool = false
    ) {
        self.id = id
        self.label = label
        self.description = description
        self.allowsFreeform = allowsFreeform
    }
}

public struct QuestionPromptItem: Equatable, Codable, Sendable {
    public var question: String
    public var header: String
    public var options: [QuestionOption]
    public var multiSelect: Bool

    public init(
        question: String,
        header: String,
        options: [QuestionOption],
        multiSelect: Bool = false
    ) {
        self.question = question
        self.header = header
        self.options = options
        self.multiSelect = multiSelect
    }
}

public struct QuestionPrompt: Equatable, Identifiable, Codable, Sendable {
    public var id: UUID
    public var title: String
    public var options: [String]
    public var questions: [QuestionPromptItem]
    public var isStatusPlaceholder: Bool?

    public init(
        id: UUID = UUID(),
        title: String,
        options: [String],
        questions: [QuestionPromptItem] = [],
        isStatusPlaceholder: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.options = options
        self.questions = questions
        self.isStatusPlaceholder = isStatusPlaceholder
    }

    public init(
        id: UUID = UUID(),
        title: String,
        questions: [QuestionPromptItem]
    ) {
        self.id = id
        self.title = title
        self.questions = questions
        self.options = questions.first?.options.map(\.label) ?? []
    }
}

public struct QuestionAnswerAnnotation: Equatable, Codable, Sendable {
    public var preview: String?
    public var notes: String?

    public init(preview: String? = nil, notes: String? = nil) {
        self.preview = preview
        self.notes = notes
    }
}

public struct QuestionPromptResponse: Equatable, Codable, Sendable {
    public var rawAnswer: String?
    public var answers: [String: String]
    public var annotations: [String: QuestionAnswerAnnotation]

    public init(
        rawAnswer: String? = nil,
        answers: [String: String] = [:],
        annotations: [String: QuestionAnswerAnnotation] = [:]
    ) {
        self.rawAnswer = rawAnswer
        self.answers = answers
        self.annotations = annotations
    }

    public init(answer: String) {
        self.init(rawAnswer: answer)
    }

    public var displaySummary: String {
        if let rawAnswer, !rawAnswer.isEmpty {
            return rawAnswer
        }

        let renderedAnswers = answers
            .keys
            .sorted()
            .compactMap { key -> String? in
                guard let value = answers[key], !value.isEmpty else {
                    return nil
                }

                return "\(key): \(value)"
            }

        return renderedAnswers.joined(separator: " · ")
    }
}

/// User-facing approval action shown in the island notification card.
public enum ApprovalAction: Sendable {
    case deny
    case allowOnce
    case allowWithUpdates([ClaudePermissionUpdate])
}

public enum PermissionResolution: Equatable, Codable, Sendable {
    case allowOnce(updatedInput: ClaudeHookJSONValue? = nil, updatedPermissions: [ClaudePermissionUpdate] = [])
    case deny(message: String? = nil, interrupt: Bool = false)

    public var isApproved: Bool {
        switch self {
        case .allowOnce:
            true
        case .deny:
            false
        }
    }
}

/// Registry records use ISO display dates. Keep lifecycle ordering independent
/// of that format, including the difference between missing and known clocks.
public struct SessionCompletionEvidence: Equatable, Codable, Sendable {
    /// Epoch seconds preserve precision in registries using ISO display dates.
    public var activity: TimeInterval?
    public var codexTurnID: String?
    /// A completion may identify a turn without proving that a new turn began.
    /// Keep that distinction when the previous Watch delivery had no turn ID.
    public var codexTurnStartedAt: TimeInterval?
    /// Completion evidence must survive later anonymous status observations.
    public var codexTurnCompletedAt: TimeInterval?
    /// Activity explicitly attributed to codexTurnID. Unidentified requests
    /// advance activity without being assigned to the previous completed turn.
    public var codexTurnActivityAt: TimeInterval?
    /// Attachment identified this turn while presentation still belongs to a
    /// prior turn. Cleared when this turn's lifecycle is actually observed.
    public var codexTurnIdentityOnly: Bool?

    public init(activity: Date?, codexTurnID: String? = nil, codexTurnStartedAt: Date? = nil, codexTurnCompletedAt: Date? = nil) {
        self.activity = activity?.timeIntervalSince1970
        self.codexTurnID = codexTurnID
        self.codexTurnStartedAt = codexTurnStartedAt?.timeIntervalSince1970
        self.codexTurnCompletedAt = codexTurnCompletedAt?.timeIntervalSince1970
        self.codexTurnActivityAt = codexTurnID == nil ? nil : self.activity
    }

    /// Partial snapshots of the same identified turn must not erase observed
    /// boundaries or move production clocks backwards. Different turns replace.
    /// Unidentified snapshots retain their latest explicit boundary without
    /// assigning it to a subsequently identified turn.
    public func preservingKnownEvidence(from previous: SessionCompletionEvidence?) -> Self {
        guard let previous else { return self }
        if codexTurnID == nil, previous.codexTurnID == nil {
            var merged = self
            // Preserve the latest explicit unidentified boundary without
            // assigning it to any subsequently identified turn.
            merged.codexTurnStartedAt = [codexTurnStartedAt, previous.codexTurnStartedAt].compactMap { $0 }.max()
            return merged
        }
        guard let codexTurnID, codexTurnID == previous.codexTurnID else { return self }
        var merged = self
        merged.activity = [activity, previous.activity].compactMap { $0 }.max()
        merged.codexTurnStartedAt = [codexTurnStartedAt, previous.codexTurnStartedAt].compactMap { $0 }.min()
        merged.codexTurnCompletedAt = [codexTurnCompletedAt, previous.codexTurnCompletedAt].compactMap { $0 }.max()
        merged.codexTurnActivityAt = [codexTurnActivityAt, previous.codexTurnActivityAt].compactMap { $0 }.max()
        merged.codexTurnIdentityOnly = codexTurnIdentityOnly ?? previous.codexTurnIdentityOnly
        if merged.codexTurnIdentityOnly != nil,
           codexTurnIdentityOnly == false || previous.codexTurnIdentityOnly == false
            || merged.codexTurnStartedAt != nil || merged.codexTurnCompletedAt != nil {
            merged.codexTurnIdentityOnly = false
        }
        return merged
    }

    private enum CodingKeys: String, CodingKey {
        case activity, codexTurnID, codexTurnStartedAt, codexTurnCompletedAt, codexTurnActivityAt, codexTurnIdentityOnly
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        activity = try values.decodeIfPresent(TimeInterval.self, forKey: .activity)
        codexTurnID = try values.decodeIfPresent(String.self, forKey: .codexTurnID)
        codexTurnStartedAt = try values.decodeIfPresent(TimeInterval.self, forKey: .codexTurnStartedAt)
        codexTurnCompletedAt = try values.decodeIfPresent(TimeInterval.self, forKey: .codexTurnCompletedAt)
        codexTurnIdentityOnly = try values.decodeIfPresent(Bool.self, forKey: .codexTurnIdentityOnly)
        // Old snapshots do not distinguish attributed and unidentified activity.
        // Retain their conservative freshness bound until new evidence arrives.
        codexTurnActivityAt = values.contains(.codexTurnActivityAt)
            ? try values.decodeIfPresent(TimeInterval.self, forKey: .codexTurnActivityAt)
            : (codexTurnID == nil ? nil : activity)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(activity, forKey: .activity)
        try values.encodeIfPresent(codexTurnID, forKey: .codexTurnID)
        try values.encodeIfPresent(codexTurnStartedAt, forKey: .codexTurnStartedAt)
        try values.encodeIfPresent(codexTurnCompletedAt, forKey: .codexTurnCompletedAt)
        try values.encodeIfPresent(codexTurnIdentityOnly, forKey: .codexTurnIdentityOnly)
        // Explicit null distinguishes known absence from the legacy fallback.
        try values.encode(codexTurnActivityAt, forKey: .codexTurnActivityAt)
    }
}

public struct SessionLifecycleClock: Equatable, Codable, Sendable {
    public var activity: TimeInterval?
    public var completion: TimeInterval?
    public var completionEvidence: SessionCompletionEvidence?

    public init(session: AgentSession) {
        activity = session.lastActivityAt?.timeIntervalSince1970
        completion = session.lastCompletionAt?.timeIntervalSince1970
        completionEvidence = session.completionEvidence
    }

    public func restore(into session: inout AgentSession) {
        session.lastActivityAt = activity.map { Date(timeIntervalSince1970: $0) }
        session.lastCompletionAt = completion.map { Date(timeIntervalSince1970: $0) }
        session.completionEvidence = completionEvidence
    }
}

public struct AgentSession: Equatable, Identifiable, Codable, Sendable {
    public var id: String
    public var title: String
    public var tool: AgentTool
    public var origin: SessionOrigin?
    public var attachmentState: SessionAttachmentState
    public var phase: SessionPhase
    public var summary: String
    public var updatedAt: Date
    /// Lifecycle clocks are separate from display metadata and liveness updates.
    public var lastActivityAt: Date?
    public var lastCompletionAt: Date?
    /// Present once receipt-timed status has been observed. A nil activity in
    /// this evidence means the current turn has no known production-time anchor.
    public var completionEvidence: SessionCompletionEvidence?
    /// The current action's issue time does not move when context is restored.
    public var actionableRequestAt: Date?
    /// First time this session appeared in local state. Written once and
    /// persisted so the closed-island's right-slot grid can keep a stable
    /// display order regardless of how the panel list is sorted.
    public var firstSeenAt: Date
    public var permissionRequest: PermissionRequest?
    public var questionPrompt: QuestionPrompt?
    public var jumpTarget: JumpTarget?
    public var codexMetadata: CodexSessionMetadata?
    public var codexMetadataUpdatedAt: Date?
    public var claudeMetadata: ClaudeSessionMetadata?
    public var geminiMetadata: GeminiSessionMetadata?
    public var openCodeMetadata: OpenCodeSessionMetadata?
    public var cursorMetadata: CursorSessionMetadata?
    public var piMetadata: PiSessionMetadata?
    public var hermesMetadata: HermesSessionMetadata?
    public var antigravityMetadata: AntigravitySessionMetadata?

    /// Whether this session originates from a remote (SSH) connection.
    public var isRemote: Bool = false

    /// Whether this session's lifecycle is driven by hook events rather than
    /// process polling. When `true`, visibility is determined by hook signals
    /// (`SessionStart` / `SessionEnd`) instead of `ps`/`lsof` process discovery.
    public var isHookManaged: Bool = false

    /// Whether this Codex session originates from the Codex desktop app
    /// rather than the Codex CLI.  When `true`, liveness is determined by
    /// whether Codex.app is running (`NSRunningApplication`), not by
    /// matching individual CLI subprocess PIDs.
    public var isCodexAppSession: Bool = false

    /// Whether the agent session has ended (received `SessionEnd` hook).
    /// Only meaningful for hook-managed sessions.
    public var isSessionEnded: Bool = false

    /// Whether the agent process is currently alive according to process discovery.
    /// Used for non-hook-managed sessions (e.g. Codex, synthetic Claude sessions).
    public var isProcessAlive: Bool = false

    /// Number of consecutive reconciliation polls where the process was not found.
    /// Reset to 0 when the process is found. When >= 2 (~6 seconds), the session
    /// is considered gone. This prevents flicker from momentary `ps` gaps.
    public var processNotSeenCount: Int = 0

    /// Last liveness signal received from a session-scoped extension heartbeat.
    /// Runtime-only: persistence caches presentation data, not liveness facts.
    public var lastHeartbeatAt: Date?

    /// Startup-only grace anchor for a restored Pi/OMP session that is waiting
    /// for its extension to resume heartbeat delivery.
    /// Runtime-only: never persisted, and cleared on the first real liveness signal.
    public var heartbeatReconnectStartedAt: Date?

    public init(
        id: String,
        title: String,
        tool: AgentTool,
        origin: SessionOrigin? = nil,
        attachmentState: SessionAttachmentState = .stale,
        phase: SessionPhase,
        summary: String,
        updatedAt: Date,
        firstSeenAt: Date? = nil,
        permissionRequest: PermissionRequest? = nil,
        questionPrompt: QuestionPrompt? = nil,
        jumpTarget: JumpTarget? = nil,
        codexMetadata: CodexSessionMetadata? = nil,
        claudeMetadata: ClaudeSessionMetadata? = nil,
        geminiMetadata: GeminiSessionMetadata? = nil,
        openCodeMetadata: OpenCodeSessionMetadata? = nil,
        cursorMetadata: CursorSessionMetadata? = nil,
        piMetadata: PiSessionMetadata? = nil,
        hermesMetadata: HermesSessionMetadata? = nil,
        antigravityMetadata: AntigravitySessionMetadata? = nil
    ) {
        self.id = id
        self.title = title
        self.tool = tool
        self.origin = origin
        self.attachmentState = attachmentState
        self.phase = phase
        self.summary = summary
        self.updatedAt = updatedAt
        self.lastActivityAt = phase == .completed ? nil : updatedAt
        self.lastCompletionAt = phase == .completed ? updatedAt : nil
        self.firstSeenAt = firstSeenAt ?? updatedAt
        self.permissionRequest = permissionRequest
        self.questionPrompt = questionPrompt
        self.actionableRequestAt = permissionRequest != nil || questionPrompt != nil ? updatedAt : nil
        self.jumpTarget = jumpTarget
        self.codexMetadata = codexMetadata
        self.codexMetadataUpdatedAt = codexMetadata == nil ? nil : updatedAt
        self.claudeMetadata = claudeMetadata
        self.geminiMetadata = geminiMetadata
        self.openCodeMetadata = openCodeMetadata
        self.cursorMetadata = cursorMetadata
        self.piMetadata = piMetadata
        self.hermesMetadata = hermesMetadata
        self.antigravityMetadata = antigravityMetadata
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case tool
        case origin
        case attachmentState
        case phase
        case summary
        case updatedAt
        case lastActivityAt
        case lastCompletionAt
        case completionEvidence
        case actionableRequestAt
        case firstSeenAt
        case permissionRequest
        case questionPrompt
        case jumpTarget
        case codexMetadata
        case codexMetadataUpdatedAt
        case claudeMetadata
        case geminiMetadata
        case openCodeMetadata
        case cursorMetadata
        case piMetadata
        case hermesMetadata
        case antigravityMetadata
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        tool = try container.decode(AgentTool.self, forKey: .tool)
        origin = try container.decodeIfPresent(SessionOrigin.self, forKey: .origin)
        attachmentState = try container.decodeIfPresent(SessionAttachmentState.self, forKey: .attachmentState) ?? .stale
        phase = try container.decode(SessionPhase.self, forKey: .phase)
        summary = try container.decode(String.self, forKey: .summary)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        lastActivityAt = container.contains(.lastActivityAt)
            ? try container.decodeIfPresent(TimeInterval.self, forKey: .lastActivityAt).map { Date(timeIntervalSince1970: $0) }
            : (phase == .completed ? nil : updatedAt)
        lastCompletionAt = container.contains(.lastCompletionAt)
            ? try container.decodeIfPresent(TimeInterval.self, forKey: .lastCompletionAt).map { Date(timeIntervalSince1970: $0) }
            : (phase == .completed ? updatedAt : nil)
        completionEvidence = try container.decodeIfPresent(SessionCompletionEvidence.self, forKey: .completionEvidence)
        firstSeenAt = try container.decodeIfPresent(Date.self, forKey: .firstSeenAt) ?? updatedAt
        permissionRequest = try container.decodeIfPresent(PermissionRequest.self, forKey: .permissionRequest)
        questionPrompt = try container.decodeIfPresent(QuestionPrompt.self, forKey: .questionPrompt)
        actionableRequestAt = try container.decodeIfPresent(TimeInterval.self, forKey: .actionableRequestAt)
            .map { Date(timeIntervalSince1970: $0) }
            ?? (permissionRequest != nil || questionPrompt != nil ? updatedAt : nil)
        jumpTarget = try container.decodeIfPresent(JumpTarget.self, forKey: .jumpTarget)
        codexMetadata = try container.decodeIfPresent(CodexSessionMetadata.self, forKey: .codexMetadata)
        codexMetadataUpdatedAt = try container.decodeIfPresent(TimeInterval.self, forKey: .codexMetadataUpdatedAt)
            .map { Date(timeIntervalSince1970: $0) }
        claudeMetadata = try container.decodeIfPresent(ClaudeSessionMetadata.self, forKey: .claudeMetadata)
        geminiMetadata = try container.decodeIfPresent(GeminiSessionMetadata.self, forKey: .geminiMetadata)
        openCodeMetadata = try container.decodeIfPresent(OpenCodeSessionMetadata.self, forKey: .openCodeMetadata)
        cursorMetadata = try container.decodeIfPresent(CursorSessionMetadata.self, forKey: .cursorMetadata)
        piMetadata = try container.decodeIfPresent(PiSessionMetadata.self, forKey: .piMetadata)
        hermesMetadata = try container.decodeIfPresent(HermesSessionMetadata.self, forKey: .hermesMetadata)
        antigravityMetadata = try container.decodeIfPresent(AntigravitySessionMetadata.self, forKey: .antigravityMetadata)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(tool, forKey: .tool)
        try container.encodeIfPresent(origin, forKey: .origin)
        try container.encode(attachmentState, forKey: .attachmentState)
        try container.encode(phase, forKey: .phase)
        try container.encode(summary, forKey: .summary)
        try container.encode(updatedAt, forKey: .updatedAt)
        // Registry encoders use second-resolution ISO 8601 for display dates.
        // Preserve subsecond ordering for lifecycle clocks in every transport.
        // Explicit null preserves a known absent clock. Missing keys alone use
        // the legacy display-date fallback when decoding older snapshots.
        try container.encode(lastActivityAt?.timeIntervalSince1970, forKey: .lastActivityAt)
        try container.encode(lastCompletionAt?.timeIntervalSince1970, forKey: .lastCompletionAt)
        try container.encodeIfPresent(completionEvidence, forKey: .completionEvidence)
        try container.encodeIfPresent(actionableRequestAt?.timeIntervalSince1970, forKey: .actionableRequestAt)
        try container.encode(firstSeenAt, forKey: .firstSeenAt)
        try container.encodeIfPresent(permissionRequest, forKey: .permissionRequest)
        try container.encodeIfPresent(questionPrompt, forKey: .questionPrompt)
        try container.encodeIfPresent(jumpTarget, forKey: .jumpTarget)
        try container.encodeIfPresent(codexMetadata, forKey: .codexMetadata)
        try container.encodeIfPresent(codexMetadataUpdatedAt?.timeIntervalSince1970, forKey: .codexMetadataUpdatedAt)
        try container.encodeIfPresent(claudeMetadata, forKey: .claudeMetadata)
        try container.encodeIfPresent(geminiMetadata, forKey: .geminiMetadata)
        try container.encodeIfPresent(openCodeMetadata, forKey: .openCodeMetadata)
        try container.encodeIfPresent(cursorMetadata, forKey: .cursorMetadata)
        try container.encodeIfPresent(piMetadata, forKey: .piMetadata)
        try container.encodeIfPresent(hermesMetadata, forKey: .hermesMetadata)
        try container.encodeIfPresent(antigravityMetadata, forKey: .antigravityMetadata)
    }
}

public extension AgentSession {
    var actionableRequestID: UUID? {
        permissionRequest?.id ?? questionPrompt?.id
    }

    var actionableRequestIsStatusPlaceholder: Bool {
        permissionRequest?.isStatusPlaceholder == true || questionPrompt?.isStatusPlaceholder == true
    }

    var isDemoSession: Bool {
        origin == .demo
    }

    var isTrackedLiveSession: Bool {
        !isDemoSession
    }

    var isTrackedLiveCodexSession: Bool {
        tool == .codex && !isDemoSession
    }

    mutating func markAntigravityDisconnected() {
        isProcessAlive = false
        attachmentState = .detached
        if phase != .completed {
            phase = .completed
            lastCompletionAt = max(lastCompletionAt ?? .distantPast, lastActivityAt ?? updatedAt)
            summary = AntigravityRuntime.disconnectedSummary
            permissionRequest = nil
            questionPrompt = nil
            actionableRequestAt = nil
            antigravityMetadata?.currentTool = nil
            antigravityMetadata?.currentToolInputPreview = nil
        }
    }

    var isAttachedToTerminal: Bool {
        attachmentState.isLive
    }

    /// Visibility rule for the island UI.
    /// Hook-managed sessions (Claude Code via hooks) rely on hook lifecycle
    /// signals; non-hook sessions use process polling.
    var isVisibleInIsland: Bool {
        if isDemoSession { return true }
        if phase.requiresAttention { return true }
        // Codex.app sessions stay visible while the desktop app is running,
        // except when the thread was archived/ended or the row has gone stale.
        // Checked before isHookManaged because a Codex.app session may also
        // be hook-managed (when both hook and rediscovery converge on it).
        if isCodexAppSession {
            if isSessionEnded {
                return false
            }
            return isProcessAlive
        }
        if tool == .antigravity && isHookManaged {
            return !isSessionEnded
                && (phase != .completed || updatedAt >= Date.now.addingTimeInterval(-AntigravityRuntime.sessionRetention))
        }
        if isHookManaged { return !isSessionEnded }
        if isProcessAlive { return true }
        return false
    }

    var currentToolName: String? {
        codexMetadata?.currentTool ?? claudeMetadata?.currentTool ?? openCodeMetadata?.currentTool ?? cursorMetadata?.currentTool ?? piMetadata?.currentTool ?? antigravityMetadata?.currentTool
    }

    var lastAssistantMessageText: String? {
        if let message = codexMetadata?.lastAssistantMessage ?? claudeMetadata?.lastAssistantMessage ?? geminiMetadata?.lastAssistantMessage {
            return message
        }
        return openCodeMetadata?.lastAssistantMessage ?? cursorMetadata?.lastAssistantMessage ?? piMetadata?.lastAssistantMessage ?? hermesMetadata?.lastAssistantMessage ?? antigravityMetadata?.lastAssistantMessage
    }

    var completionAssistantMessageText: String? {
        if let gemini = geminiMetadata {
            if let body = gemini.lastAssistantMessageBody?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !body.isEmpty {
                if let extractedBody = Self.extractGeminiCompletionBody(from: body) {
                    return extractedBody
                }
            }
            return gemini.lastAssistantMessage
        }
        if let body = antigravityMetadata?.lastAssistantMessageBody?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !body.isEmpty {
            return body
        }
        return lastAssistantMessageText
    }

    var trackingTranscriptPath: String? {
        codexMetadata?.transcriptPath ?? claudeMetadata?.transcriptPath ?? geminiMetadata?.transcriptPath ?? piMetadata?.transcriptPath ?? antigravityMetadata?.transcriptPath
    }

    var latestUserPromptText: String? {
        if let prompt = codexMetadata?.lastUserPrompt ?? claudeMetadata?.lastUserPrompt ?? geminiMetadata?.lastUserPrompt {
            return prompt
        }
        return openCodeMetadata?.lastUserPrompt ?? cursorMetadata?.lastUserPrompt ?? piMetadata?.lastUserPrompt ?? hermesMetadata?.lastUserPrompt ?? antigravityMetadata?.lastUserPrompt
    }

    var initialUserPromptText: String? {
        if let prompt = codexMetadata?.initialUserPrompt ?? claudeMetadata?.initialUserPrompt ?? geminiMetadata?.initialUserPrompt {
            return prompt
        }
        return openCodeMetadata?.initialUserPrompt ?? cursorMetadata?.initialUserPrompt ?? piMetadata?.initialUserPrompt ?? hermesMetadata?.initialUserPrompt ?? antigravityMetadata?.initialUserPrompt
    }

    var currentCommandPreviewText: String? {
        codexMetadata?.currentCommandPreview ?? claudeMetadata?.currentToolInputPreview ?? openCodeMetadata?.currentToolInputPreview ?? cursorMetadata?.currentToolInputPreview ?? piMetadata?.currentToolInputPreview ?? antigravityMetadata?.currentToolInputPreview
    }
}

private extension AgentSession {
    static func extractGeminiCompletionBody(from body: String) -> String? {
        let normalizedBody = normalizeGeminiBlankLines(in: body)
            .replacingOccurrences(of: "\n{3,}", with: "\n\n\n", options: .regularExpression)

        let segments = normalizedBody
            .components(separatedBy: "\n\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard let lastSegment = segments.last else {
            return nil
        }

        // Gemini hook payloads sometimes append a duplicate copy of the final
        // answer, often with only whitespace differences. Deduplicate against a
        // whitespace-compacted view of the text, but preserve the original
        // formatting in the string we return to the UI.
        let deduplicatedSegment = removeRepeatedTrailingGeminiContent(from: lastSegment)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return deduplicatedSegment.isEmpty ? nil : deduplicatedSegment
    }

    static func normalizeGeminiBlankLines(in text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { line in
                line.trimmingCharacters(in: .whitespaces).isEmpty ? "" : line
            }
            .joined(separator: "\n")
    }

    static func removeRepeatedTrailingGeminiContent(from text: String) -> String {
        let compacted = compactedGeminiText(text)
        let minimumRepeatedTailLength = 30

        guard compacted.characters.count >= minimumRepeatedTailLength * 2 else {
            return text
        }

        let maximumTailLength = compacted.characters.count / 2
        guard maximumTailLength >= minimumRepeatedTailLength else {
            return text
        }

        guard let repeatedTailStart = longestRepeatedGeminiTailStart(
            in: compacted.characters,
            minimumLength: minimumRepeatedTailLength
        ) else {
            return text
        }

        let originalTailStart = compacted.originalIndices[repeatedTailStart]
        let adjustedTailStart = adjustedGeminiDuplicateBoundary(in: text, from: originalTailStart)
        return String(text[..<adjustedTailStart]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func compactedGeminiText(_ text: String) -> (characters: [Character], originalIndices: [String.Index]) {
        var characters: [Character] = []
        var originalIndices: [String.Index] = []

        for index in text.indices {
            let character = text[index]
            if character.isWhitespace {
                continue
            }
            characters.append(character)
            originalIndices.append(index)
        }

        return (characters, originalIndices)
    }

    static func longestRepeatedGeminiTailStart(
        in characters: [Character],
        minimumLength: Int
    ) -> Int? {
        let count = characters.count
        guard count >= minimumLength * 2 else {
            return nil
        }

        for length in stride(from: count / 2, through: minimumLength, by: -1) {
            let tailStart = count - length
            let tail = Array(characters[tailStart...])

            if tailStart < length {
                continue
            }

            for candidateStart in 0...(tailStart - length) {
                let candidateEnd = candidateStart + length
                if Array(characters[candidateStart..<candidateEnd]) == tail {
                    return tailStart
                }
            }
        }

        return nil
    }

    static func adjustedGeminiDuplicateBoundary(in text: String, from index: String.Index) -> String.Index {
        var boundary = index

        while boundary > text.startIndex {
            let previous = text.index(before: boundary)
            if text[previous].isWhitespace {
                boundary = previous
                continue
            }
            break
        }

        var searchIndex = boundary
        while searchIndex > text.startIndex {
            let candidate = text.index(before: searchIndex)
            if text[candidate] != "\n" {
                searchIndex = candidate
                continue
            }

            var newlineCount = 1
            var probe = candidate
            while probe > text.startIndex {
                let previous = text.index(before: probe)
                if text[previous] == "\n" {
                    newlineCount += 1
                    probe = previous
                    continue
                }
                if text[previous].isWhitespace {
                    probe = previous
                    continue
                }
                break
            }

            if newlineCount >= 2 {
                let fragment = text[searchIndex..<index]
                let compactedFragmentCount = fragment.reduce(into: 0) { count, character in
                    if !character.isWhitespace {
                        count += 1
                    }
                }

                if compactedFragmentCount <= 12 {
                    return searchIndex
                }
                return boundary
            }

            searchIndex = candidate
        }

        return boundary
    }
}
