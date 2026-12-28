import Foundation

public struct SessionState: Equatable, Sendable {
    public private(set) var sessionsByID: [String: AgentSession]

    public init(sessions: [AgentSession] = []) {
        self.sessionsByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
    }

    public var sessions: [AgentSession] {
        sessionsByID.values.sorted { lhs, rhs in
            if lhs.updatedAt == rhs.updatedAt {
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }

            return lhs.updatedAt > rhs.updatedAt
        }
    }

    public var activeActionableSession: AgentSession? {
        sessions.first(where: { $0.phase.requiresAttention })
    }

    public var runningCount: Int {
        sessionsByID.values.filter { $0.phase == .running }.count
    }

    public var attentionCount: Int {
        sessionsByID.values.filter { $0.phase.requiresAttention }.count
    }

    public var liveSessionCount: Int {
        sessionsByID.values.filter(\.isVisibleInIsland).count
    }

    public var liveAttentionCount: Int {
        sessionsByID.values.filter { $0.isVisibleInIsland && $0.phase.requiresAttention }.count
    }

    public var liveRunningCount: Int {
        sessionsByID.values.filter { $0.isVisibleInIsland && $0.phase == .running }.count
    }

    public var completedCount: Int {
        sessionsByID.values.filter { $0.phase == .completed }.count
    }

    public func session(id: String?) -> AgentSession? {
        guard let id else {
            return nil
        }

        return sessionsByID[id]
    }

    /// A current-turn read establishes identity without advancing lifecycle or
    /// production clocks. Any intervening evidence change wins over that read.
    @discardableResult
    public mutating func identifyCodexTurn(sessionID: String, turnID: String, replacing expectedSession: AgentSession?) -> Bool {
        guard var session = sessionsByID[sessionID], session.tool == .codex,
              let expectedSession, expectedSession.id == sessionID,
              session.completionEvidence == expectedSession.completionEvidence,
              session.lastActivityAt == expectedSession.lastActivityAt,
              session.lastCompletionAt == expectedSession.lastCompletionAt,
              session.actionableRequestID == expectedSession.actionableRequestID,
              session.phase == expectedSession.phase,
              expectedSession.completionEvidence?.codexTurnID != turnID else { return false }
        let previous = session.completionEvidence
        let attributedAt = [previous?.codexTurnActivityAt, previous?.codexTurnStartedAt, previous?.codexTurnCompletedAt]
            .compactMap { $0 }.max() ?? -.infinity
        let activity = previous == nil ? session.lastActivityAt?.timeIntervalSince1970 : previous?.activity
        let unassignedActivity = activity.flatMap { $0 > attributedAt ? Date(timeIntervalSince1970: $0) : nil }
        var evidence = SessionCompletionEvidence(activity: unassignedActivity, codexTurnID: turnID)
        evidence.codexTurnActivityAt = nil
        evidence.codexTurnIdentityOnly = true
        session.completionEvidence = evidence
        upsert(session)
        return true
    }

    /// Historical context uses lifecycle freshness. Live context follows delivery
    /// order: producer timestamps cannot be compared with another source's
    /// lifecycle receipt time (for example Codex app-server status).
    public func accepts(_ event: AgentEvent) -> Bool {
        let id: String
        let timestamp: Date
        let resolvedRequestID: UUID?
        var resolvedRequestIssuedAt: Date?
        var completedCodexTurnID: String?
        var activityCodexTurnID: String?
        var startsCodexTurn = false
        var isHistoricalRequest = false
        switch event.originalEvent {
        case let .sessionStarted(p): (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, nil)
        case let .activityUpdated(p):
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, p.resolvedRequestID)
            resolvedRequestIssuedAt = p.resolvedRequestIssuedAt
            if p.phase == .completed { completedCodexTurnID = p.codexTurnID }
            else {
                activityCodexTurnID = p.codexTurnID
                startsCodexTurn = p.startsNewTurn == true || p.isStatusObservation == true
            }
        case let .sessionCompleted(p):
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, p.resolvedRequestID)
            resolvedRequestIssuedAt = p.resolvedRequestIssuedAt
            completedCodexTurnID = p.codexTurnID
        case let .actionableStateResolved(p):
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, p.resolvedRequestID)
            resolvedRequestIssuedAt = p.resolvedRequestIssuedAt
        case let .permissionRequested(p):
            guard event.isReplay else { return true }
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, nil)
            isHistoricalRequest = true
        case let .questionAsked(p):
            guard event.isReplay else { return true }
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, nil)
            isHistoricalRequest = true
        case let .jumpTargetUpdated(p):
            guard event.isReplay else { return true }
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, nil)
        case let .sessionMetadataUpdated(p):
            guard event.isReplay else { return true }
            if let metadataAt = sessionsByID[p.sessionID]?.codexMetadataUpdatedAt, p.timestamp <= metadataAt { return false }
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, nil)
        case let .claudeSessionMetadataUpdated(p):
            guard event.isReplay else { return true }
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, nil)
        case let .geminiSessionMetadataUpdated(p):
            guard event.isReplay else { return true }
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, nil)
        case let .openCodeSessionMetadataUpdated(p):
            guard event.isReplay else { return true }
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, nil)
        case let .cursorSessionMetadataUpdated(p):
            guard event.isReplay else { return true }
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, nil)
        case let .piSessionMetadataUpdated(p):
            guard event.isReplay else { return true }
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, nil)
        case let .hermesSessionMetadataUpdated(p):
            guard event.isReplay else { return true }
            (id, timestamp, resolvedRequestID) = (p.sessionID, p.timestamp, nil)
        default: return true
        }
        guard let session = sessionsByID[id] else { return true }
        if case let .sessionCompleted(payload) = event.originalEvent,
           isLaterCodexCompletion(payload, than: session) { return true }
        if let completedCodexTurnID, let currentTurnID = session.completionEvidence?.codexTurnID,
           completedCodexTurnID != currentTurnID { return false }
        if let activityCodexTurnID, let currentTurnID = session.completionEvidence?.codexTurnID,
           activityCodexTurnID != currentTurnID, !startsCodexTurn { return false }
        if let resolvedRequestID, let currentID = session.actionableRequestID,
           currentID != resolvedRequestID, !session.actionableRequestIsStatusPlaceholder {
            guard let resolvedRequestIssuedAt, let currentIssuedAt = session.actionableRequestAt,
                  resolvedRequestIssuedAt > currentIssuedAt else { return false }
        }
        // Completion remains a boundary after another turn starts or waits.
        // A placeholder's different ID cannot exempt an older turn's cleanup.
        if let resolvedRequestID, let resolvedRequestIssuedAt,
           session.actionableRequestID != resolvedRequestID,
           let completedAt = session.lastCompletionAt, completedAt >= resolvedRequestIssuedAt {
            let startedAfterCompletion = (session.completionEvidence?.codexTurnStartedAt ?? -.infinity)
                > completedAt.timeIntervalSince1970
            let placeholderAfterCompletion = session.actionableRequestIsStatusPlaceholder
                && (session.actionableRequestAt ?? .distantPast) > completedAt
            // With tied clocks, preserve a later waiting hint until its own
            // resolution or a fresh status establishes that waiting has ended.
            if completedAt > resolvedRequestIssuedAt || session.phase == .completed
                || startedAfterCompletion || placeholderAfterCompletion {
                return false
            }
        }
        if isHistoricalRequest, timestamp <= (session.lastCompletionAt ?? .distantPast) { return false }
        return timestamp >= (session.lastActivityAt ?? .distantPast)
            && timestamp >= (session.lastCompletionAt ?? .distantPast)
    }

    /// Rollout activity may lag a hook completion even when its snapshot is newer.
    /// The app applies this additional check after normal lifecycle admission.
    public func acceptsRolloutActivity(_ payload: SessionActivityUpdated) -> Bool {
        guard payload.phase == .running, let session = sessionsByID[payload.sessionID],
              session.phase == .completed else { return true }
        guard payload.startsNewTurn == true else { return false }
        if let startedAt = payload.codexTurnStartedAt, startedAt > (session.lastCompletionAt ?? .distantPast) { return true }
        if payload.codexTurnID == nil, session.completionEvidence?.codexTurnID == nil,
           let startedAt = payload.codexTurnStartedAt,
           startedAt.timeIntervalSince1970 == session.completionEvidence?.codexTurnStartedAt {
            return (session.lastActivityAt ?? .distantPast) > (session.lastCompletionAt ?? .distantPast)
        }
        guard let turnID = payload.codexTurnID,
              turnID == session.completionEvidence?.codexTurnID else { return true }
        if session.completionEvidence?.codexTurnIdentityOnly == true { return true }
        // New to the watcher does not mean new to this receiver. Restored
        // context may, however, retain the old completed card for a newer turn.
        return (session.lastActivityAt ?? .distantPast) > (session.lastCompletionAt ?? .distantPast)
    }

    /// A replay baseline can prove that another turn ran without replacing
    /// the receiver's phase, pending action or process-liveness decisions.
    public func isNewCompletion(_ payload: SessionCompleted) -> Bool {
        guard accepts(.sessionCompleted(payload)),
              let previous = sessionsByID[payload.sessionID] else { return false }
        if isLaterCodexCompletion(payload, than: previous) { return true }
        if let completedAt = previous.lastCompletionAt, payload.timestamp <= completedAt { return false }
        if let turnID = payload.codexTurnID, turnID == previous.completionEvidence?.codexTurnID,
           previous.completionEvidence?.codexTurnIdentityOnly == true { return true }
        if previous.tool == .antigravity,
           let completedAt = payload.antigravityMetadata?.turn?.completedAt,
           completedAt != previous.antigravityMetadata?.turn?.completedAt { return true }
        return previous.phase != .completed
            || (previous.lastActivityAt ?? .distantPast) > (previous.lastCompletionAt ?? previous.updatedAt)
    }

    /// A bounded rollout read can find a completion without its start. Only
    /// production evidence after the retained completed turn can replace its ID.
    private func isLaterCodexCompletion(_ payload: SessionCompleted, than session: AgentSession) -> Bool {
        guard session.tool == .codex, session.phase == .completed,
              session.actionableRequestID == nil, payload.resolvedRequestID == nil,
              let turnID = payload.codexTurnID,
              let completedAt = payload.codexTurnCompletedAt,
              payload.codexTurnStartedAt == nil,
              let previousID = session.completionEvidence?.codexTurnID, turnID != previousID,
              session.completionEvidence?.codexTurnIdentityOnly != true,
              let lifecycleCompletion = session.lastCompletionAt,
              (session.lastActivityAt ?? .distantPast) <= lifecycleCompletion else { return false }
        let evidence = session.completionEvidence
        let previousCompletion = evidence?.codexTurnCompletedAt ?? lifecycleCompletion.timeIntervalSince1970
        let latestProduction = [previousCompletion, evidence?.codexTurnStartedAt,
                                evidence?.codexTurnActivityAt, evidence?.activity].compactMap { $0 }.max() ?? previousCompletion
        return completedAt.timeIntervalSince1970 > latestProduction
    }

    /// An exact resolution still retires its controls when its lifecycle update
    /// is older than state already observed. Never apply its stale clocks or phase.
    @discardableResult
    private mutating func retireStaleRequest(_ event: AgentEvent) -> Bool {
        guard !accepts(event) else { return false }
        let sessionID: String
        let requestID: UUID?
        switch event.originalEvent {
        case let .activityUpdated(p): (sessionID, requestID) = (p.sessionID, p.resolvedRequestID)
        case let .sessionCompleted(p): (sessionID, requestID) = (p.sessionID, p.resolvedRequestID)
        case let .actionableStateResolved(p): (sessionID, requestID) = (p.sessionID, p.resolvedRequestID)
        default: return false
        }
        guard let requestID, var session = sessionsByID[sessionID],
              session.actionableRequestID == requestID else { return false }
        session.permissionRequest = nil
        session.questionPrompt = nil
        session.actionableRequestAt = nil
        if session.phase.requiresAttention {
            // Remove the waiting presentation using the newest lifecycle evidence,
            // not the stale resolution's requested transition.
            session.phase = (session.lastCompletionAt ?? .distantPast) >= (session.lastActivityAt ?? .distantPast)
                ? .completed : .running
        }
        upsert(session)
        return true
    }

    public mutating func apply(_ event: AgentEvent) {
        guard accepts(event) else {
            applyRejectedEvent(event)
            return
        }
        let recoversMissedTurn: Bool = {
            guard case let .sessionCompleted(payload) = event.originalEvent,
                  let session = sessionsByID[payload.sessionID] else { return false }
            return isLaterCodexCompletion(payload, than: session)
        }()
        recordCompletionEvidence(event, accepted: true)
        switch event.originalEvent {
        case .replayed:
            return // originalEvent removes all replay wrappers.
        case let .sessionContextRestored(payload):
            let context = payload.session
            guard var existing = sessionsByID[context.id] else {
                upsert(context)
                return
            }
            // Existing state owns presentation, requests and completion. Context
            // may fill display fields, but must not resurrect resolved actions.
            let previousTarget = existing.jumpTarget
            if existing.jumpTarget == nil {
                existing.jumpTarget = context.jumpTarget
            } else if existing.jumpTarget?.terminalApp.caseInsensitiveCompare("Unknown") == .orderedSame,
                      let target = context.jumpTarget,
                      target.terminalApp.caseInsensitiveCompare("Unknown") != .orderedSame {
                existing.jumpTarget = target
            }
            if existing.jumpTarget != previousTarget {
                Self.refreshCodexAppClassification(for: &existing)
            }
            existing.isRemote = existing.isRemote || context.isRemote
            if existing.codexMetadata == nil, existing.codexMetadataUpdatedAt == nil {
                existing.codexMetadata = context.codexMetadata
                existing.codexMetadataUpdatedAt = context.codexMetadataUpdatedAt
            }
            existing.claudeMetadata = existing.claudeMetadata ?? context.claudeMetadata
            existing.geminiMetadata = existing.geminiMetadata ?? context.geminiMetadata
            existing.openCodeMetadata = existing.openCodeMetadata ?? context.openCodeMetadata
            existing.cursorMetadata = existing.cursorMetadata ?? context.cursorMetadata
            existing.piMetadata = existing.piMetadata ?? context.piMetadata
            existing.hermesMetadata = existing.hermesMetadata ?? context.hermesMetadata
            existing.antigravityMetadata = existing.antigravityMetadata ?? context.antigravityMetadata
            if let activityAt = context.lastActivityAt,
               activityAt > (existing.lastActivityAt ?? .distantPast) {
                existing.lastActivityAt = activityAt
                if activityAt > (existing.lastCompletionAt ?? .distantPast) {
                    existing.completionEvidence = context.completionEvidence?.preservingKnownEvidence(from: existing.completionEvidence)
                }
            } else if existing.completionEvidence == nil,
                      context.lastActivityAt == existing.lastActivityAt,
                      (context.lastActivityAt ?? .distantPast) > (existing.lastCompletionAt ?? .distantPast) {
                existing.completionEvidence = context.completionEvidence
            }
            upsert(existing)
        case let .sessionStarted(payload):
            let previous = sessionsByID[payload.sessionID]
            let previousAntigravity = previous?.antigravityMetadata
            var session = AgentSession(
                id: payload.sessionID,
                title: payload.title,
                tool: payload.tool,
                origin: payload.origin,
                attachmentState: .attached,
                phase: payload.initialPhase,
                summary: payload.summary,
                updatedAt: payload.timestamp,
                firstSeenAt: previous?.firstSeenAt,
                jumpTarget: payload.jumpTarget,
                codexMetadata: payload.codexMetadata?.isEmpty == true ? nil : payload.codexMetadata,
                claudeMetadata: payload.claudeMetadata?.isEmpty == true ? nil : payload.claudeMetadata,
                geminiMetadata: payload.geminiMetadata?.isEmpty == true ? nil : payload.geminiMetadata,
                openCodeMetadata: payload.openCodeMetadata?.isEmpty == true ? nil : payload.openCodeMetadata,
                cursorMetadata: payload.cursorMetadata?.isEmpty == true ? nil : payload.cursorMetadata,
                piMetadata: payload.piMetadata?.isEmpty == true ? nil : payload.piMetadata,
                hermesMetadata: payload.hermesMetadata?.isEmpty == true ? nil : payload.hermesMetadata,
                antigravityMetadata: payload.antigravityMetadata?.preserving(previousAntigravity) ?? previousAntigravity
            )
            session.isRemote = payload.isRemote
            if payload.initialPhase != .completed {
                session.lastCompletionAt = previous?.lastCompletionAt
            }
            session.isHookManaged = payload.origin == .live
            // Codex.app sessions use app-level liveness (NSRunningApplication)
            // rather than hook-managed processNotSeenCount polling — flag is
            // derived from jumpTarget.terminalApp via the shared helper.
            Self.refreshCodexAppClassification(for: &session)
            session.isSessionEnded = false
            session.isProcessAlive = true
            if payload.tool == .pi || payload.tool == .ohMyPi {
                session.lastHeartbeatAt = payload.timestamp
                session.heartbeatReconnectStartedAt = nil
            }
            session.processNotSeenCount = 0
            if event.isReplay {
                // Replay is not fresh process evidence. A strictly newer start
                // can still reopen the lifecycle so live heartbeats can resume.
                session.attachmentState = previous?.attachmentState ?? .stale
                session.isProcessAlive = previous?.isProcessAlive ?? false
                session.processNotSeenCount = previous?.processNotSeenCount ?? 0
                if let previous {
                    session.updatedAt = max(previous.updatedAt, payload.timestamp)
                    if let metadataAt = previous.codexMetadataUpdatedAt, metadataAt > payload.timestamp {
                        session.codexMetadata = previous.codexMetadata
                        session.codexMetadataUpdatedAt = metadataAt
                    }
                    if previous.phase.requiresAttention, previous.actionableRequestID != nil,
                       let requestAt = previous.actionableRequestAt, requestAt > payload.timestamp {
                        // Status placeholders do not advance lifecycle clocks.
                        // A retained start can reopen that lifecycle while a
                        // later waiting observation still owns the controls.
                        session.phase = previous.phase
                        session.summary = previous.summary
                        session.permissionRequest = previous.permissionRequest
                        session.questionPrompt = previous.questionPrompt
                        session.actionableRequestAt = requestAt
                    }
                    let latestSignal = [
                        previous.lastActivityAt, previous.lastCompletionAt,
                        previous.lastHeartbeatAt, previous.heartbeatReconnectStartedAt,
                    ].compactMap { $0 }.max() ?? .distantPast
                    let startsNewLifecycle = payload.timestamp > latestSignal
                    if !startsNewLifecycle { session.completionEvidence = previous.completionEvidence }
                    session.isSessionEnded = previous.isSessionEnded && !startsNewLifecycle
                    session.isHookManaged = previous.isHookManaged
                    session.lastHeartbeatAt = startsNewLifecycle && (payload.tool == .pi || payload.tool == .ohMyPi)
                        ? payload.timestamp : previous.lastHeartbeatAt
                    session.heartbeatReconnectStartedAt = previous.heartbeatReconnectStartedAt
                }
            }
            upsert(session)

        case let .activityUpdated(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }
            let preservesPlaceholderDisplay = event.isReplay && payload.resolvedRequestID != nil
                && session.actionableRequestIsStatusPlaceholder

            let keepsPendingApproval = payload.phase == .running
                && session.phase == .waitingForApproval
                && session.permissionRequest != nil
            let keepsPendingQuestion = payload.phase == .running
                && session.phase == .waitingForAnswer
                && session.questionPrompt != nil
            let preservesActionableState = payload.resolvedRequestID == nil
                && (keepsPendingApproval || keepsPendingQuestion)

            if !preservesActionableState {
                session.phase = payload.phase
                session.summary = payload.summary
                if payload.phase != .waitingForApproval {
                    session.permissionRequest = nil
                }
                if payload.phase != .waitingForAnswer {
                    session.questionPrompt = nil
                }
                if session.actionableRequestID == nil { session.actionableRequestAt = nil }
            }

            if let metadata = payload.antigravityMetadata {
                session.antigravityMetadata = metadata.preserving(session.antigravityMetadata)
            }
            session.updatedAt = preservesPlaceholderDisplay ? max(session.updatedAt, payload.timestamp) : payload.timestamp
            if !preservesActionableState {
                if payload.phase == .completed {
                    session.lastCompletionAt = payload.timestamp
                    if payload.resolvedRequestID == nil, session.completionEvidence?.codexTurnIdentityOnly == true {
                        session.completionEvidence?.codexTurnIdentityOnly = false
                    }
                }
                else { session.lastActivityAt = payload.timestamp }
            }
            upsert(session)

        case let .permissionRequested(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }

            session.phase = .waitingForApproval
            session.summary = payload.request.summary
            session.permissionRequest = payload.request
            session.questionPrompt = nil
            session.actionableRequestAt = payload.timestamp
            session.updatedAt = payload.request.isStatusPlaceholder == true ? max(session.updatedAt, payload.timestamp) : payload.timestamp
            if payload.request.isStatusPlaceholder != true {
                session.lastActivityAt = max(session.lastActivityAt ?? .distantPast, payload.timestamp)
            }
            upsert(session)

        case let .questionAsked(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }

            session.phase = .waitingForAnswer
            session.summary = payload.prompt.title
            session.questionPrompt = payload.prompt
            session.permissionRequest = nil
            session.actionableRequestAt = payload.timestamp
            session.updatedAt = payload.prompt.isStatusPlaceholder == true ? max(session.updatedAt, payload.timestamp) : payload.timestamp
            if payload.prompt.isStatusPlaceholder != true {
                session.lastActivityAt = max(session.lastActivityAt ?? .distantPast, payload.timestamp)
            }
            upsert(session)

        case let .sessionCompleted(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }

            session.phase = .completed
            if !recoversMissedTurn || payload.timestamp >= session.updatedAt { session.summary = payload.summary }
            session.permissionRequest = nil
            session.questionPrompt = nil
            session.actionableRequestAt = nil
            session.updatedAt = max(session.updatedAt, payload.timestamp)
            session.lastCompletionAt = max(session.lastCompletionAt ?? .distantPast, payload.timestamp)
            if payload.resolvedRequestID == nil, session.completionEvidence?.codexTurnIdentityOnly == true {
                session.completionEvidence?.codexTurnIdentityOnly = false
            }
            if payload.isSessionEnd == true {
                session.isSessionEnded = true
            }
            if let metadata = payload.antigravityMetadata {
                session.antigravityMetadata = metadata.preserving(session.antigravityMetadata)
            }
            upsert(session)

        case let .jumpTargetUpdated(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }

            session.jumpTarget = payload.jumpTarget
            session.updatedAt = max(session.updatedAt, payload.timestamp)
            Self.refreshCodexAppClassification(for: &session)
            upsert(session)

        case let .sessionMetadataUpdated(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }

            session.codexMetadata = payload.codexMetadata.isEmpty ? nil : payload.codexMetadata
            session.codexMetadataUpdatedAt = max(session.codexMetadataUpdatedAt ?? .distantPast, payload.timestamp)
            session.updatedAt = max(session.updatedAt, payload.timestamp)
            upsert(session)

        case let .claudeSessionMetadataUpdated(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }

            session.claudeMetadata = payload.claudeMetadata.isEmpty ? nil : payload.claudeMetadata
            session.updatedAt = max(session.updatedAt, payload.timestamp)
            upsert(session)

        case let .geminiSessionMetadataUpdated(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }

            session.geminiMetadata = payload.geminiMetadata.isEmpty ? nil : payload.geminiMetadata
            session.updatedAt = max(session.updatedAt, payload.timestamp)
            upsert(session)

        case let .hermesSessionMetadataUpdated(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }

            session.hermesMetadata = payload.hermesMetadata.isEmpty ? nil : payload.hermesMetadata
            if let jumpTarget = payload.jumpTarget {
                session.jumpTarget = jumpTarget
            }
            session.updatedAt = max(session.updatedAt, payload.timestamp)
            upsert(session)

        case let .openCodeSessionMetadataUpdated(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }

            session.openCodeMetadata = payload.openCodeMetadata.isEmpty ? nil : payload.openCodeMetadata
            session.updatedAt = max(session.updatedAt, payload.timestamp)
            upsert(session)

        case let .cursorSessionMetadataUpdated(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }

            session.cursorMetadata = payload.cursorMetadata.isEmpty ? nil : payload.cursorMetadata
            session.updatedAt = max(session.updatedAt, payload.timestamp)
            upsert(session)

        case let .piSessionMetadataUpdated(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }

            session.piMetadata = payload.piMetadata.isEmpty ? nil : payload.piMetadata
            session.updatedAt = max(session.updatedAt, payload.timestamp)
            upsert(session)

        case let .sessionHeartbeat(payload) where sessionsByID[payload.sessionID] == nil:
            guard let recoverySession = payload.recoverySession else {
                return
            }
            let start = AgentEvent.sessionStarted(recoverySession)
            apply(event.isReplay ? .replayed(start) : start)
            apply(event)

        case let .sessionHeartbeat(payload):
            guard var session = sessionsByID[payload.sessionID],
                  (session.tool == .pi || session.tool == .ohMyPi),
                  !session.isSessionEnded,
                  payload.timestamp >= (session.lastHeartbeatAt ?? .distantPast),
                  payload.timestamp >= (session.heartbeatReconnectStartedAt ?? .distantPast) else {
                return
            }

            session.lastHeartbeatAt = payload.timestamp
            if !event.isReplay {
                session.isHookManaged = true
                session.isProcessAlive = true
                session.processNotSeenCount = 0
                session.heartbeatReconnectStartedAt = nil
            }
            upsert(session)

        case let .actionableStateResolved(payload):
            guard var session = sessionsByID[payload.sessionID] else {
                return
            }

            // A retained hook can be newer than a restored completed snapshot.
            // Its issue time, not cleanup delivery time, proves that work resumed.
            let resolvesMissedRequest = session.phase == .completed && payload.resolvedRequestID != nil
                && payload.resolvedRequestIssuedAt.map {
                    $0 > (session.lastCompletionAt ?? .distantPast)
                        && $0 >= (session.lastActivityAt ?? .distantPast)
                } == true
            guard session.phase.requiresAttention || resolvesMissedRequest else {
                return
            }

            let wasStatusPlaceholder = session.actionableRequestIsStatusPlaceholder
            let resolvesOwnPlaceholder = wasStatusPlaceholder
                && payload.resolvedRequestID == session.actionableRequestID
            session.phase = .running
            session.summary = payload.summary
            session.permissionRequest = nil
            session.questionPrompt = nil
            session.actionableRequestAt = nil
            session.updatedAt = wasStatusPlaceholder ? max(session.updatedAt, payload.timestamp) : payload.timestamp
            // Replacing a receipt-timed placeholder is not new agent activity.
            // Actual hook cleanup and resumed activity retain their own clocks.
            if !resolvesOwnPlaceholder { session.lastActivityAt = payload.timestamp }
            upsert(session)
        }
    }

    /// Rejected lifecycle transitions can still carry exact cleanup or current
    /// production-time evidence. Neither effect applies their presentation.
    @discardableResult
    public mutating func applyRejectedEvent(_ event: AgentEvent) -> Bool {
        guard !accepts(event) else { return false }
        let retired = retireStaleRequest(event)
        return recordCompletionEvidence(event, accepted: false) || retired
    }

    @discardableResult
    private mutating func recordCompletionEvidence(_ event: AgentEvent, accepted: Bool) -> Bool {
        guard accepted || !event.isReplay else { return false }
        let id: String
        let timestamp: Date
        let turnID: String?
        let isStatus: Bool
        var startsNewTurn = false
        var isCompletion = false
        var boundaryObservedAt: Date?
        switch event.originalEvent {
        case let .activityUpdated(p) where p.phase != .completed || p.isStatusObservation == true:
            guard p.resolvedRequestID == nil else { return false }
            startsNewTurn = p.startsNewTurn == true
                || (p.isStatusObservation == true && p.phase == .running && p.codexTurnID != nil)
            // A folded boundary orders presentation at the snapshot time, but
            // must not pretend that the turn began at its completion time.
            let evidenceTime = startsNewTurn ? (p.codexTurnStartedAt ?? p.timestamp) : p.timestamp
            if startsNewTurn { boundaryObservedAt = p.timestamp }
            (id, timestamp, turnID, isStatus) = (p.sessionID, evidenceTime, p.codexTurnID, p.isStatusObservation == true)
        case let .permissionRequested(p) where p.request.isStatusPlaceholder != true:
            (id, timestamp, turnID, isStatus) = (p.sessionID, p.timestamp, nil, false)
        case let .questionAsked(p) where p.prompt.isStatusPlaceholder != true:
            (id, timestamp, turnID, isStatus) = (p.sessionID, p.timestamp, nil, false)
        case let .sessionCompleted(p) where p.codexTurnID != nil:
            (id, timestamp, turnID, isStatus) = (p.sessionID, p.codexTurnCompletedAt ?? p.timestamp, p.codexTurnID, false)
            isCompletion = true
        default: return false
        }
        guard var session = sessionsByID[id],
              isStatus || startsNewTurn || turnID != nil || session.completionEvidence != nil else { return false }
        var evidence = session.completionEvidence ?? SessionCompletionEvidence(activity: session.lastActivityAt)
        if isCompletion {
            guard accepted || turnID == evidence.codexTurnID else { return false }
            if evidence.codexTurnID != turnID {
                evidence.codexTurnStartedAt = nil
                evidence.codexTurnCompletedAt = nil
                evidence.codexTurnActivityAt = nil
            }
            evidence.codexTurnID = turnID
            evidence.codexTurnCompletedAt = max(evidence.codexTurnCompletedAt ?? -.infinity, timestamp.timeIntervalSince1970)
            if evidence.codexTurnIdentityOnly == true { evidence.codexTurnIdentityOnly = false }
        } else if isStatus {
            guard accepted else { return false }
            if startsNewTurn, turnID == nil {
                evidence = SessionCompletionEvidence(activity: nil, codexTurnStartedAt: timestamp)
            }
            if let turnID, turnID != evidence.codexTurnID {
                // A real turn-start identifies a new turn, but its receipt time
                // cannot supply that turn's production-time activity anchor.
                evidence = SessionCompletionEvidence(activity: nil, codexTurnID: turnID, codexTurnStartedAt: startsNewTurn ? timestamp : nil)
            }
            if startsNewTurn, turnID != nil {
                evidence.codexTurnStartedAt = min(evidence.codexTurnStartedAt ?? .infinity, timestamp.timeIntervalSince1970)
            }
        } else {
            let matchesTurn = turnID != nil && turnID == evidence.codexTurnID
            // A request can belong to the next turn before its boundary arrives.
            // Compare the start with attributed history, and require the folded
            // snapshot to cover all later, still-unidentified activity.
            let previousTurnSignal = [evidence.codexTurnActivityAt, evidence.codexTurnStartedAt, evidence.codexTurnCompletedAt]
                .compactMap { $0 }.max()
            let includesObservedActivity = boundaryObservedAt.map {
                $0.timeIntervalSince1970 >= (evidence.activity ?? -.infinity)
            } == true
            let advancesTurn = startsNewTurn && turnID != nil && evidence.codexTurnID != nil && !matchesTurn
                && includesObservedActivity
                && previousTurnSignal.map { timestamp.timeIntervalSince1970 > $0 } == true
            guard accepted || matchesTurn || evidence.codexTurnID == nil || advancesTurn else { return false }
            if turnID == nil, evidence.codexTurnID != nil, !startsNewTurn,
               timestamp < (session.lastActivityAt ?? .distantPast) { return false }
            let activityTime = timestamp.timeIntervalSince1970
            // Rejected events still need fresh evidence before supplying an ID.
            let preservesLaterActivity = includesObservedActivity && (matchesTurn || advancesTurn)
            let addsAttributedActivity = matchesTurn && !startsNewTurn
                && activityTime >= (evidence.codexTurnActivityAt ?? -.infinity)
            guard accepted || activityTime >= (evidence.activity ?? -.infinity)
                    || preservesLaterActivity || addsAttributedActivity else { return false }
            // A permission or question can reach us after this turn began but
            // before its boundary. Keep that activity while recording identity.
            evidence.activity = max(evidence.activity ?? -.infinity, activityTime)
            if startsNewTurn || turnID != nil {
                if evidence.codexTurnID != turnID
                    || (startsNewTurn && turnID == nil && evidence.codexTurnStartedAt != activityTime) {
                    evidence.codexTurnStartedAt = nil
                    evidence.codexTurnCompletedAt = nil
                    evidence.codexTurnActivityAt = nil
                }
                evidence.codexTurnID = turnID
                if startsNewTurn {
                    evidence.codexTurnStartedAt = turnID == nil ? activityTime
                        : min(evidence.codexTurnStartedAt ?? .infinity, activityTime)
                }
            }
            if turnID != nil {
                evidence.codexTurnActivityAt = max(evidence.codexTurnActivityAt ?? -.infinity, activityTime)
            }
        }
        if accepted, startsNewTurn, turnID != nil, evidence.codexTurnIdentityOnly == true {
            evidence.codexTurnIdentityOnly = false
        }
        guard evidence != session.completionEvidence else { return false }
        session.completionEvidence = evidence
        upsert(session)
        return true
    }

    public mutating func resolvePermission(
        sessionID: String,
        resolution: PermissionResolution,
        at timestamp: Date = .now
    ) {
        guard var session = sessionsByID[sessionID] else {
            return
        }

        session.permissionRequest = nil
        session.actionableRequestAt = nil
        session.updatedAt = timestamp

        if resolution.isApproved {
            session.lastActivityAt = timestamp
            session.phase = .running
            switch session.tool {
            case .claudeCode, .geminiCLI, .qoder, .qwenCode, .factory, .codebuddy, .kimiCLI, .zcode:
                session.summary = "Permission approved. \(session.tool.displayName) continued the tool."
            case .openCode:
                session.summary = "Permission approved. OpenCode continued the tool."
            default:
                session.summary = "Permission approved. Agent resumed work."
            }
        } else {
            session.lastCompletionAt = timestamp
            session.phase = .completed
            switch session.tool {
            case .claudeCode, .geminiCLI, .qoder, .qwenCode, .factory, .codebuddy, .kimiCLI, .zcode:
                session.summary = "Permission denied in Open Island."
            case .openCode:
                session.summary = "Permission denied in Open Island."
            default:
                session.summary = "Permission denied. Review the session in the terminal."
            }
        }

        upsert(session)
    }

    public mutating func answerQuestion(
        sessionID: String,
        response: QuestionPromptResponse,
        at timestamp: Date = .now
    ) {
        guard var session = sessionsByID[sessionID] else {
            return
        }

        session.questionPrompt = nil
        session.actionableRequestAt = nil
        session.phase = .running
        session.lastActivityAt = timestamp
        let summary = response.displaySummary
        session.summary = summary.isEmpty ? "Answered the question." : "Answered: \(summary)"
        session.updatedAt = timestamp
        upsert(session)
    }

    @discardableResult
    public mutating func reconcileAttachmentStates(_ updates: [String: SessionAttachmentState]) -> Bool {
        var changed = false

        for (sessionID, attachmentState) in updates {
            guard var session = sessionsByID[sessionID],
                  session.attachmentState != attachmentState else {
                continue
            }

            session.attachmentState = attachmentState
            upsert(session)
            changed = true
        }

        return changed
    }

    @discardableResult
    public mutating func reconcileJumpTargets(_ updates: [String: JumpTarget]) -> Bool {
        var changed = false

        for (sessionID, jumpTarget) in updates {
            guard var session = sessionsByID[sessionID],
                  session.jumpTarget != jumpTarget else {
                continue
            }

            session.jumpTarget = jumpTarget
            Self.refreshCodexAppClassification(for: &session)
            upsert(session)
            changed = true
        }

        return changed
    }

    /// Upgrade `isCodexAppSession` if the session's current jumpTarget
    /// identifies it as a Codex.app session.  Never downgrades — once a
    /// session is classified as Codex.app, it stays classified even if a
    /// later resolver pass replaces the jumpTarget with a generic one.
    /// This handles the case where the first hook fires before terminalApp
    /// is known and a later `jumpTargetUpdated` fills it in.
    static func refreshCodexAppClassification(for session: inout AgentSession) {
        if session.jumpTarget?.terminalApp == "Codex.app" {
            session.isCodexAppSession = true
            // Codex.app sessions use app-level liveness, not hook-managed polling.
            session.isHookManaged = false
        }
    }

    /// Mark a single session as alive (e.g. when a hook event is received).
    /// Does not affect other sessions' processNotSeenCount.
    public mutating func markSingleSessionAlive(
        sessionID: String,
        at timestamp: Date = .now
    ) {
        guard var session = sessionsByID[sessionID] else { return }

        if session.tool == .pi || session.tool == .ohMyPi {
            guard !session.isSessionEnded else { return }
            session.isHookManaged = true
            session.lastHeartbeatAt = timestamp
            session.heartbeatReconnectStartedAt = nil
        }

        guard !session.isProcessAlive
            || session.processNotSeenCount != 0
            || session.tool == .pi
            || session.tool == .ohMyPi else {
            return
        }
        session.isProcessAlive = true
        session.processNotSeenCount = 0
        upsert(session)
    }

    /// Update process liveness for all tracked sessions based on process discovery.
    /// Returns the set of session IDs whose `isProcessAlive` changed.
    @discardableResult
    public mutating func markProcessLiveness(
        aliveSessionIDs: Set<String>,
        isCodexAppRunning: Bool = false
    ) -> Set<String> {
        var changed: Set<String> = []

        for (id, var session) in sessionsByID {
            // Remote sessions have no local process — keep them alive as long
            // as the bridge is delivering hook events.
            if session.isRemote {
                continue
            }

            // Codex.app sessions use app-level liveness (NSRunningApplication)
            // rather than subprocess matching.  Phase is driven by hooks or
            // the rollout watcher / app-server notifications.
            if session.isCodexAppSession {
                let wasAlive = session.isProcessAlive
                session.isProcessAlive = aliveSessionIDs.contains(id)
                if session.isProcessAlive != wasAlive {
                    changed.insert(id)
                }
                upsert(session)
                continue
            }

            // Hook-managed sessions primarily rely on hook lifecycle signals
            // (SessionStart / SessionEnd).  However, if the bridge becomes
            // unavailable the SessionEnd hook can never arrive, leaving the
            // session permanently stuck as visible.  As a fallback, we also
            // check process liveness: when the agent process is confirmed dead
            // by two consecutive polls we mark the session ended so it can be
            // cleaned up.
            if session.isHookManaged {
                if session.isSessionEnded {
                    continue
                }

                if session.tool == .antigravity {
                    let wasAlive = session.isProcessAlive
                    if aliveSessionIDs.contains(id) {
                        session.processNotSeenCount = 0
                        session.isProcessAlive = true
                    } else {
                        session.processNotSeenCount = min(2, session.processNotSeenCount + 1)
                        if session.processNotSeenCount == 2 {
                            session.markAntigravityDisconnected()
                        }
                    }
                    if session.isProcessAlive != wasAlive {
                        changed.insert(id)
                    }
                    upsert(session)
                    continue
                }

                // Pi and Oh My Pi have no reliable process-to-session mapping.
                // Their extension heartbeat owns liveness and expiry.
                if session.tool == .pi || session.tool == .ohMyPi {
                    continue
                }

                // Codex.app sessions are handled by the app-level liveness branch
                // above.  Other Codex hook sessions, such as VS Code / Claude
                // plugin sessions, must still age out when their CLI process is
                // gone even if Codex.app itself is running.

                if aliveSessionIDs.contains(id) {
                    session.processNotSeenCount = 0
                } else {
                    session.processNotSeenCount += 1
                    if session.processNotSeenCount >= 2 {
                        session.isSessionEnded = true
                        session.phase = .completed
                        session.lastCompletionAt = max(session.lastCompletionAt ?? .distantPast, session.lastActivityAt ?? session.updatedAt)
                        changed.insert(id)
                    }
                }

                upsert(session)
                continue
            }

            let wasAlive = session.isProcessAlive

            if aliveSessionIDs.contains(id) {
                session.isProcessAlive = true
                session.processNotSeenCount = 0
            } else {
                session.processNotSeenCount += 1
                session.isProcessAlive = session.processNotSeenCount < 2
            }

            if session.isProcessAlive != wasAlive {
                changed.insert(id)
                upsert(session)
            } else if !aliveSessionIDs.contains(id), session.processNotSeenCount >= 1 {
                upsert(session)
            }
        }

        return changed
    }

    /// Ends heartbeat-managed Pi sessions whose extension stopped reporting.
    /// Returns the IDs that transitioned to ended.
    @discardableResult
    public mutating func expireStalePiHeartbeats(before deadline: Date) -> Set<String> {
        var expired: Set<String> = []

        for (id, var session) in sessionsByID {
            guard session.tool == .pi || session.tool == .ohMyPi,
                  session.isHookManaged,
                  !session.isSessionEnded else {
                continue
            }

            let livenessAnchor =
                session.lastHeartbeatAt
                ?? session.heartbeatReconnectStartedAt

            guard let livenessAnchor,
                  livenessAnchor < deadline else {
                continue
            }

            session.isSessionEnded = true
            session.isProcessAlive = false
            session.phase = .completed
            session.lastCompletionAt = max(session.lastCompletionAt ?? .distantPast, session.lastActivityAt ?? session.updatedAt)
            session.heartbeatReconnectStartedAt = nil
            upsert(session)
            expired.insert(id)
        }

        return expired
    }

    /// Manually mark a session as completed and ended.
    /// Intended for remote sessions whose SSH tunnel dropped without a
    /// SessionEnd hook.
    public mutating func dismissSession(id: String) {
        guard var session = sessionsByID[id] else { return }
        session.isSessionEnded = true
        session.phase = .completed
        session.updatedAt = .now
        session.lastCompletionAt = session.updatedAt
        upsert(session)
    }

    /// Remove sessions that are no longer visible in the island.
    /// Returns `true` if any sessions were removed.
    @discardableResult
    public mutating func removeInvisibleSessions() -> Bool {
        let before = sessionsByID.count
        sessionsByID = sessionsByID.filter { _, session in
            session.isVisibleInIsland
        }
        return sessionsByID.count != before
    }

    private mutating func upsert(_ session: AgentSession) {
        sessionsByID[session.id] = session
    }
}
