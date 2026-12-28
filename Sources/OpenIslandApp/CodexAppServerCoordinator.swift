import AppKit
import Foundation
import OpenIslandCore

/// Manages the lifecycle of the Codex app-server connection.
///
/// Automatically starts the app-server subprocess when Codex.app is
/// detected, and tears it down when the app quits.  Converts incoming
/// app-server notifications into `AgentEvent`s that flow through the
/// standard `SessionState` reducer.
@Observable
@MainActor
final class CodexAppServerCoordinator {
    @ObservationIgnored
    private var client: CodexAppServerClient?

    @ObservationIgnored
    private var connectTask: Task<Void, Never>?

    @ObservationIgnored
    private var connectionGeneration = UUID()

    @ObservationIgnored
    private var retryAfter: ContinuousClock.Instant?

    func canAttemptConnection(at now: ContinuousClock.Instant = .now) -> Bool {
        !isConnected && connectTask == nil && retryAfter.map { now >= $0 } != false
    }

    func deferConnectionRetry(at now: ContinuousClock.Instant = .now) {
        retryAfter = now.advanced(by: .seconds(5))
    }

    @ObservationIgnored
    private var isSynchronizingThreads = false

    @ObservationIgnored
    private var synchronizationStartedAt: Date?

    @ObservationIgnored
    private var deferredNotifications: [DeferredNotification] = []

    private typealias DeferredNotification = (notification: CodexAppServerNotification, receivedAt: Date, requestID: UUID?)
    @ObservationIgnored private var awaitingThreadListing = false
    @ObservationIgnored private var uncreatedSessionNotifications: [String: [DeferredNotification]] = [:]
    @ObservationIgnored private var uncreatedNotificationCount = 0
    private static let notificationLimit = 1024

    @ObservationIgnored private var synchronizationGeneration = UUID()
    @ObservationIgnored private var synchronizationDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var synchronizationTimer: Task<Void, Never>?
    @ObservationIgnored var synchronizationNow: () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored var synchronizationSleep: @Sendable (ContinuousClock.Instant) async throws -> Void = {
        try await ContinuousClock().sleep(until: $0)
    }

    /// Callback to emit AgentEvents into AppModel.
    @ObservationIgnored
    var onEvent: ((AgentEvent) -> Void)?

    @ObservationIgnored
    var onTurnIdentified: ((_ sessionID: String, _ turnID: String, _ expectedSession: AgentSession?) -> Void)?

    /// Callback to log status messages.
    @ObservationIgnored
    var onStatusMessage: ((String) -> Void)?

    /// Current state owns hook request identities and session discovery.
    @ObservationIgnored
    var sessionLookup: ((String) -> AgentSession?)?

    private(set) var isConnected = false

    // MARK: - Public API

    /// Ensure a connection exists.  Called from the monitoring loop when
    /// Codex.app is detected as running.  Idempotent — does nothing if
    /// already connected or a connection attempt is in progress.
    func ensureConnected() {
        guard canAttemptConnection() else { return }

        // Resolve the Codex.app bundle location dynamically — users may
        // have installed Codex outside `/Applications` (e.g. ~/Applications).
        guard let bundleURL = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: "com.openai.codex"
        ) else {
            return
        }
        guard let executableURL = CodexAppServerClient.executableURL(in: bundleURL) else {
            return
        }
        let codexPath = executableURL.path
        let generation = UUID()
        connectionGeneration = generation

        connectTask = Task { [weak self] in
            guard let self, self.connectionGeneration == generation, !Task.isCancelled else { return }
            self.beginThreadSynchronization()
            defer {
                if self.connectionGeneration == generation {
                    self.finishThreadSynchronization()
                    self.connectTask = nil
                }
            }
            let newClient = CodexAppServerClient(codexPath: codexPath)
            do {
                newClient.onNotification = { [weak self] notification in
                    Task { @MainActor [weak self] in
                        guard let self, self.connectionGeneration == generation else { return }
                        self.handleNotification(notification)
                    }
                }
                try await newClient.start()
                guard self.connectionGeneration == generation, !Task.isCancelled else {
                    newClient.stop()
                    return
                }

                self.client = newClient
                self.isConnected = true

                self.onStatusMessage?("Connected to Codex app-server.")

                // Fetch currently loaded threads and create sessions.
                try await self.syncLoadedThreads()
                guard self.connectionGeneration == generation, !Task.isCancelled else { return }
                self.retryAfter = nil
            } catch {
                // An established connection may have buffered valid events
                // from other threads. Apply them before scheduling recovery.
                if self.connectionGeneration == generation, self.isConnected, !Task.isCancelled {
                    self.finishThreadSynchronization()
                }
                newClient.stop()
                guard self.connectionGeneration == generation else { return }
                self.synchronizationTimer?.cancel()
                self.synchronizationTimer = nil
                self.synchronizationDeadline = nil
                self.synchronizationGeneration = UUID()
                self.deferredNotifications.removeAll()
                self.clearUncreatedNotifications()
                self.isSynchronizingThreads = false
                self.synchronizationStartedAt = nil
                self.connectionGeneration = UUID()
                self.connectTask = nil
                self.client = nil
                self.isConnected = false
                self.deferConnectionRetry()
                self.onStatusMessage?("Failed to connect to Codex app-server: \(error.localizedDescription)")
            }
        }
    }

    /// Disconnect and clean up.  Called when Codex.app is no longer running.
    func disconnect() {
        connectionGeneration = UUID()
        synchronizationGeneration = UUID()
        synchronizationTimer?.cancel()
        synchronizationTimer = nil
        synchronizationDeadline = nil
        retryAfter = nil
        deferredNotifications.removeAll()
        clearUncreatedNotifications()
        isSynchronizingThreads = false
        synchronizationStartedAt = nil
        connectTask?.cancel()
        connectTask = nil
        client?.stop()
        client = nil
        isConnected = false
    }

    // MARK: - Thread sync

    private func syncLoadedThreads() async throws {
        guard let client else { return }
        let generation = connectionGeneration
        let threads = try await client.listLoadedThreads()
        guard generation == connectionGeneration, !Task.isCancelled else { return }
        applyLoadedThreads(threads)
        for thread in threads where !thread.ephemeral {
            guard !Task.isCancelled, isSynchronizingThreads, let deadline = synchronizationDeadline,
                  synchronizationNow() < deadline else { break }
            try await identifyLatestTurn(threadID: thread.id) { try await client.latestTurn(threadID: thread.id, deadline: deadline) }
        }
    }

    func applyLoadedThreads(_ threads: [CodexThread]) {
        var created = 0
        for thread in threads where !thread.ephemeral {
            // Preserve existing sessions: re-emitting sessionStarted
            // rebuilds the AgentSession and would wipe richer state
            // already accumulated from hooks or rediscovery.
            guard !Task.isCancelled else { return }
            if sessionLookup?(thread.id) == nil {
                emitSessionStarted(from: thread, at: synchronizationStartedAt ?? .now)
                created += 1
            }
            flushUncreatedNotifications(for: thread.id)
        }
        clearUncreatedNotifications()
        if !isSynchronizingThreads { synchronizationStartedAt = nil }
        if created > 0 {
            onStatusMessage?("Synced \(created) new Codex thread(s) from app-server.")
        }
    }

    // MARK: - Notification handling

    func identifyLatestTurn(threadID: String, read: () async throws -> CodexTurn?) async throws {
        let generation = connectionGeneration
        let synchronization = synchronizationGeneration
        let previousSession = sessionLookup?(threadID)
        let turn: CodexTurn?
        do { turn = try await read() }
        catch {
            guard generation == connectionGeneration, !Task.isCancelled else { return }
            switch error {
            case CodexAppServerError.disconnected, CodexAppServerError.notConnected: throw error
            default:
                onStatusMessage?("Could not read Codex turn for \(threadID): \(error.localizedDescription)")
                return
            }
        }
        expireSynchronizationIfNeeded()
        if let turn, !Task.isCancelled, generation == connectionGeneration,
           synchronization == synchronizationGeneration {
            onTurnIdentified?(threadID, turn.id, previousSession)
        }
    }

    func beginThreadSynchronization(at timestamp: Date = .now) {
        synchronizationTimer?.cancel()
        synchronizationGeneration = UUID()
        let generation = synchronizationGeneration
        let deadline = synchronizationNow().advanced(by: .seconds(5))
        synchronizationDeadline = deadline
        isSynchronizingThreads = true
        awaitingThreadListing = true
        synchronizationStartedAt = timestamp
        let sleep = synchronizationSleep
        synchronizationTimer = Task { [weak self] in
            do { try await sleep(deadline) } catch { return }
            guard !Task.isCancelled, let self, self.synchronizationGeneration == generation else { return }
            self.expireSynchronizationIfNeeded()
        }
    }

    func expireSynchronizationIfNeeded() {
        if let deadline = synchronizationDeadline, synchronizationNow() >= deadline {
            finishThreadSynchronization()
        }
    }

    func finishThreadSynchronization() {
        guard isSynchronizingThreads else { return }
        synchronizationGeneration = UUID()
        synchronizationDeadline = nil
        synchronizationTimer?.cancel()
        synchronizationTimer = nil
        isSynchronizingThreads = false
        if !awaitingThreadListing { synchronizationStartedAt = nil }
        let notifications = deferredNotifications
        deferredNotifications.removeAll()
        let generation = connectionGeneration
        for entry in notifications {
            guard generation == connectionGeneration else { break }
            applyDeferredNotification(entry)
        }
    }

    private func applyDeferredNotification(_ entry: DeferredNotification) {
        if let id = notificationSessionID(entry.notification),
           let session = sessionLookup?(id),
           let requestID = session.actionableRequestID,
           !session.actionableRequestIsStatusPlaceholder,
           requestID != entry.requestID,
           isDestructive(entry.notification) { return }
        handleNotification(entry.notification, at: entry.receivedAt)
    }

    private func clearUncreatedNotifications() {
        awaitingThreadListing = false
        uncreatedSessionNotifications.removeAll()
        uncreatedNotificationCount = 0
    }

    private func flushUncreatedNotifications(for id: String) {
        guard sessionLookup?(id) != nil,
              let entries = uncreatedSessionNotifications.removeValue(forKey: id) else { return }
        uncreatedNotificationCount -= entries.count
        let generation = connectionGeneration
        for entry in entries {
            guard generation == connectionGeneration else { break }
            applyDeferredNotification(entry)
        }
    }

    private func hasNotificationCapacity() -> Bool {
        guard deferredNotifications.count + uncreatedNotificationCount < Self.notificationLimit else {
            disconnect()
            deferConnectionRetry()
            onStatusMessage?("Codex startup notification limit exceeded. Reconnecting.")
            return false
        }
        return true
    }

    private func notificationSessionID(_ notification: CodexAppServerNotification) -> String? {
        switch notification {
        case let .threadStarted(thread): return thread.id
        case let .threadStatusChanged(id, _), let .threadClosed(id), let .threadNameUpdated(id, _),
             let .turnStarted(id, _), let .turnCompleted(id, _): return id
        case .unknown: return nil
        }
    }

    private func isDestructive(_ notification: CodexAppServerNotification) -> Bool {
        switch notification {
        case .threadClosed, .turnCompleted: return true
        case let .threadStatusChanged(_, status): return status.type == .idle || status.type == .systemError
        default: return false
        }
    }

    func handleNotification(_ notification: CodexAppServerNotification, at timestamp: Date = .now) {
        expireSynchronizationIfNeeded()
        // Ignored item-level notifications can be frequent during startup.
        // Only retain notifications that this coordinator will apply.
        switch notification {
        case .unknown, .threadNameUpdated: return
        default: break
        }
        if isSynchronizingThreads {
            guard hasNotificationCapacity() else { return }
            let requestID = notificationSessionID(notification).flatMap { sessionLookup?($0)?.actionableRequestID }
            deferredNotifications.append((notification, timestamp, requestID))
            return
        }
        // Known sessions are released at the deadline. Unknown sessions need
        // their listing snapshot before the reducer can consume observations.
        if let id = notificationSessionID(notification) {
            if case .threadStarted = notification {} else if awaitingThreadListing, sessionLookup?(id) == nil {
                guard hasNotificationCapacity() else { return }
                uncreatedSessionNotifications[id, default: []].append((notification, timestamp, nil))
                uncreatedNotificationCount += 1
                return
            }
            flushUncreatedNotifications(for: id)
        }
        switch notification {
        case .threadStarted(let thread):
            guard !thread.ephemeral else { return }
            guard sessionLookup?(thread.id) == nil else { return }
            emitSessionStarted(from: thread, at: timestamp)
            flushUncreatedNotifications(for: thread.id)

        case .threadStatusChanged(let threadId, let status):
            for event in CodexAppServerStatusReducer.events(
                threadID: threadId, status: status, session: sessionLookup?(threadId), at: timestamp
            ) {
                onEvent?(event)
            }

        case .threadClosed(let threadId):
            onEvent?(.sessionCompleted(
                SessionCompleted(
                    sessionID: threadId,
                    summary: "Codex thread closed.",
                    timestamp: timestamp,
                    isSessionEnd: true
                )
            ))

        case .threadNameUpdated:
            // Title updates don't have a dedicated AgentEvent and we can't
            // safely overwrite phase/summary here (would clobber running or
            // waiting-for-approval state).  Skip for now — the title is
            // populated at sessionStarted time which is usually enough.
            break

        case .turnStarted(let threadId, let turn):
            for event in CodexAppServerStatusReducer.resumedEvents(threadID: threadId, session: sessionLookup?(threadId), at: timestamp, turnID: turn.id) {
                onEvent?(event)
            }

        case .turnCompleted(let threadId, let turn):
            // A turn completing doesn't end the thread — the user can send
            // another message.  Use activityUpdated(phase: .completed) so the
            // session stays visible as "Completed" rather than being torn
            // down.  `thread/closed` is the authoritative end signal.
            let summary: String
            switch turn.status {
            case .completed: summary = "Turn completed."
            case .interrupted: summary = "Turn interrupted."
            case .failed: summary = "Turn failed."
            case .inProgress: summary = "Turn in progress."
            }
            onEvent?(.activityUpdated(
                SessionActivityUpdated(
                    sessionID: threadId,
                    summary: summary,
                    phase: .completed,
                    timestamp: timestamp,
                    isStatusObservation: true,
                    codexTurnID: turn.id
                )
            ))

        case .unknown:
            break
        }
    }

    // MARK: - Helpers

    private func emitSessionStarted(from thread: CodexThread, at timestamp: Date = .now) {
        let workspaceName = URL(fileURLWithPath: thread.cwd).lastPathComponent
        let title = thread.name ?? workspaceName
        let summary = thread.preview.isEmpty ? "Codex session." : String(thread.preview.prefix(120))

        let phase: SessionPhase
        switch thread.status.type {
        case .active: phase = .running
        case .idle: phase = .completed
        case .notLoaded, .systemError: phase = .completed
        }

        onEvent?(.sessionStarted(
            SessionStarted(
                sessionID: thread.id,
                title: title,
                tool: .codex,
                origin: .live,
                initialPhase: phase,
                summary: summary,
                timestamp: timestamp,
                jumpTarget: JumpTarget(
                    terminalApp: "Codex.app",
                    workspaceName: workspaceName,
                    paneTitle: title,
                    workingDirectory: thread.cwd,
                    codexThreadID: thread.id
                ),
                codexMetadata: CodexSessionMetadata(
                    transcriptPath: thread.path,
                    initialUserPrompt: thread.preview.isEmpty ? nil : thread.preview
                )
            )
        ))
    }
}
