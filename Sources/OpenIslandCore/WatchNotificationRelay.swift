import Foundation
import os

/// Monitors AppModel state changes and relays relevant events to the WatchHTTPEndpoint as SSE pushes.
/// Also handles resolution callbacks from the Watch/iPhone back to the bridge.
public final class WatchNotificationRelay: @unchecked Sendable {
    private static let logger = Logger(subsystem: "app.openisland", category: "WatchNotificationRelay")

    public let endpoint: WatchHTTPEndpoint

    /// Carries the identity shown on the Watch through asynchronous app dispatch.
    public var onResolvePermission: (@Sendable (_ sessionID: String, _ requestID: UUID, _ approved: Bool) -> Void)?

    public var onAnswerQuestion: (@Sendable (_ sessionID: String, _ requestID: UUID, _ answer: String) -> Void)?

    /// Provider for looking up session by ID (needed to map requestID → sessionID).
    public var sessionLookup: (@Sendable (_ requestID: String) -> (sessionID: String, kind: PendingRequestKind)?)?

    public enum PendingRequestKind: Sendable {
        case permission
        case question
    }

    // Maps requestID → (sessionID, kind) for pending requests
    private let queue = DispatchQueue(label: "app.openisland.watch.relay")
    private var pendingRequests: [String: (sessionID: String, kind: PendingRequestKind)] = [:]
    private var deliveredRequestIDs = Set<String>()
    private struct CompletionDelivery {
        let timestamp: Date
        let antigravityCompletedAt: Date?
        let codexTurnID: String?
    }
    private var completionDeliveries: [String: CompletionDelivery] = [:]
    private let eventSink: @Sendable (WatchSSEEvent) -> Void
    private let deliverySink: @Sendable (WatchSSEEvent, @escaping @Sendable () -> Bool) -> Void

    public init(
        endpoint: WatchHTTPEndpoint = WatchHTTPEndpoint(),
        eventSink: (@Sendable (WatchSSEEvent) -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.eventSink = eventSink ?? { endpoint.pushEvent($0) }
        if let eventSink {
            self.deliverySink = { event, admission in
                if admission() { eventSink(event) }
            }
        } else {
            self.deliverySink = { event, admission in endpoint.pushEvent(event, admitting: admission) }
        }
        setupResolutionHandler()
    }

    // MARK: - Event Notification

    /// Retires one correlated request even when its lifecycle event is stale.
    /// Other requests in the session may belong to a newer turn.
    public func resolvePendingRequest(sessionID: String, requestID: UUID) {
        let key = requestID.uuidString
        let removed = queue.sync {
            guard pendingRequests[key]?.sessionID == sessionID else { return false }
            pendingRequests.removeValue(forKey: key)
            return true
        }
        guard removed else { return }
        eventSink(.actionableStateResolved(WatchResolvedEvent(requestID: key, sessionID: sessionID)))
    }

    /// A transcript completion can arrive after a receipt-timed app-server
    /// completion. It may still be this turn's first Watch notification even
    /// though it must not replace the newer local state.
    public func notifyLateCompletion(_ payload: SessionCompleted, session: AgentSession?) {
        // Rejected action resolutions retire their exact request separately.
        // They are not evidence that the currently observed turn completed.
        guard payload.resolvedRequestID == nil,
              let session, !session.phase.requiresAttention, !session.isSessionEnded,
              session.actionableRequestID == nil else { return }
        if let currentTurn = session.completionEvidence?.codexTurnID, let completedTurn = payload.codexTurnID {
            guard currentTurn == completedTurn else { return }
        } else {
            guard let activityAt = productionActivity(in: session),
                  (payload.codexTurnCompletedAt ?? payload.timestamp) >= activityAt else { return }
        }
        notifyEvent(.sessionCompleted(payload), session: session)
    }

    /// Called by AppModel after applying a tracked event. Filters for events that should
    /// be pushed to the Watch and constructs the appropriate SSE event.
    public func notifyEvent(_ event: AgentEvent, session: AgentSession?) {
        switch event.originalEvent {
        case let .permissionRequested(payload):
            guard let session else { return }
            let requestID = payload.request.id.uuidString
            guard trackPendingRequest(requestID: requestID, sessionID: payload.sessionID, kind: .permission) else { return }

            let sseEvent = WatchSSEEvent.permissionRequested(WatchPermissionEvent(
                sessionID: payload.sessionID,
                agentTool: session.tool.displayName,
                title: payload.request.title,
                summary: payload.request.summary,
                workingDirectory: session.jumpTarget?.workingDirectory,
                primaryAction: payload.request.primaryActionTitle,
                secondaryAction: payload.request.secondaryActionTitle,
                requestID: requestID
            ))
            deliverySink(sseEvent) { [weak self] in
                self?.admitRequestDelivery(requestID: requestID, sessionID: payload.sessionID) ?? false
            }

        case let .questionAsked(payload):
            guard let session else { return }
            let requestID = payload.prompt.id.uuidString
            guard trackPendingRequest(requestID: requestID, sessionID: payload.sessionID, kind: .question) else { return }

            let sseEvent = WatchSSEEvent.questionAsked(WatchQuestionEvent(
                sessionID: payload.sessionID,
                agentTool: session.tool.displayName,
                title: payload.prompt.title,
                options: payload.prompt.options,
                requestID: requestID
            ))
            deliverySink(sseEvent) { [weak self] in
                self?.admitRequestDelivery(requestID: requestID, sessionID: payload.sessionID) ?? false
            }

        case let .sessionCompleted(payload):
            if payload.resolvedRequestID != nil {
                resolvePendingRequests(sessionID: payload.sessionID)
                return
            }
            guard let session else { return }
            if let completedTurn = payload.codexTurnID, let currentTurn = session.completionEvidence?.codexTurnID,
               completedTurn != currentTurn { return }
            resolvePendingRequests(sessionID: payload.sessionID)
            // A locally completed phase does not mean a completion was sent
            // to the Watch. Deduplicate using this relay's delivery history.
            let sseEvent = WatchSSEEvent.sessionCompleted(WatchCompletionEvent(
                sessionID: payload.sessionID, agentTool: session.tool.displayName, summary: payload.summary
            ))
            deliverySink(sseEvent) { [weak self] in
                self?.admitCompletionDelivery(payload, session: session) ?? false
            }

        case let .actionableStateResolved(payload):
            resolvePendingRequests(sessionID: payload.sessionID)

        case let .activityUpdated(payload):
            if payload.resolvedRequestID != nil {
                resolvePendingRequests(sessionID: payload.sessionID)
            }

        default:
            break
        }
    }

    // MARK: - Lifecycle

    public func start() {
        endpoint.start()
    }

    public func stop() {
        endpoint.stop()
    }

    // MARK: - Private

    private func productionActivity(in session: AgentSession) -> Date? {
        if let evidence = session.completionEvidence {
            return evidence.activity.map { Date(timeIntervalSince1970: $0) }
        }
        return session.lastActivityAt
    }

    private func admitCompletionDelivery(_ payload: SessionCompleted, session: AgentSession) -> Bool {
        queue.sync {
            let turnCompletion = payload.antigravityMetadata?.turn?.completedAt
            let completedAt = payload.codexTurnCompletedAt ?? payload.timestamp
            let evidence = session.completionEvidence
            let attributedAt = [evidence?.codexTurnActivityAt, evidence?.codexTurnStartedAt, evidence?.codexTurnCompletedAt]
                .compactMap { $0 }.max() ?? -.infinity
            let hasUnidentifiedActivity = (evidence?.activity ?? -.infinity) > attributedAt
            // An unlabelled request after the last attributed activity may
            // belong to a later turn whose boundary has not arrived yet.
            let turnID = payload.codexTurnID ?? (hasUnidentifiedActivity ? nil : evidence?.codexTurnID)
            if let previous = completionDeliveries[payload.sessionID] {
                if let turnID, turnID == previous.codexTurnID { return false }
                let matchesCurrentTurn = turnID != nil && turnID == session.completionEvidence?.codexTurnID
                let identifiesDifferentTurn = matchesCurrentTurn && previous.codexTurnID != nil
                    && turnID != previous.codexTurnID
                // Only two known, different IDs can override completion
                // ordering. A receipt-timed start may be delayed for the
                // same turn as a previously unidentified completion.
                guard identifiesDifferentTurn || completedAt > previous.timestamp else { return false }
                let hasObservedStart = matchesCurrentTurn
                    && (session.completionEvidence?.codexTurnStartedAt ?? -.infinity) > previous.timestamp.timeIntervalSince1970
                let hasNewActivity = (productionActivity(in: session) ?? .distantPast) > previous.timestamp
                let hasNewAntigravityTurn = session.tool == .antigravity
                    && (turnCompletion ?? .distantPast) > (previous.antigravityCompletedAt ?? .distantPast)
                guard identifiesDifferentTurn || hasObservedStart || hasNewActivity || hasNewAntigravityTurn else { return false }
            }
            completionDeliveries[payload.sessionID] = CompletionDelivery(
                timestamp: completedAt, antigravityCompletedAt: turnCompletion, codexTurnID: turnID
            )
            return true
        }
    }

    private func resolvePendingRequests(sessionID: String) {
        for requestID in removeAllPendingRequests(forSession: sessionID) {
            eventSink(.actionableStateResolved(WatchResolvedEvent(
                requestID: requestID, sessionID: sessionID
            )))
        }
    }

    private func trackPendingRequest(requestID: String, sessionID: String, kind: PendingRequestKind) -> Bool {
        queue.sync {
            if let existing = pendingRequests[requestID] { return existing.sessionID == sessionID }
            guard !deliveredRequestIDs.contains(requestID) else { return false }
            pendingRequests[requestID] = (sessionID: sessionID, kind: kind)
            return true
        }
    }

    private func admitRequestDelivery(requestID: String, sessionID: String) -> Bool {
        queue.sync {
            guard pendingRequests[requestID]?.sessionID == sessionID,
                  !deliveredRequestIDs.contains(requestID) else { return false }
            deliveredRequestIDs.insert(requestID)
            return true
        }
    }

    private func lookupPendingRequest(requestID: String) -> (sessionID: String, kind: PendingRequestKind)? {
        queue.sync {
            pendingRequests[requestID]
        }
    }

    /// Removes every pending request belonging to a session and returns
    /// the cleared requestIDs in the order they were originally inserted
    /// (best effort — `Dictionary` iteration order is undefined, so callers
    /// must not rely on order for correctness).
    private func removeAllPendingRequests(forSession sessionID: String) -> [String] {
        queue.sync {
            let matchingKeys = pendingRequests.compactMap { key, value in
                value.sessionID == sessionID ? key : nil
            }
            for key in matchingKeys {
                pendingRequests.removeValue(forKey: key)
            }
            return matchingKeys
        }
    }

    /// Test-only accessor for verifying pending-request cleanup.
    func pendingRequestCountForTests(sessionID: String? = nil) -> Int {
        queue.sync {
            guard let sessionID else { return pendingRequests.count }
            return pendingRequests.values.filter { $0.sessionID == sessionID }.count
        }
    }

    private func setupResolutionHandler() {
        endpoint.onResolution = { [weak self] resolution in
            guard let self else { return }

            guard let requestID = UUID(uuidString: resolution.requestID),
                  let pending = self.lookupPendingRequest(requestID: resolution.requestID)
                    ?? self.sessionLookup?(resolution.requestID) else {
                Self.logger.warning("Resolution for unknown requestID: \(resolution.requestID)")
                return
            }

            switch pending.kind {
            case .permission:
                let approved = resolution.action.lowercased() == "allow"
                Self.logger.info("Resolving permission for session \(pending.sessionID): \(resolution.action)")
                self.onResolvePermission?(pending.sessionID, requestID, approved)

            case .question:
                Self.logger.info("Answering question for session \(pending.sessionID): \(resolution.action)")
                self.onAnswerQuestion?(pending.sessionID, requestID, resolution.action)
            }
        }
    }
}
