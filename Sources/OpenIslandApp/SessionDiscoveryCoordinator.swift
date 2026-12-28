import Foundation
import Observation
import OpenIslandCore

@MainActor
@Observable
final class SessionDiscoveryCoordinator {

    /// Raw I/O results collected off the main thread during startup.
    struct StartupDiscoveryPayload: Sendable {
        var codexRecords: [CodexTrackedSessionRecord]
        var codexRecordsNeedPrune: Bool
        var claudeRecords: [ClaudeTrackedSessionRecord]
        var claudeRecordsNeedPrune: Bool
        var openCodeRecords: [OpenCodeTrackedSessionRecord]
        var openCodeRecordsNeedPrune: Bool
        var cursorRecords: [CursorTrackedSessionRecord]
        var cursorRecordsNeedPrune: Bool
        var piRecords: [PiTrackedSessionRecord]
        var piRecordsNeedPrune: Bool
        var antigravitySessions: Result<[AgentSession], any Error>
        var discoveredCodexRecords: [CodexTrackedSessionRecord]
        var discoveredClaudeSessions: [AgentSession]
        var hooksBinaryURL: URL?
    }

    @ObservationIgnored
    var syntheticClaudeSessionPrefix = ""

    @ObservationIgnored
    var onStatusMessage: ((String) -> Void)?

    @ObservationIgnored
    var stateAccessor: (() -> SessionState)?

    @ObservationIgnored
    var stateUpdater: ((SessionState) -> Void)?

    @ObservationIgnored
    var onStateChanged: (() -> Void)?

    @ObservationIgnored
    var onAgentEvent: ((AgentEvent) -> Void)?

    @ObservationIgnored
    private let codexSessionStore = CodexSessionStore()

    @ObservationIgnored
    private let claudeSessionRegistry = ClaudeSessionRegistry()

    @ObservationIgnored
    private let openCodeSessionRegistry = OpenCodeSessionRegistry()

    @ObservationIgnored
    private let cursorSessionRegistry = CursorSessionRegistry()

    @ObservationIgnored
    private let piSessionRegistry = PiSessionRegistry()

    @ObservationIgnored
    private let antigravitySessionRegistry: AntigravitySessionRegistry

    @ObservationIgnored
    let codexRolloutWatcher = CodexRolloutWatcher()

    @ObservationIgnored
    private let codexRolloutDiscovery = CodexRolloutDiscovery()

    @ObservationIgnored
    private let claudeTranscriptDiscovery = ClaudeTranscriptDiscovery()

    @ObservationIgnored
    private var codexSessionPersistenceTask: Task<Void, Never>?

    @ObservationIgnored
    private var claudeSessionPersistenceTask: Task<Void, Never>?

    @ObservationIgnored
    private var openCodeSessionPersistenceTask: Task<Void, Never>?

    @ObservationIgnored
    private var cursorSessionPersistenceTask: Task<Void, Never>?

    @ObservationIgnored
    private var piSessionPersistenceTask: Task<Void, Never>?

    @ObservationIgnored
    private var antigravitySessionPersistenceTask: Task<Void, Never>?

    @ObservationIgnored
    private var isAntigravityRegistryLoaded = false

    @ObservationIgnored
    private let persistenceEnabled: Bool

    init(antigravitySessionRegistry: AntigravitySessionRegistry = AntigravitySessionRegistry(), persistenceEnabled: Bool = true) {
        self.antigravitySessionRegistry = antigravitySessionRegistry
        self.persistenceEnabled = persistenceEnabled
    }

    private var state: SessionState {
        get { stateAccessor?() ?? SessionState() }
        set {
            stateUpdater?(newValue)
            onStateChanged?()
        }
    }

    // MARK: - Startup discovery

    /// Performs all startup file I/O off the main thread and returns the raw results.
    nonisolated func loadStartupDiscoveryPayload() -> StartupDiscoveryPayload {
        let cutoff = Date.now.addingTimeInterval(-86_400)

        let allCodex = (try? codexSessionStore.load()) ?? []
        let codexRecords = allCodex.filter { $0.updatedAt >= cutoff && $0.shouldRestoreToLiveState }

        let allClaude = (try? claudeSessionRegistry.load()) ?? []
        let claudeRecords = allClaude.filter { $0.updatedAt >= cutoff && $0.shouldRestoreToLiveState }

        let allOpenCode = (try? openCodeSessionRegistry.load()) ?? []
        let openCodeRecords = allOpenCode.filter { $0.updatedAt >= cutoff }

        let allCursor = (try? cursorSessionRegistry.load()) ?? []
        let cursorRecords = allCursor.filter { $0.updatedAt >= cutoff && $0.shouldRestoreToLiveState }

        let allPi = (try? piSessionRegistry.load()) ?? []
        let piRecords = allPi.filter {
            $0.updatedAt >= cutoff && ($0.tool == .pi || $0.tool == .ohMyPi)
        }

        let antigravitySessions = Result {
            AntigravitySessionRegistry.recentSessions(in: try antigravitySessionRegistry.load())
        }

        let discoveredCodex = codexRolloutDiscovery.discoverRecentSessions()
        let discoveredClaude = claudeTranscriptDiscovery.discoverRecentSessions()

        return StartupDiscoveryPayload(
            codexRecords: codexRecords,
            codexRecordsNeedPrune: codexRecords != allCodex,
            claudeRecords: claudeRecords,
            claudeRecordsNeedPrune: claudeRecords != allClaude,
            openCodeRecords: openCodeRecords,
            openCodeRecordsNeedPrune: openCodeRecords != allOpenCode,
            cursorRecords: cursorRecords,
            cursorRecordsNeedPrune: cursorRecords != allCursor,
            piRecords: piRecords,
            piRecordsNeedPrune: piRecords != allPi,
            antigravitySessions: antigravitySessions,
            discoveredCodexRecords: discoveredCodex,
            discoveredClaudeSessions: discoveredClaude,
            hooksBinaryURL: HooksBinaryLocator.locate(
                executableDirectory: Bundle.main.executableURL?.deletingLastPathComponent()
            )
        )
    }

    /// Applies startup discovery results on the main thread after background I/O completes.
    /// Returns the hooksBinaryURL found during startup.
    func applyStartupDiscoveryPayload(_ payload: StartupDiscoveryPayload) {
        // Prune stale records if needed.
        if persistenceEnabled, payload.codexRecordsNeedPrune {
            try? codexSessionStore.save(payload.codexRecords)
        }
        if persistenceEnabled, payload.claudeRecordsNeedPrune {
            try? claudeSessionRegistry.save(payload.claudeRecords)
        }
        if persistenceEnabled, payload.openCodeRecordsNeedPrune {
            try? openCodeSessionRegistry.save(payload.openCodeRecords)
        }
        if persistenceEnabled, payload.cursorRecordsNeedPrune {
            try? cursorSessionRegistry.save(payload.cursorRecords)
        }
        if persistenceEnabled, payload.piRecordsNeedPrune {
            try? piSessionRegistry.save(payload.piRecords)
        }

        // Restore persisted Codex sessions.
        if !payload.codexRecords.isEmpty {
            state = SessionState(sessions: mergeDiscoveredSessions(payload.codexRecords.map(\.restorableSession)))
            onStatusMessage?("Restored \(payload.codexRecords.count) recent Codex session(s) from local cache.")
        }

        // Restore persisted Claude sessions.
        if !payload.claudeRecords.isEmpty {
            let restoredSessions = payload.claudeRecords.map(\.restorableSession)
            state = SessionState(sessions: mergeDiscoveredSessions(restoredSessions))
            onStatusMessage?("Restored \(payload.claudeRecords.count) recent Claude session(s) from local registry.")
        }

        // Restore persisted OpenCode sessions.
        if !payload.openCodeRecords.isEmpty {
            let restoredSessions = payload.openCodeRecords.map(\.restorableSession)
            state = SessionState(sessions: mergeDiscoveredSessions(restoredSessions))
            onStatusMessage?("Restored \(payload.openCodeRecords.count) recent OpenCode session(s) from local registry.")
        }

        // Restore persisted Cursor sessions.
        if !payload.cursorRecords.isEmpty {
            let restoredSessions = payload.cursorRecords.map(\.restorableSession)
            state = SessionState(sessions: mergeDiscoveredSessions(restoredSessions))
            onStatusMessage?("Restored \(payload.cursorRecords.count) recent Cursor session(s) from local registry.")
        }

        if !payload.piRecords.isEmpty {
            let restoredAt = Date.now
            let restoredSessions = payload.piRecords.map {
                $0.restorableSession(at: restoredAt)
            }
            state = SessionState(sessions: mergeDiscoveredSessions(restoredSessions))
            onStatusMessage?("Restored \(payload.piRecords.count) recent Pi session(s) from local registry.")
        }

        // Merge discovered Codex sessions.
        if !payload.discoveredCodexRecords.isEmpty {
            let mergedSessions = mergeDiscoveredSessions(payload.discoveredCodexRecords.map(\.session))
            state = SessionState(sessions: mergedSessions)
            scheduleCodexSessionPersistence()
            onStatusMessage?("Discovered \(payload.discoveredCodexRecords.count) recent Codex session(s) from local rollouts.")
        }

        // Merge discovered Claude sessions.
        if !payload.discoveredClaudeSessions.isEmpty {
            let mergedSessions = mergeDiscoveredSessions(payload.discoveredClaudeSessions)
            state = SessionState(sessions: mergedSessions)
            scheduleClaudeSessionPersistence()
            onStatusMessage?("Discovered \(payload.discoveredClaudeSessions.count) recent Claude session(s) from local transcripts.")
        }

        switch payload.antigravitySessions {
        case let .success(snapshots):
            let missing = snapshots.filter { state.session(id: $0.id) == nil }
            if !missing.isEmpty {
                let restored = missing.map(AntigravitySessionRegistry.restorableSession)
                state = SessionState(sessions: mergeDiscoveredSessions(restored))
                onStatusMessage?("Restored \(restored.count) recent Antigravity session(s) from local registry.")
            }
            isAntigravityRegistryLoaded = true
            scheduleAntigravitySessionPersistence()
        case let .failure(error):
            isAntigravityRegistryLoaded = false
            let message = "Failed to read Antigravity session registry: \(error.localizedDescription)"
            NSLog("[OpenIsland] %@", message)
            onStatusMessage?(message)
        }

        // Sync rollout tracking with current sessions.
        refreshCodexRolloutTracking()
    }

    // MARK: - Merge & discovery

    func mergeDiscoveredSessions(_ discoveredSessions: [AgentSession]) -> [AgentSession] {
        var mergedByID = Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0) })

        for discovered in discoveredSessions {
            if let existing = mergedByID[discovered.id] {
                mergedByID[discovered.id] = merge(discovered: discovered, into: existing)
            } else if let existingID = existingSessionID(matchingTranscriptOf: discovered, in: mergedByID) {
                mergedByID[existingID] = merge(discovered: discovered, into: mergedByID[existingID]!)
            } else {
                mergedByID[discovered.id] = discovered
            }
        }

        return Array(mergedByID.values)
    }

    private func existingSessionID(
        matchingTranscriptOf discovered: AgentSession,
        in sessions: [String: AgentSession]
    ) -> String? {
        guard let discoveredPath = discovered.claudeMetadata?.transcriptPath,
              !discoveredPath.isEmpty else {
            return nil
        }

        return sessions.first(where: {
            $0.value.claudeMetadata?.transcriptPath == discoveredPath
        })?.key
    }

    private func merge(discovered: AgentSession, into existing: AgentSession) -> AgentSession {
        var merged = existing
        let discoveredIsNewer = discovered.updatedAt >= existing.updatedAt

        if discoveredIsNewer {
            merged.title = discovered.title
            merged.updatedAt = discovered.updatedAt
            let preservesDesktopRequest = discovered.isCodexAppSession && (
                (existing.phase == .waitingForApproval && existing.permissionRequest != nil && discovered.permissionRequest == nil)
                    || (existing.phase == .waitingForAnswer && existing.questionPrompt != nil && discovered.questionPrompt == nil)
            )
            // Rollouts do not carry the hook bridge's actionable requests.
            // Only the request lifecycle should dismiss those controls.
            if !preservesDesktopRequest {
                merged.phase = discovered.phase
                merged.summary = discovered.summary
                merged.permissionRequest = discovered.permissionRequest
                merged.questionPrompt = discovered.questionPrompt
                merged.actionableRequestAt = discovered.actionableRequestAt
                if let activity = discovered.lastActivityAt {
                    merged.lastActivityAt = max(existing.lastActivityAt ?? .distantPast, activity)
                }
                if let completion = discovered.lastCompletionAt {
                    merged.lastCompletionAt = max(existing.lastCompletionAt ?? .distantPast, completion)
                }
                let discoveredLifecycle = max(discovered.lastActivityAt ?? .distantPast, discovered.lastCompletionAt ?? .distantPast)
                let existingLifecycle = max(existing.lastActivityAt ?? .distantPast, existing.lastCompletionAt ?? .distantPast)
                if discoveredLifecycle > existingLifecycle {
                    merged.completionEvidence = discovered.completionEvidence?.preservingKnownEvidence(from: existing.completionEvidence)
                }
            }
        }

        merged.origin = existing.origin ?? discovered.origin
        merged.attachmentState = mergeAttachmentState(existing.attachmentState, discovered.attachmentState)
        if existing.tool == .codex,
           existing.jumpTarget?.terminalApp.caseInsensitiveCompare("Unknown") == .orderedSame,
           discovered.jumpTarget?.terminalApp == "Codex.app" {
            merged.jumpTarget = discovered.jumpTarget
        } else {
            merged.jumpTarget = existing.jumpTarget ?? discovered.jumpTarget
        }
        merged.codexMetadata = mergeCodexMetadata(existing.codexMetadata, discovered.codexMetadata)
        merged.codexMetadataUpdatedAt = [existing.codexMetadataUpdatedAt, discovered.codexMetadataUpdatedAt].compactMap { $0 }.max()
        merged.claudeMetadata = mergeClaudeMetadata(existing.claudeMetadata, discovered.claudeMetadata)
        merged.openCodeMetadata = mergeOpenCodeMetadata(existing.openCodeMetadata, discovered.openCodeMetadata)
        merged.cursorMetadata = mergeCursorMetadata(existing.cursorMetadata, discovered.cursorMetadata)
        merged.piMetadata = mergePiMetadata(existing.piMetadata, discovered.piMetadata)
        // Once a session is identified as a Codex.app session by any source
        // (hook or rediscovery), preserve that flag so liveness uses the
        // app-level check instead of subprocess polling.
        merged.isCodexAppSession = existing.isCodexAppSession || discovered.isCodexAppSession
        // Preserve the monitor's liveness decision. Re-reading an unchanged
        // rollout must not revive a completed, expired desktop thread.
        // Fresh activity is picked up by the next monitoring pass.

        return merged
    }

    private func mergeOpenCodeMetadata(
        _ existing: OpenCodeSessionMetadata?,
        _ discovered: OpenCodeSessionMetadata?
    ) -> OpenCodeSessionMetadata? {
        guard let existing else {
            return discovered?.isEmpty == true ? nil : discovered
        }

        guard let discovered else {
            return existing.isEmpty ? nil : existing
        }

        let merged = OpenCodeSessionMetadata(
            initialUserPrompt: existing.initialUserPrompt ?? discovered.initialUserPrompt ?? discovered.lastUserPrompt,
            lastUserPrompt: discovered.lastUserPrompt ?? existing.lastUserPrompt,
            lastAssistantMessage: discovered.lastAssistantMessage ?? existing.lastAssistantMessage,
            currentTool: discovered.currentTool ?? existing.currentTool,
            currentToolInputPreview: discovered.currentToolInputPreview ?? existing.currentToolInputPreview,
            model: discovered.model ?? existing.model
        )
        return merged.isEmpty ? nil : merged
    }

    private func mergePiMetadata(
        _ existing: PiSessionMetadata?,
        _ discovered: PiSessionMetadata?
    ) -> PiSessionMetadata? {
        guard let existing else {
            return discovered?.isEmpty == true ? nil : discovered
        }
        guard let discovered else {
            return existing.isEmpty ? nil : existing
        }
        let merged = PiSessionMetadata.merged(existing: existing, update: discovered)
        return merged.isEmpty ? nil : merged
    }

    private func mergeCursorMetadata(
        _ existing: CursorSessionMetadata?,
        _ discovered: CursorSessionMetadata?
    ) -> CursorSessionMetadata? {
        guard let existing else {
            return discovered?.isEmpty == true ? nil : discovered
        }

        guard let discovered else {
            return existing.isEmpty ? nil : existing
        }

        let merged = CursorSessionMetadata(
            conversationId: discovered.conversationId ?? existing.conversationId,
            generationId: discovered.generationId ?? existing.generationId,
            workspaceRoots: discovered.workspaceRoots ?? existing.workspaceRoots,
            initialUserPrompt: existing.initialUserPrompt ?? discovered.initialUserPrompt ?? discovered.lastUserPrompt,
            lastUserPrompt: discovered.lastUserPrompt ?? existing.lastUserPrompt,
            lastAssistantMessage: discovered.lastAssistantMessage ?? existing.lastAssistantMessage,
            currentTool: discovered.currentTool ?? existing.currentTool,
            currentToolInputPreview: discovered.currentToolInputPreview ?? existing.currentToolInputPreview,
            currentCommandPreview: discovered.currentCommandPreview ?? existing.currentCommandPreview,
            model: discovered.model ?? existing.model,
            transcriptPath: discovered.transcriptPath ?? existing.transcriptPath
        )
        return merged.isEmpty ? nil : merged
    }

    private func mergeAttachmentState(
        _ existing: SessionAttachmentState,
        _ discovered: SessionAttachmentState
    ) -> SessionAttachmentState {
        switch (existing, discovered) {
        case (.attached, _), (_, .attached):
            .attached
        case (.stale, _), (_, .stale):
            .stale
        case (.detached, .detached):
            .detached
        }
    }

    private func mergeCodexMetadata(
        _ existing: CodexSessionMetadata?,
        _ discovered: CodexSessionMetadata?
    ) -> CodexSessionMetadata? {
        let existing = existing?.sanitizedPrompts
        let discovered = discovered?.sanitizedPrompts
        guard let existing else {
            return discovered?.isEmpty == true ? nil : discovered
        }

        guard let discovered else {
            return existing.isEmpty ? nil : existing
        }

        let initialUserPrompt = existing.initialUserPrompt ?? discovered.initialUserPrompt ?? discovered.lastUserPrompt

        let merged = CodexSessionMetadata(
            transcriptPath: discovered.transcriptPath ?? existing.transcriptPath,
            initialUserPrompt: initialUserPrompt,
            lastUserPrompt: discovered.lastUserPrompt ?? existing.lastUserPrompt,
            lastAssistantMessage: discovered.lastAssistantMessage ?? existing.lastAssistantMessage,
            currentTool: discovered.currentTool ?? existing.currentTool,
            currentCommandPreview: discovered.currentCommandPreview ?? existing.currentCommandPreview
        )
        return merged.isEmpty ? nil : merged
    }

    private func mergeClaudeMetadata(
        _ existing: ClaudeSessionMetadata?,
        _ discovered: ClaudeSessionMetadata?
    ) -> ClaudeSessionMetadata? {
        guard let existing else {
            return discovered?.isEmpty == true ? nil : discovered
        }

        guard let discovered else {
            return existing.isEmpty ? nil : existing
        }

        let merged = ClaudeSessionMetadata(
            transcriptPath: discovered.transcriptPath ?? existing.transcriptPath,
            initialUserPrompt: existing.initialUserPrompt ?? discovered.initialUserPrompt ?? discovered.lastUserPrompt,
            lastUserPrompt: discovered.lastUserPrompt ?? existing.lastUserPrompt,
            lastAssistantMessage: discovered.lastAssistantMessage ?? existing.lastAssistantMessage,
            currentTool: discovered.currentTool ?? existing.currentTool,
            currentToolInputPreview: discovered.currentToolInputPreview ?? existing.currentToolInputPreview,
            model: discovered.model ?? existing.model,
            startupSource: discovered.startupSource ?? existing.startupSource,
            permissionMode: discovered.permissionMode ?? existing.permissionMode,
            agentID: discovered.agentID ?? existing.agentID,
            agentType: discovered.agentType ?? existing.agentType,
            worktreeBranch: discovered.worktreeBranch ?? existing.worktreeBranch,
            activeSubagents: existing.activeSubagents.isEmpty ? discovered.activeSubagents : existing.activeSubagents
        )
        return merged.isEmpty ? nil : merged
    }

    @ObservationIgnored
    private var lastCodexAppRescanDate: Date = .distantPast

    @ObservationIgnored
    private var lastCodexAppReconcileDate: Date = .distantPast

    // MARK: - Rollout tracking

    /// Periodic Codex.app maintenance: reconcile archived/stalled sessions and
    /// re-scan rollouts. Throttled internally; safe to call from the 2s monitor loop.
    func maintainCodexAppSessionsIfNeeded() {
        reconcileStalledCodexAppSessionsIfNeeded()
        rediscoverCodexAppSessionsIfNeeded()
    }

    func refreshCodexRolloutTracking() {
        reconcileStalledCodexAppSessionsIfNeeded()

        let targets = state.sessions.compactMap { session -> CodexRolloutWatchTarget? in
            guard session.tool == .codex,
                  !session.isSessionEnded,
                  let transcriptPath = session.codexMetadata?.transcriptPath,
                  !transcriptPath.isEmpty else {
                return nil
            }

            return CodexRolloutWatchTarget(
                sessionID: session.id,
                transcriptPath: transcriptPath
            )
        }

        codexRolloutWatcher.sync(targets: targets)
    }

    private func reconcileStalledCodexAppSessionsIfNeeded() {
        let now = Date.now
        guard now.timeIntervalSince(lastCodexAppReconcileDate) >= 15 else { return }
        lastCodexAppReconcileDate = now

        let archivedSessionIDs = CodexArchivedSessionIndex.archivedSessionIDs()
        for event in CodexAppSessionReconciler.reconciliationEvents(
            for: state.sessions,
            archivedSessionIDs: archivedSessionIDs,
            now: now
        ) {
            onAgentEvent?(event)
        }
    }

    // MARK: - Codex.app periodic re-discovery

    /// Re-scan `~/.codex/sessions/` for rollout files not yet tracked.
    /// Called periodically when Codex.app is running as a fallback when
    /// the app-server connection is unavailable.  Throttled to at most
    /// once per 10 seconds.
    func rediscoverCodexAppSessionsIfNeeded() {
        let now = Date.now
        guard now.timeIntervalSince(lastCodexAppRescanDate) >= 10 else { return }
        lastCodexAppRescanDate = now

        let discovery = codexRolloutDiscovery
        Task.detached(priority: .utility) { [weak self] in
            let discovered = discovery.discoverRecentSessions()
            guard !discovered.isEmpty else { return }
            await MainActor.run { [weak self] in
                self?.applyCodexAppRediscovery(discovered)
            }
        }
    }

    private func applyCodexAppRediscovery(_ records: [CodexTrackedSessionRecord]) {
        let existingCodexSessions = state.sessions.filter { $0.tool == .codex }
        let existingIDs = Set(existingCodexSessions.map(\.id))
        let recordsToMerge = codexAppRediscoveryRecords(
            from: records,
            existingSessions: state.sessions
        )
        guard !recordsToMerge.isEmpty else { return }

        let discoveredSessions = recordsToMerge.map { record -> AgentSession in
            var session = record.session
            if session.isCodexAppSession {
                session.isProcessAlive = true
            }
            return session
        }

        let merged = mergeDiscoveredSessions(discoveredSessions)
        state = SessionState(sessions: merged)
        refreshCodexRolloutTracking()
        scheduleCodexSessionPersistence()
        let newCount = recordsToMerge.count { !existingIDs.contains($0.sessionID) }
        let upgradedCount = recordsToMerge.count - newCount
        if newCount > 0 {
            onStatusMessage?("Discovered \(newCount) new Codex session(s) via rollout re-scan.")
        } else if upgradedCount > 0 {
            onStatusMessage?("Identified \(upgradedCount) Codex.app session(s) via rollout re-scan.")
        }
    }

    func codexAppRediscoveryRecords(
        from records: [CodexTrackedSessionRecord],
        existingSessions: [AgentSession]
    ) -> [CodexTrackedSessionRecord] {
        let existingCodexIDs = Set(existingSessions.lazy.filter { $0.tool == .codex }.map(\.id))
        let existingPaths = Set(existingSessions.compactMap(\.codexMetadata?.transcriptPath))

        return records.filter { record in
            guard record.jumpTarget?.terminalApp == "Codex.app" else { return false }
            if existingCodexIDs.contains(record.sessionID) {
                return true
            }
            return (record.codexMetadata?.transcriptPath).map { !existingPaths.contains($0) } ?? true
        }
    }

    // MARK: - Persistence scheduling

    private static func persistenceTask(
        operation: @escaping @Sendable () throws -> Void
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            do {
                try await Task.sleep(for: .milliseconds(250))
                try Task.checkCancellation()
                try operation()
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    func scheduleCodexSessionPersistence() {
        guard persistenceEnabled else { return }
        codexSessionPersistenceTask?.cancel()

        let records = state.sessions
            .filter { $0.isTrackedLiveCodexSession && $0.updatedAt >= Date.now.addingTimeInterval(-86_400) }
            .map(CodexTrackedSessionRecord.init(session:))
        let store = codexSessionStore

        codexSessionPersistenceTask = Self.persistenceTask {
            try store.save(records)
        }
    }

    func scheduleClaudeSessionPersistence() {
        guard persistenceEnabled else { return }
        claudeSessionPersistenceTask?.cancel()

        let prefix = syntheticClaudeSessionPrefix
        let records = state.sessions
            .filter {
                $0.tool == .claudeCode
                    && $0.isTrackedLiveSession
                    && (prefix.isEmpty || !$0.id.hasPrefix(prefix))
                    && $0.updatedAt >= Date.now.addingTimeInterval(-86_400)
                    && ($0.jumpTarget != nil || $0.claudeMetadata?.transcriptPath != nil)
            }
            .map(ClaudeTrackedSessionRecord.init(session:))
        let registry = claudeSessionRegistry

        claudeSessionPersistenceTask = Self.persistenceTask {
            try registry.save(records)
        }
    }

    func scheduleOpenCodeSessionPersistence() {
        guard persistenceEnabled else { return }
        openCodeSessionPersistenceTask?.cancel()

        let records = state.sessions
            .filter {
                $0.tool == .openCode
                    && $0.isTrackedLiveSession
                    && $0.updatedAt >= Date.now.addingTimeInterval(-86_400)
            }
            .map(OpenCodeTrackedSessionRecord.init(session:))
        let registry = openCodeSessionRegistry

        openCodeSessionPersistenceTask = Self.persistenceTask {
            try registry.save(records)
        }
    }

    func scheduleCursorSessionPersistence() {
        guard persistenceEnabled else { return }
        cursorSessionPersistenceTask?.cancel()

        let records = state.sessions
            .filter {
                $0.tool == .cursor
                    && $0.isTrackedLiveSession
                    && $0.updatedAt >= Date.now.addingTimeInterval(-86_400)
                    && ($0.jumpTarget != nil || $0.cursorMetadata?.conversationId != nil)
            }
            .map(CursorTrackedSessionRecord.init(session:))
        let registry = cursorSessionRegistry

        cursorSessionPersistenceTask = Self.persistenceTask {
            try registry.save(records)
        }
    }

    func schedulePiSessionPersistence() {
        guard persistenceEnabled else { return }
        piSessionPersistenceTask?.cancel()
        let records = state.sessions
            .filter {
                ($0.tool == .pi || $0.tool == .ohMyPi)
                    && $0.isTrackedLiveSession
                    && !$0.isSessionEnded
                    && $0.updatedAt >= Date.now.addingTimeInterval(-86_400)
            }
            .map(PiTrackedSessionRecord.init(session:))
        let registry = piSessionRegistry
        piSessionPersistenceTask = Self.persistenceTask {
            try registry.save(records)
        }
    }

    func scheduleAntigravitySessionPersistence() {
        guard persistenceEnabled else { return }
        guard isAntigravityRegistryLoaded else { return }
        antigravitySessionPersistenceTask?.cancel()
        let sessions = AntigravitySessionRegistry.recentSessions(in: state.sessions)
        let registry = antigravitySessionRegistry
        antigravitySessionPersistenceTask = Self.persistenceTask {
            try registry.save(sessions)
        }
    }
}
