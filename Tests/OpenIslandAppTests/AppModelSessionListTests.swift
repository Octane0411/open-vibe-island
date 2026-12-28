import Foundation
import Testing
@testable import OpenIslandApp
import OpenIslandCore

@MainActor
@Suite(.serialized)
struct AppModelSessionListTests {
    @Test
    func replayedQuestionDoesNotReopenOrReviveDismissedSession() {
        let model = AppModel(sessionPersistenceEnabled: false)
        model.suppressFrontmostNotifications = false
        let now = Date.now
        var session = AgentSession(id: "dismissed-replay", title: "Dismissed", tool: .hermes,
                                   phase: .completed, summary: "Dismissed", updatedAt: now)
        session.isSessionEnded = true
        session.isProcessAlive = false
        model.state = SessionState(sessions: [session])
        model.applyTrackedEvent(.replayed(.questionAsked(QuestionAsked(
            sessionID: session.id, prompt: QuestionPrompt(title: "Old", options: ["Yes"]),
            timestamp: now.addingTimeInterval(-1)
        ))))
        #expect(model.state.session(id: session.id) == session)
        #expect(model.notchStatus == .closed)
    }

    @Test
    func delayedRolloutReplyReachesAppWithoutRepeatingCompletionNotification() {
        let model = AppModel(sessionPersistenceEnabled: false)
        model.suppressFrontmostNotifications = false
        let now = Date.now
        model.state = SessionState(sessions: [AgentSession(
            id: "delayed-rollout", title: "Codex", tool: .codex, phase: .completed,
            summary: "Turn completed.", updatedAt: now
        )])
        for event in CodexRolloutReducer.events(
            from: nil, to: CodexRolloutSnapshot(
                summary: "Final reply", phase: .completed, updatedAt: now.addingTimeInterval(-1),
                lastAssistantMessage: "Final reply", isCompleted: true
            ), sessionID: "delayed-rollout", transcriptPath: "/tmp/rollout.jsonl"
        ) {
            model.applyTrackedEvent(event, ingress: .rollout)
        }
        #expect(model.state.session(id: "delayed-rollout")?.codexMetadata?.lastAssistantMessage == "Final reply")
        #expect(model.state.session(id: "delayed-rollout")?.phase == .completed)
        #expect(model.notchStatus == .closed)
    }

    @Test
    func discoveryAdoptsLifecycleClocksAlongsideItsPhase() throws {
        let model = AppModel(sessionPersistenceEnabled: false)
        let now = Date(timeIntervalSince1970: 10_000)
        model.state = SessionState(sessions: [AgentSession(
            id: "discovered-clock", title: "Old", tool: .codex, phase: .completed,
            summary: "Old", updatedAt: now
        )])
        let discovered = AgentSession(
            id: "discovered-clock", title: "New", tool: .codex, phase: .running,
            summary: "New", updatedAt: now.addingTimeInterval(1)
        )
        let merged = try #require(model.discovery.mergeDiscoveredSessions([discovered]).first)
        #expect(merged.phase == .running)
        #expect(merged.lastActivityAt == discovered.lastActivityAt)
        #expect(merged.lastCompletionAt == now)
    }

    @Test(arguments: [false, true])
    func delayedHookContextReachesAppOnlyForLiveDelivery(isReplay: Bool) throws {
        let model = AppModel(sessionPersistenceEnabled: false)
        model.suppressFrontmostNotifications = false
        let now = Date.now
        let session = AgentSession(
            id: "delayed-hook", title: "Codex", tool: .codex, phase: .completed,
            summary: "Turn completed.", updatedAt: now,
            codexMetadata: CodexSessionMetadata(lastAssistantMessage: "Previous reply")
        )
        model.state = SessionState(sessions: [session])
        let target = JumpTarget(
            terminalApp: "Codex.app", workspaceName: "Workspace", paneTitle: "Thread",
            codexThreadID: session.id
        )
        let events: [AgentEvent] = [
            .sessionMetadataUpdated(SessionMetadataUpdated(
                sessionID: session.id, codexMetadata: CodexSessionMetadata(lastAssistantMessage: "Final reply"),
                timestamp: now.addingTimeInterval(-1)
            )),
            .jumpTargetUpdated(JumpTargetUpdated(
                sessionID: session.id, jumpTarget: target, timestamp: now.addingTimeInterval(-1)
            ))
        ]
        for event in events {
            model.applyTrackedEvent(isReplay ? .replayed(event) : event, ingress: .bridge)
        }
        let result = try #require(model.state.session(id: session.id))
        if isReplay {
            #expect(result == session)
        } else {
            #expect(result.codexMetadata?.lastAssistantMessage == "Final reply")
            #expect(result.jumpTarget == target)
            #expect(result.isCodexAppSession)
        }
        #expect(result.phase == .completed)
        #expect(result.summary == session.summary)
        #expect(result.lastActivityAt == session.lastActivityAt)
        #expect(result.lastCompletionAt == now)
        #expect(result.updatedAt == now)
        #expect(model.notchStatus == .closed)
    }

    @Test
    func completionReplayNotifiesOnceAfterPreviouslyCompletedTurn() {
        let model = AppModel(sessionPersistenceEnabled: false)
        model.suppressFrontmostNotifications = false
        let now = Date.now
        let previous = AgentSession(
            id: "replayed-turn", title: "Hermes", tool: .hermes,
            phase: .completed, summary: "Previous turn", updatedAt: now.addingTimeInterval(-10)
        )
        model.state = SessionState(sessions: [previous])
        let baseline = AgentSession(
            id: previous.id, title: previous.title, tool: .hermes,
            phase: .running, summary: "New turn", updatedAt: now.addingTimeInterval(-1)
        )
        let context = AgentEvent.sessionContextRestored(SessionContextRestored(session: baseline))
        let completion = AgentEvent.replayed(.sessionCompleted(SessionCompleted(
            sessionID: previous.id, summary: "New result", timestamp: now
        )))
        model.applyTrackedEvent(context)
        #expect(model.state.session(id: previous.id)?.phase == .completed)
        model.applyTrackedEvent(completion)
        #expect(model.notchStatus == .opened)
        #expect(model.notchOpenReason == .notification)
        #expect(model.islandSurface == .sessionList(actionableSessionID: previous.id))
        model.notchClose()
        model.applyTrackedEvent(context)
        model.applyTrackedEvent(completion)
        #expect(model.notchStatus == .closed)
    }

    @Test
    func contextRestorationDoesNotMarkExistingSessionAlive() {
        let model = AppModel(sessionPersistenceEnabled: false)
        var session = AgentSession(
            id: "context-only", title: "Existing", tool: .hermes,
            attachmentState: .detached, phase: .completed,
            summary: "Ended", updatedAt: Date(timeIntervalSince1970: 5_000)
        )
        session.isSessionEnded = true
        session.isProcessAlive = false
        session.processNotSeenCount = 9
        model.state = SessionState(sessions: [session])
        let lastAction = model.lastActionMessage
        var baseline = session
        baseline.isSessionEnded = false
        baseline.isProcessAlive = true
        baseline.phase = .waitingForAnswer
        baseline.questionPrompt = QuestionPrompt(title: "Stale", options: ["Yes"])
        let event = AgentEvent.sessionContextRestored(SessionContextRestored(session: baseline))
        model.applyTrackedEvent(event)
        #expect(model.state.session(id: session.id) == session)
        #expect(model.lastActionMessage == lastAction)
        #expect(IslandSurface.notificationSurface(for: event) == nil)
    }
    init() {
        [
            "appearance.island.v8.stateIndicator",
            "appearance.island.v8.sessionGroup",
            "appearance.island.v8.sessionSort",
            "appearance.island.v8.completedStaleThreshold",
            "appearance.island.v8.notch.rightSlot",
            "appearance.island.v8.notch.centerLabel",
            "appearance.island.v8.notch.stateIndicator",
            "appearance.island.v8.notch.sessionGroup",
            "appearance.island.v8.notch.sessionSort",
            "appearance.island.v8.notch.completedStaleThreshold",
            "appearance.island.v8.topBar.rightSlot",
            "appearance.island.v8.topBar.centerLabel",
            "appearance.island.v8.topBar.stateIndicator",
            "appearance.island.v8.topBar.sessionGroup",
            "appearance.island.v8.topBar.sessionSort",
            "appearance.island.v8.topBar.completedStaleThreshold",
            "app.suppressFrontmostNotifications",
            "feature.completionReply.enabled",
            "overlay.sound.muted",
        ].forEach(UserDefaults.standard.removeObject(forKey:))
    }

    @Test
    func islandListSessionsOnlyIncludeLiveAttachedSessions() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)

        var liveSession = AgentSession(
            id: "live-session",
            title: "Claude · active",
            tool: .claudeCode,
            origin: .live,
            attachmentState: .attached,
            phase: .running,
            summary: "Running",
            updatedAt: now,
            jumpTarget: JumpTarget(
                terminalApp: "Ghostty",
                workspaceName: "active",
                paneTitle: "claude ~/active",
                workingDirectory: "/tmp/active",
                terminalSessionID: "ghostty-1"
            ),
            claudeMetadata: ClaudeSessionMetadata(
                transcriptPath: "/tmp/live.jsonl",
                currentTool: "Task"
            )
        )
        liveSession.isProcessAlive = true

        model.state = SessionState(
            sessions: [
                liveSession,
                AgentSession(
                    id: "recent-session",
                    title: "Claude · recent",
                    tool: .claudeCode,
                    origin: .live,
                    attachmentState: .stale,
                    phase: .completed,
                    summary: "Finished",
                    updatedAt: now.addingTimeInterval(-300),
                    jumpTarget: JumpTarget(
                        terminalApp: "Ghostty",
                        workspaceName: "recent",
                        paneTitle: "claude ~/recent",
                        workingDirectory: "/tmp/recent",
                        terminalSessionID: "ghostty-2"
                    ),
                    claudeMetadata: ClaudeSessionMetadata(
                        transcriptPath: "/tmp/recent.jsonl",
                        lastAssistantMessage: "Finished"
                    )
                ),
            ]
        )

        #expect(model.surfacedSessions.map(\.id) == ["live-session"])
        #expect(model.recentSessions.map(\.id) == ["recent-session"])
        #expect(model.islandListSessions.map(\.id) == ["live-session"])
    }

    @Test
    func islandListDeduplicatesSessionsSharingTheSameLiveGhosttyTerminal() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)

        var runningLive = AgentSession(
            id: "running-live",
            title: "Codex · open-island",
            tool: .codex,
            origin: .live,
            attachmentState: .attached,
            phase: .running,
            summary: "Current live turn",
            updatedAt: now,
            jumpTarget: JumpTarget(
                terminalApp: "Ghostty",
                workspaceName: "open-island",
                paneTitle: "codex ~/p/open-island",
                workingDirectory: "/tmp/open-island",
                terminalSessionID: "ghostty-split-1"
            )
        )
        runningLive.isProcessAlive = true

        var oldTurnSameSplit = AgentSession(
            id: "old-turn-same-split",
            title: "Codex · open-island",
            tool: .codex,
            origin: .live,
            attachmentState: .attached,
            phase: .completed,
            summary: "Historical turn on the same split",
            updatedAt: now.addingTimeInterval(-90),
            jumpTarget: JumpTarget(
                terminalApp: "Ghostty",
                workspaceName: "open-island",
                paneTitle: "codex ~/p/open-island",
                workingDirectory: "/tmp/open-island",
                terminalSessionID: "ghostty-split-1"
            )
        )
        oldTurnSameSplit.isProcessAlive = true

        var otherLive = AgentSession(
            id: "other-live",
            title: "Codex · open-island",
            tool: .codex,
            origin: .live,
            attachmentState: .attached,
            phase: .completed,
            summary: "Another live split",
            updatedAt: now.addingTimeInterval(-30),
            jumpTarget: JumpTarget(
                terminalApp: "Ghostty",
                workspaceName: "open-island",
                paneTitle: "codex ~/p/open-island",
                workingDirectory: "/tmp/open-island",
                terminalSessionID: "ghostty-split-2"
            )
        )
        otherLive.isProcessAlive = true

        model.state = SessionState(
            sessions: [runningLive, oldTurnSameSplit, otherLive]
        )

        #expect(model.surfacedSessions.map(\.id) == ["running-live", "other-live"])
        #expect(model.recentSessions.map(\.id).contains("old-turn-same-split"))
        #expect(model.liveSessionCount == 2)
        #expect(model.liveRunningCount == 1)
        #expect(model.liveAttentionCount == 0)
    }

    @Test
    func islandListKeepsDistinctCodexAppThreadsInTheSameWorkspace() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)

        var firstThread = AgentSession(
            id: "codex-app-thread-1",
            title: "Codex · open-island",
            tool: .codex,
            origin: .live,
            attachmentState: .attached,
            phase: .completed,
            summary: "First Codex.app thread",
            updatedAt: now,
            jumpTarget: JumpTarget(
                terminalApp: "Codex.app",
                workspaceName: "open-island",
                paneTitle: "Codex · open-island",
                workingDirectory: "/tmp/open-island",
                codexThreadID: "codex-app-thread-1"
            )
        )
        firstThread.isCodexAppSession = true
        firstThread.isProcessAlive = true

        var secondThread = AgentSession(
            id: "codex-app-thread-2",
            title: "Codex · open-island",
            tool: .codex,
            origin: .live,
            attachmentState: .attached,
            phase: .completed,
            summary: "Second Codex.app thread",
            updatedAt: now.addingTimeInterval(-30),
            jumpTarget: JumpTarget(
                terminalApp: "Codex.app",
                workspaceName: "open-island",
                paneTitle: "Codex · open-island",
                workingDirectory: "/tmp/open-island",
                codexThreadID: "codex-app-thread-2"
            )
        )
        secondThread.isCodexAppSession = true
        secondThread.isProcessAlive = true

        model.state = SessionState(sessions: [firstThread, secondThread])

        #expect(model.surfacedSessions.map(\.id) == ["codex-app-thread-1", "codex-app-thread-2"])
        #expect(model.liveSessionCount == 2)
    }

    @Test
    func sessionBootstrapPlaceholderAppearsWhileStartupResolutionIsPending() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        model.isResolvingInitialLiveSessions = true
        model.state = SessionState(
            sessions: [
                AgentSession(
                    id: "recovered-session",
                    title: "Codex · open-island",
                    tool: .codex,
                    origin: .live,
                    attachmentState: .stale,
                    phase: .running,
                    summary: "Recovered from cache",
                    updatedAt: now
                ),
            ]
        )

        #expect(model.liveSessionCount == 0)
        #expect(model.shouldShowSessionBootstrapPlaceholder)
    }

    @Test
    func sessionBootstrapPlaceholderClearsOnceALiveSessionIsConfirmed() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        model.isResolvingInitialLiveSessions = true

        var liveSession = AgentSession(
            id: "live-session",
            title: "Codex · open-island",
            tool: .codex,
            origin: .live,
            attachmentState: .attached,
            phase: .running,
            summary: "Working",
            updatedAt: now
        )
        liveSession.isProcessAlive = true

        model.state = SessionState(sessions: [liveSession])

        #expect(model.liveSessionCount == 1)
        #expect(!model.shouldShowSessionBootstrapPlaceholder)
    }

    @Test
    func freshCompletedSessionsSortAheadOfV8StaleCompletedSessions() {
        let now = Date()
        let model = AppModel(sessionPersistenceEnabled: false)

        var staleCompleted = AgentSession(
            id: "stale-completed",
            title: "Codex · stale",
            tool: .codex,
            origin: .live,
            attachmentState: .attached,
            phase: .completed,
            summary: "Finished earlier",
            updatedAt: now.addingTimeInterval(-301),
            jumpTarget: JumpTarget(
                terminalApp: "Ghostty",
                workspaceName: "stale",
                paneTitle: "codex ~/stale",
                workingDirectory: "/tmp/stale",
                terminalSessionID: "ghostty-stale"
            )
        )
        staleCompleted.isProcessAlive = true

        var freshCompleted = AgentSession(
            id: "fresh-completed",
            title: "Codex · fresh",
            tool: .codex,
            origin: .live,
            attachmentState: .attached,
            phase: .completed,
            summary: "Finished just now",
            updatedAt: now.addingTimeInterval(-299),
            jumpTarget: JumpTarget(
                terminalApp: "Ghostty",
                workspaceName: "fresh",
                paneTitle: "codex ~/fresh",
                workingDirectory: "/tmp/fresh",
                terminalSessionID: "ghostty-fresh"
            )
        )
        freshCompleted.isProcessAlive = true

        model.state = SessionState(sessions: [staleCompleted, freshCompleted])

        #expect(model.islandListSessions.map(\.id) == ["fresh-completed", "stale-completed"])
    }

    @Test
    func islandSessionSectionsGroupStaleCompletedIntoIdle() {
        let now = Date()
        let model = AppModel(sessionPersistenceEnabled: false)
        // Write and read through an explicit display profile: the implicit
        // setters resolve against the machine's real screen, which flips from
        // .topBar to .notch mid-test on notched MacBooks.
        model.updateAppearancePreferences(for: .topBar) {
            $0.sessionGroup = .state
            $0.completedStaleThreshold = .fiveMinutes
        }

        var approval = listSession(id: "approval", phase: .waitingForApproval, updatedAt: now)
        approval.permissionRequest = PermissionRequest(
            title: "Approve",
            summary: "Run tool",
            affectedPath: "/tmp"
        )

        var done = listSession(id: "done", phase: .completed, updatedAt: now.addingTimeInterval(-60))
        var stale = listSession(id: "stale", phase: .completed, updatedAt: now.addingTimeInterval(-360))
        approval.isProcessAlive = true
        done.isProcessAlive = true
        stale.isProcessAlive = true

        model.state = SessionState(sessions: [stale, done, approval])
        model.overlayPlacementDiagnostics = placementDiagnostics(mode: .topBar)

        #expect(model.islandSessionSections.map(\.id) == ["state-approval", "state-done", "state-idle"])
        #expect(model.islandSessionSections.map(\.sessions.first?.id) == ["approval", "done", "stale"])
    }

    @Test
    func islandSessionSectionsKeepCompletedInDoneWhenStaleThresholdIsNever() {
        let now = Date()
        let model = AppModel(sessionPersistenceEnabled: false)
        model.updateAppearancePreferences(for: .topBar) {
            $0.sessionGroup = .state
            $0.completedStaleThreshold = .never
        }

        var oldDone = listSession(id: "old-done", phase: .completed, updatedAt: now.addingTimeInterval(-86_400))
        oldDone.isProcessAlive = true
        model.state = SessionState(sessions: [oldDone])
        model.overlayPlacementDiagnostics = placementDiagnostics(mode: .topBar)

        #expect(model.islandSessionSections.map(\.id) == ["state-done"])
        #expect(model.islandSessionSections.first?.sessions.first?.id == "old-done")
    }

    @Test
    func islandSessionListCanSortByLastUpdate() {
        let now = Date()
        let model = AppModel(sessionPersistenceEnabled: false)
        model.updateAppearancePreferences(for: .topBar) {
            $0.sessionSort = .lastUpdate
        }

        var olderRunning = listSession(id: "older-running", phase: .running, updatedAt: now.addingTimeInterval(-120))
        var newerCompleted = listSession(id: "newer-completed", phase: .completed, updatedAt: now.addingTimeInterval(-10))
        olderRunning.isProcessAlive = true
        newerCompleted.isProcessAlive = true

        model.state = SessionState(sessions: [olderRunning, newerCompleted])
        model.overlayPlacementDiagnostics = placementDiagnostics(mode: .topBar)

        #expect(model.islandListSessions.map(\.id) == ["newer-completed", "older-running"])
    }

    @Test
    func islandAppearancePreferencesPersistPerDisplayProfile() {
        let model = AppModel(sessionPersistenceEnabled: false)
        model.updateAppearancePreferences(for: .notch) {
            $0.usageDisplay = .hidden
            $0.sessionGroup = .state
            $0.sessionStateIndicator = .bar
            $0.completedStaleThreshold = .twoMinutes
        }
        model.updateAppearancePreferences(for: .topBar) {
            $0.usageDisplay = .compact
            $0.sessionGroup = .project
            $0.sessionStateIndicator = .tint
            $0.completedStaleThreshold = .never
        }

        model.overlayPlacementDiagnostics = placementDiagnostics(mode: .notch)
        #expect(model.islandUsageDisplay == .hidden)
        #expect(model.islandSessionGroup == .state)
        #expect(model.islandSessionStateIndicator == .bar)
        #expect(model.completedStaleThreshold == .twoMinutes)

        model.overlayPlacementDiagnostics = placementDiagnostics(mode: .topBar)
        #expect(model.islandUsageDisplay == .compact)
        #expect(model.islandSessionGroup == .project)
        #expect(model.islandSessionStateIndicator == .tint)
        #expect(model.completedStaleThreshold == .never)

        let reloaded = AppModel(sessionPersistenceEnabled: false)
        reloaded.overlayPlacementDiagnostics = placementDiagnostics(mode: .notch)
        #expect(reloaded.islandUsageDisplay == .hidden)
        #expect(reloaded.islandSessionGroup == .state)
        #expect(reloaded.islandSessionStateIndicator == .bar)
        reloaded.overlayPlacementDiagnostics = placementDiagnostics(mode: .topBar)
        #expect(reloaded.islandUsageDisplay == .compact)
        #expect(reloaded.islandSessionGroup == .project)
        #expect(reloaded.islandSessionStateIndicator == .tint)
        #expect(reloaded.completedStaleThreshold == .never)
    }

    @Test
    func jumpToSessionClosesOverlayBeforeTerminalJumpFinishes() async throws {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel { _ in
            Thread.sleep(forTimeInterval: 0.25)
            return "Focused the matching Ghostty terminal."
        }
        model.notchStatus = .opened
        model.notchOpenReason = .click
        model.islandSurface = .sessionList()

        let session = AgentSession(
            id: "live-session",
            title: "Codex · open-island",
            tool: .codex,
            origin: .live,
            attachmentState: .attached,
            phase: .running,
            summary: "Running",
            updatedAt: now,
            jumpTarget: JumpTarget(
                terminalApp: "Ghostty",
                workspaceName: "open-island",
                paneTitle: "codex ~/p/open-island",
                workingDirectory: "/tmp/open-island",
                terminalSessionID: "ghostty-1"
            )
        )

        model.jumpToSession(session)

        #expect(model.notchStatus == .closed)
        #expect(model.notchOpenReason == nil)
        #expect(model.islandSurface == .sessionList())

        let expected = "Focused the matching Ghostty terminal."
        for _ in 0..<20 {
            if model.lastActionMessage == expected { break }
            try await Task.sleep(for: .milliseconds(100))
        }

        #expect(model.lastActionMessage == expected)
    }

    @Test
    func rolloutEventsDoNotPromoteRecoveredSessionsToAttachedDuringColdStart() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        model.isResolvingInitialLiveSessions = true
        model.state = SessionState(
            sessions: [
                AgentSession(
                    id: "recovered-session",
                    title: "Codex · open-island",
                    tool: .codex,
                    origin: .live,
                    attachmentState: .stale,
                    phase: .running,
                    summary: "Recovered from cache",
                    updatedAt: now
                ),
            ]
        )

        model.applyTrackedEvent(
            .activityUpdated(
                SessionActivityUpdated(
                    sessionID: "recovered-session",
                    summary: "Reading recent rollout lines.",
                    phase: .running,
                    timestamp: now.addingTimeInterval(1)
                )
            ),
            updateLastActionMessage: false,
            ingress: .rollout
        )

        #expect(model.liveSessionCount == 0)
        #expect(model.state.session(id: "recovered-session")?.attachmentState == .stale)
        #expect(model.shouldShowSessionBootstrapPlaceholder)
    }

    @Test
    func bridgeEventsStillPromoteSessionsToAttached() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        model.state = SessionState(
            sessions: [
                AgentSession(
                    id: "live-session",
                    title: "Codex · open-island",
                    tool: .codex,
                    origin: .live,
                    attachmentState: .stale,
                    phase: .running,
                    summary: "Recovered from cache",
                    updatedAt: now
                ),
            ]
        )

        model.applyTrackedEvent(
            .activityUpdated(
                SessionActivityUpdated(
                    sessionID: "live-session",
                    summary: "Bridge says the agent is running.",
                    phase: .running,
                    timestamp: now.addingTimeInterval(1)
                )
            ),
            updateLastActionMessage: false,
            ingress: .bridge
        )

        #expect(model.liveSessionCount == 1)
        #expect(model.state.session(id: "live-session")?.attachmentState == .attached)
    }

    @Test
    func rolloutCompletionDoesNotPresentNotificationDuringColdStart() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        model.isResolvingInitialLiveSessions = true
        model.notchStatus = .closed
        model.notchOpenReason = nil
        model.state = SessionState(
            sessions: [
                AgentSession(
                    id: "recovered-session",
                    title: "Codex · open-island",
                    tool: .codex,
                    origin: .live,
                    attachmentState: .stale,
                    phase: .running,
                    summary: "Recovered from cache",
                    updatedAt: now
                ),
            ]
        )

        model.applyTrackedEvent(
            .sessionCompleted(
                SessionCompleted(
                    sessionID: "recovered-session",
                    summary: "Recovered rollout finished.",
                    timestamp: now.addingTimeInterval(1)
                )
            ),
            updateLastActionMessage: false,
            ingress: .rollout
        )

        #expect(model.notchStatus == .closed)
        #expect(model.notchOpenReason == nil)
        #expect(model.islandSurface == .sessionList())
    }

    @Test
    func bridgeNotificationIsSuppressedWhenSessionIsAlreadyFrontmost() async throws {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(
            sessionPersistenceEnabled: false,
            isNotificationSessionAlreadyFrontmost: { session in
                session.id == "frontmost-session"
            }
        )
        model.notchStatus = .closed
        model.notchOpenReason = nil
        model.state = SessionState(
            sessions: [
                AgentSession(
                    id: "frontmost-session",
                    title: "Codex · open-island",
                    tool: .codex,
                    origin: .live,
                    attachmentState: .attached,
                    phase: .running,
                    summary: "Already focused in the front terminal.",
                    updatedAt: now
                ),
            ]
        )

        model.applyTrackedEvent(
            .permissionRequested(
                PermissionRequested(
                    sessionID: "frontmost-session",
                    request: PermissionRequest(
                        title: "Edit",
                        summary: "main.swift",
                        affectedPath: "/tmp/main.swift"
                    ),
                    timestamp: now.addingTimeInterval(1)
                )
            ),
            updateLastActionMessage: false,
            ingress: .bridge
        )

        for _ in 0..<20 {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(model.notchStatus == .closed)
        #expect(model.notchOpenReason == nil)
        #expect(model.islandSurface == .sessionList())
    }

    @Test
    func bridgeNotificationStillPresentsWhenSessionIsNotFrontmost() async throws {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(
            sessionPersistenceEnabled: false,
            isNotificationSessionAlreadyFrontmost: { _ in false }
        )
        model.notchStatus = .closed
        model.notchOpenReason = nil
        model.state = SessionState(
            sessions: [
                AgentSession(
                    id: "background-session",
                    title: "Codex · open-island",
                    tool: .codex,
                    origin: .live,
                    attachmentState: .attached,
                    phase: .running,
                    summary: "Needs approval.",
                    updatedAt: now
                ),
            ]
        )

        model.applyTrackedEvent(
            .permissionRequested(
                PermissionRequested(
                    sessionID: "background-session",
                    request: PermissionRequest(
                        title: "Edit",
                        summary: "main.swift",
                        affectedPath: "/tmp/main.swift"
                    ),
                    timestamp: now.addingTimeInterval(1)
                )
            ),
            updateLastActionMessage: false,
            ingress: .bridge
        )

        for _ in 0..<20 {
            if model.notchStatus == .opened {
                break
            }
            await Task.yield()
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(model.notchStatus == .opened)
        #expect(model.notchOpenReason == .notification)
        #expect(model.islandSurface == .sessionList(actionableSessionID: "background-session"))
    }

    @Test
    func hoverOpenedSessionListAutoCollapsesOnPointerExit() {
        let model = AppModel(sessionPersistenceEnabled: false)
        model.notchStatus = .opened
        model.notchOpenReason = .hover
        model.islandSurface = .sessionList()

        #expect(model.shouldAutoCollapseOnMouseLeave)

        model.handlePointerExitedIslandSurface()

        #expect(model.notchStatus == .closed)
        #expect(model.notchOpenReason == nil)
        #expect(model.islandSurface == .sessionList())
    }

    @Test
    func closeTransitionSetsStateImmediatelyAndClearsPending() {
        let model = AppModel(sessionPersistenceEnabled: false)
        model.notchStatus = .opened
        model.notchOpenReason = .hover
        model.islandSurface = .sessionList()

        model.notchClose()

        // State changes immediately; pending clears synchronously in tests
        // (no panel → fadeOutAndClose calls completion inline).
        #expect(model.notchStatus == .closed)
        #expect(model.notchOpenReason == nil)
        #expect(!model.isOverlayCloseTransitionPending)
    }

    @Test
    func clickedSessionListDoesNotAutoCollapseOnPointerExit() {
        let model = AppModel(sessionPersistenceEnabled: false)
        model.notchStatus = .opened
        model.notchOpenReason = .click
        model.islandSurface = .sessionList()

        #expect(!model.shouldAutoCollapseOnMouseLeave)

        model.notePointerInsideIslandSurface()
        model.handlePointerExitedIslandSurface()

        #expect(model.notchStatus == .opened)
        #expect(model.notchOpenReason == .click)
        #expect(model.islandSurface == .sessionList())
    }

    @Test
    func completionNotificationRequiresSurfaceEntryBeforePointerExitCollapse() {
        let model = AppModel(sessionPersistenceEnabled: false)
        // Add a completed session so autoDismissesWhenPresentedAsNotification can check phase
        model.applyTrackedEvent(
            .sessionStarted(SessionStarted(
                sessionID: "session-1",
                title: "Test",
                tool: .codex,
                summary: "Done",
                timestamp: .now
            )),
            updateLastActionMessage: false
        )
        model.applyTrackedEvent(
            .sessionCompleted(SessionCompleted(
                sessionID: "session-1",
                summary: "Done",
                timestamp: .now
            )),
            updateLastActionMessage: false
        )
        model.notchStatus = .opened
        model.notchOpenReason = .notification
        model.islandSurface = .sessionList(actionableSessionID: "session-1")

        #expect(model.shouldAutoCollapseOnMouseLeave)

        model.handlePointerExitedIslandSurface()

        #expect(model.notchStatus == .opened)
        #expect(model.notchOpenReason == .notification)

        model.notePointerInsideIslandSurface()
        model.handlePointerExitedIslandSurface()

        #expect(model.notchStatus == .closed)
        #expect(model.notchOpenReason == nil)
    }

    @Test
    func completionNotificationDefersTimedCollapseWhilePointerIsInside() {
        let model = AppModel(sessionPersistenceEnabled: false)
        model.overlay.pointerLocationProvider = { NSPoint(x: -10_000, y: -10_000) }
        model.applyTrackedEvent(
            .sessionStarted(SessionStarted(
                sessionID: "session-1",
                title: "Test",
                tool: .codex,
                summary: "Done",
                timestamp: .now
            )),
            updateLastActionMessage: false
        )
        model.applyTrackedEvent(
            .sessionCompleted(SessionCompleted(
                sessionID: "session-1",
                summary: "Done",
                timestamp: .now
            )),
            updateLastActionMessage: false
        )
        model.notchStatus = .opened
        model.notchOpenReason = .notification
        model.islandSurface = .sessionList(actionableSessionID: "session-1")

        #expect(model.shouldAutoCollapseOnMouseLeave)
        #expect(!model.shouldDeferTimedNotificationAutoCollapse)

        model.notePointerInsideIslandSurface()

        #expect(model.shouldDeferTimedNotificationAutoCollapse)

        model.handlePointerExitedIslandSurface()

        #expect(model.notchStatus == .closed)
        #expect(model.notchOpenReason == nil)
    }

    @Test
    func completionNotificationHoverCancelsPendingTimedCollapse() {
        let model = AppModel(sessionPersistenceEnabled: false)
        // Pin the pointer far outside the overlay: auto-collapse is never
        // scheduled when the machine's real cursor sits inside the expanded
        // area, which made this test depend on the host's mouse position.
        model.overlay.pointerLocationProvider = { NSPoint(x: -10_000, y: -10_000) }
        model.state = SessionState(
            sessions: [
                AgentSession(
                    id: "session-1",
                    title: "Test",
                    tool: .codex,
                    attachmentState: .attached,
                    phase: .completed,
                    summary: "Done",
                    updatedAt: .now
                )
            ]
        )

        model.notchOpen(reason: .notification, surface: .sessionList(actionableSessionID: "session-1"))

        #expect(model.hasPendingNotificationAutoCollapse)

        model.notePointerInsideIslandSurface()

        #expect(!model.hasPendingNotificationAutoCollapse)
        #expect(model.shouldDeferTimedNotificationAutoCollapse)
        #expect(model.notchStatus == .opened)
        #expect(model.notchOpenReason == .notification)
    }

    @Test
    func mergeDiscoveredClaudeSessionsPreservesRegistryJumpTargetAndAddsTranscriptMetadata() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        model.state = SessionState(
            sessions: [
                AgentSession(
                    id: "claude-session",
                    title: "Claude · open-island",
                    tool: .claudeCode,
                    origin: .live,
                    attachmentState: .stale,
                    phase: .completed,
                    summary: "Recovered from registry",
                    updatedAt: now.addingTimeInterval(-60),
                    jumpTarget: JumpTarget(
                        terminalApp: "Ghostty",
                        workspaceName: "open-island",
                        paneTitle: "claude ~/open-island",
                        workingDirectory: "/tmp/open-island",
                        terminalSessionID: "ghostty-claude",
                        terminalTTY: "/dev/ttys002"
                    )
                ),
            ]
        )

        let merged = model.discovery.mergeDiscoveredSessions([
            AgentSession(
                id: "claude-session",
                title: "Claude · open-island",
                tool: .claudeCode,
                origin: .live,
                attachmentState: .stale,
                phase: .running,
                summary: "Recovered from transcript",
                updatedAt: now,
                jumpTarget: JumpTarget(
                    terminalApp: "Unknown",
                    workspaceName: "open-island",
                    paneTitle: "Claude deadbeef",
                    workingDirectory: "/tmp/open-island"
                ),
                claudeMetadata: ClaudeSessionMetadata(
                    transcriptPath: "/tmp/claude.jsonl",
                    lastUserPrompt: "Check the Claude session registry.",
                    currentTool: "Task"
                )
            ),
        ])

        #expect(merged.count == 1)
        #expect(merged.first?.jumpTarget?.terminalApp == "Ghostty")
        #expect(merged.first?.jumpTarget?.terminalSessionID == "ghostty-claude")
        #expect(merged.first?.claudeMetadata?.transcriptPath == "/tmp/claude.jsonl")
        #expect(merged.first?.claudeMetadata?.lastUserPrompt == "Check the Claude session registry.")
        #expect(merged.first?.phase == .running)
    }

    @Test
    func mergeDiscoveredCodexSessionsReplacesInjectedCachedInitialPromptOnly() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        model.state = SessionState(
            sessions: [
                AgentSession(
                    id: "wrapped-codex-session",
                    title: "Codex · /",
                    tool: .codex,
                    origin: .live,
                    attachmentState: .stale,
                    phase: .completed,
                    summary: "Recovered from cache",
                    updatedAt: now.addingTimeInterval(-60),
                    codexMetadata: CodexSessionMetadata(
                        initialUserPrompt: "# Files mentioned by the user: ## screenshot.png: /tmp/screenshot.png",
                        lastUserPrompt: "# Chrome tabs: - Current URL: https://example.com"
                    )
                ),
                AgentSession(
                    id: "valid-codex-session",
                    title: "Codex · project",
                    tool: .codex,
                    origin: .live,
                    attachmentState: .stale,
                    phase: .completed,
                    summary: "Recovered from cache",
                    updatedAt: now.addingTimeInterval(-60),
                    codexMetadata: CodexSessionMetadata(
                        initialUserPrompt: "Keep this valid cached topic."
                    )
                ),
                AgentSession(
                    id: "environment-context-codex-session",
                    title: "Codex · /",
                    tool: .codex,
                    origin: .live,
                    attachmentState: .stale,
                    phase: .completed,
                    summary: "Recovered from cache",
                    updatedAt: now.addingTimeInterval(-60),
                    codexMetadata: CodexSessionMetadata(
                        initialUserPrompt: """
                            <environment_context>
                              <cwd>/tmp/open-island</cwd>
                            </environment_context>
                            """
                    )
                ),
            ]
        )

        let merged = model.discovery.mergeDiscoveredSessions([
            AgentSession(
                id: "wrapped-codex-session",
                title: "Codex · /",
                tool: .codex,
                origin: .live,
                attachmentState: .stale,
                phase: .completed,
                summary: "Recovered from rollout",
                updatedAt: now,
                codexMetadata: CodexSessionMetadata(
                    initialUserPrompt: "Fix the session headline.",
                    lastUserPrompt: "The headline still looks wrong."
                )
            ),
            AgentSession(
                id: "valid-codex-session",
                title: "Codex · project",
                tool: .codex,
                origin: .live,
                attachmentState: .stale,
                phase: .completed,
                summary: "Recovered from rollout",
                updatedAt: now,
                codexMetadata: CodexSessionMetadata(
                    initialUserPrompt: "Do not replace the cached topic."
                )
            ),
            AgentSession(
                id: "environment-context-codex-session",
                title: "Codex · /",
                tool: .codex,
                origin: .live,
                attachmentState: .stale,
                phase: .completed,
                summary: "Recovered from rollout",
                updatedAt: now,
                codexMetadata: CodexSessionMetadata(
                    initialUserPrompt: "Replace the injected environment context."
                )
            ),
        ])

        let wrapped = merged.first(where: { $0.id == "wrapped-codex-session" })
        let valid = merged.first(where: { $0.id == "valid-codex-session" })
        let environmentContext = merged.first(where: { $0.id == "environment-context-codex-session" })
        #expect(wrapped?.codexMetadata?.initialUserPrompt == "Fix the session headline.")
        #expect(wrapped?.codexMetadata?.lastUserPrompt == "The headline still looks wrong.")
        #expect(valid?.codexMetadata?.initialUserPrompt == "Keep this valid cached topic.")
        #expect(
            environmentContext?.codexMetadata?.initialUserPrompt
                == "Replace the injected environment context."
        )
    }

    @Test
    func mergeDiscoveredCodexSessionsUpgradesUnknownDesktopJumpTarget() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        model.state = SessionState(sessions: [
            AgentSession(
                id: "desktop-session",
                title: "Codex · project",
                tool: .codex,
                origin: .live,
                attachmentState: .attached,
                phase: .running,
                summary: "Hook session",
                updatedAt: now,
                jumpTarget: JumpTarget(
                    terminalApp: "Unknown",
                    workspaceName: "project",
                    paneTitle: "Codex desktop",
                    workingDirectory: "/Users/u/project"
                )
            ),
        ])

        var discovered = AgentSession(
            id: "desktop-session",
            title: "Codex · project",
            tool: .codex,
            origin: .live,
            attachmentState: .stale,
            phase: .running,
            summary: "Rollout session",
            updatedAt: now,
            jumpTarget: JumpTarget(
                terminalApp: "Codex.app",
                workspaceName: "project",
                paneTitle: "Codex · project",
                workingDirectory: "/Users/u/project",
                codexThreadID: "desktop-session"
            )
        )
        discovered.isCodexAppSession = true
        discovered.isProcessAlive = true

        let merged = model.discovery.mergeDiscoveredSessions([discovered])

        #expect(merged.first?.jumpTarget?.terminalApp == "Codex.app")
        #expect(merged.first?.jumpTarget?.codexThreadID == "desktop-session")
        #expect(merged.first?.isCodexAppSession == true)
        #expect(merged.first?.isProcessAlive == false)
        model.state = SessionState(sessions: merged)
        #expect(model.monitoring.sessionIDsWithAliveProcesses(
            activeProcesses: [], isCodexAppRunning: true
        ).contains("desktop-session"))
    }

    @Test
    func codexAppRediscoveryExcludesCLIRecordsWithNewTranscriptPaths() {
        let model = AppModel(sessionPersistenceEnabled: false)
        let cliRecord = CodexTrackedSessionRecord(
            sessionID: "cli-session",
            title: "Codex · project",
            summary: "CLI rollout",
            phase: .running,
            updatedAt: Date(timeIntervalSince1970: 2_000),
            codexMetadata: CodexSessionMetadata(transcriptPath: "/tmp/new-cli-rollout.jsonl")
        )

        let selected = model.discovery.codexAppRediscoveryRecords(
            from: [cliRecord],
            existingSessions: []
        )

        #expect(selected.isEmpty)
    }

    @Test(arguments: [false, true])
    func desktopRediscoveryPreservesLivenessUntilMonitoring(hasNewActivity: Bool) {
        let model = AppModel(sessionPersistenceEnabled: false)
        var expired = AgentSession(
            id: "expired-desktop-session",
            title: "Codex · project",
            tool: .codex,
            origin: .live,
            attachmentState: .attached,
            phase: .completed,
            summary: "Completed earlier",
            updatedAt: Date.now.addingTimeInterval(-1_800),
            jumpTarget: JumpTarget(terminalApp: "Unknown", workspaceName: "project", paneTitle: "Codex")
        )
        expired.isProcessAlive = false
        model.state = SessionState(sessions: [expired])
        var discovered = expired
        discovered.jumpTarget?.terminalApp = "Codex.app"
        discovered.jumpTarget?.codexThreadID = expired.id
        discovered.isCodexAppSession = true
        discovered.isProcessAlive = true
        if hasNewActivity {
            discovered.updatedAt = .now
            discovered.phase = .running
        }

        let merged = model.discovery.mergeDiscoveredSessions([discovered])
        #expect(merged.first?.isProcessAlive == false)
        #expect(merged.first?.isCodexAppSession == true)
        #expect(merged.first?.jumpTarget?.codexThreadID == expired.id)
        model.state = SessionState(sessions: merged)
        let aliveIDs = model.monitoring.sessionIDsWithAliveProcesses(
            activeProcesses: [], isCodexAppRunning: true
        )
        #expect(aliveIDs.contains(expired.id) == hasNewActivity)
    }

    @Test(arguments: [false, true])
    func desktopRediscoveryPreservesPendingRequests(isQuestion: Bool) {
        let model = AppModel(sessionPersistenceEnabled: false)
        var pending = AgentSession(
            id: "desktop-request", title: "Codex", tool: .codex,
            phase: isQuestion ? .waitingForAnswer : .waitingForApproval,
            summary: "Waiting for user", updatedAt: .now
        )
        if isQuestion {
            pending.questionPrompt = QuestionPrompt(title: "Choose an option", options: ["A", "B"])
        } else {
            pending.permissionRequest = PermissionRequest(title: "Approve tool", summary: "Run command", affectedPath: "/tmp")
        }
        model.state = SessionState(sessions: [pending])
        var discovered = AgentSession(
            id: pending.id, title: "Recovered title", tool: .codex,
            phase: .running, summary: "Thinking", updatedAt: pending.updatedAt.addingTimeInterval(1)
        )
        discovered.isCodexAppSession = true
        let merged = model.discovery.mergeDiscoveredSessions([discovered]).first
        #expect(merged?.title == "Recovered title")
        #expect(merged?.phase == pending.phase)
        #expect(merged?.summary == pending.summary)
        #expect(merged?.permissionRequest == pending.permissionRequest)
        #expect(merged?.questionPrompt == pending.questionPrompt)
    }

    @Test
    func codexAppRediscoveryReconcilesAlreadyIdentifiedDesktopSessions() {
        let model = AppModel(sessionPersistenceEnabled: false)
        let now = Date(timeIntervalSince1970: 2_000)
        let existing = AgentSession(
            id: "desktop-session",
            title: "Codex · project",
            tool: .codex,
            origin: .live,
            attachmentState: .attached,
            phase: .running,
            summary: "Earlier rollout metadata",
            updatedAt: now,
            jumpTarget: JumpTarget(
                terminalApp: "Codex.app",
                workspaceName: "project",
                paneTitle: "Codex · project",
                workingDirectory: "/Users/u/project",
                codexThreadID: "desktop-session"
            ),
            codexMetadata: CodexSessionMetadata(
                transcriptPath: "/tmp/desktop-rollout.jsonl",
                lastAssistantMessage: "Earlier response"
            )
        )
        let updatedRecord = CodexTrackedSessionRecord(
            sessionID: "desktop-session",
            title: "Codex · project",
            origin: .live,
            attachmentState: .stale,
            summary: "Updated rollout metadata",
            phase: .running,
            updatedAt: now.addingTimeInterval(10),
            jumpTarget: existing.jumpTarget,
            codexMetadata: CodexSessionMetadata(
                transcriptPath: "/tmp/desktop-rollout.jsonl",
                lastAssistantMessage: "Latest response"
            )
        )

        let selected = model.discovery.codexAppRediscoveryRecords(
            from: [updatedRecord],
            existingSessions: [existing]
        )
        let merged = model.discovery.mergeDiscoveredSessions(selected.map(\.session))

        #expect(selected.map(\.sessionID) == ["desktop-session"])
        #expect(merged.first?.summary == "Updated rollout metadata")
        #expect(merged.first?.codexMetadata?.lastAssistantMessage == "Latest response")
    }

    @Test
    func mergedWithSyntheticClaudeSessionsAddsGhosttyClaudeProcessWhenNoTrackedSessionExists() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)

        let merged = model.monitoring.mergedWithSyntheticClaudeSessions(
            existingSessions: [],
            activeProcesses: [
                .init(
                    tool: .claudeCode,
                    sessionID: nil,
                    workingDirectory: "/tmp/open-island",
                    terminalTTY: "/dev/ttys002",
                    terminalApp: "Ghostty"
                ),
            ],
            now: now
        )

        #expect(merged.count == 1)
        #expect(merged.first?.id.hasPrefix("claude-process:") == true)
        #expect(merged.first?.attachmentState == .attached)
        #expect(merged.first?.jumpTarget?.terminalApp == "Ghostty")
        #expect(merged.first?.jumpTarget?.terminalTTY == "/dev/ttys002")
    }

    @Test
    func sanitizeCrossToolGhosttyJumpTargetsClearsClaudeMisbinding() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        let misboundClaudeSession = AgentSession(
            id: "e45d5e87-66d0-4f67-8399-6ebc02f3d453",
            title: "Claude · open-island",
            tool: .claudeCode,
            origin: .live,
            attachmentState: .stale,
            phase: .running,
            summary: "Running",
            updatedAt: now,
            jumpTarget: JumpTarget(
                terminalApp: "Ghostty",
                workspaceName: "open-island",
                paneTitle: "codex ~/p/open-island",
                workingDirectory: "/tmp/open-island",
                terminalSessionID: "ghostty-codex"
            )
        )

        let sanitized = model.monitoring.sanitizeCrossToolGhosttyJumpTargets(in: [misboundClaudeSession])

        #expect(sanitized.first?.jumpTarget?.terminalSessionID == nil)
        #expect(sanitized.first?.jumpTarget?.paneTitle == "Claude e45d5e87")
    }

    @Test
    func mergedWithSyntheticClaudeSessionsSkipsSyntheticWhenAttachedClaudeAlreadyRepresentsGroup() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        let existing = AgentSession(
            id: "e45d5e87-66d0-4f67-8399-6ebc02f3d453",
            title: "Claude · open-island",
            tool: .claudeCode,
            origin: .live,
            attachmentState: .attached,
            phase: .running,
            summary: "Running",
            updatedAt: now,
            jumpTarget: JumpTarget(
                terminalApp: "Ghostty",
                workspaceName: "open-island",
                paneTitle: "open-island · hi · e45d5e87",
                workingDirectory: "/tmp/open-island",
                terminalSessionID: "ghostty-claude"
            )
        )

        let merged = model.monitoring.mergedWithSyntheticClaudeSessions(
            existingSessions: [existing],
            activeProcesses: [
                .init(
                    tool: .claudeCode,
                    sessionID: nil,
                    workingDirectory: "/tmp/open-island",
                    terminalTTY: "/dev/ttys002",
                    terminalApp: "Ghostty"
                ),
            ],
            now: now
        )

        #expect(merged.map(\.id) == [existing.id])
    }

    @Test
    func mergedWithSyntheticClaudeSessionsSkipsSyntheticWhenStaleClaudeSessionMatchesActiveProcess() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        let existing = AgentSession(
            id: "e45d5e87-66d0-4f67-8399-6ebc02f3d453",
            title: "Claude · open-island-readme",
            tool: .claudeCode,
            origin: .live,
            attachmentState: .stale,
            phase: .completed,
            summary: "Recovered transcript",
            updatedAt: now.addingTimeInterval(-120),
            jumpTarget: JumpTarget(
                terminalApp: "Ghostty",
                workspaceName: "open-island-readme",
                paneTitle: "Claude e45d5e87",
                workingDirectory: "/tmp/open-island-readme"
            ),
            claudeMetadata: ClaudeSessionMetadata(
                transcriptPath: "/tmp/claude-session.jsonl",
                lastUserPrompt: "整理 readme。"
            )
        )

        let merged = model.monitoring.mergedWithSyntheticClaudeSessions(
            existingSessions: [existing],
            activeProcesses: [
                .init(
                    tool: .claudeCode,
                    sessionID: existing.id,
                    workingDirectory: "/tmp/open-island-readme",
                    terminalTTY: "/dev/ttys008",
                    terminalApp: "Ghostty"
                ),
            ],
            now: now
        )

        #expect(merged.map(\.id) == [existing.id])
    }

    @Test
    func mergedWithSyntheticCursorSessionsAddsCursorAgentWhenNoTrackedSessionExists() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)

        let merged = model.monitoring.mergedWithSyntheticCursorSessions(
            existingSessions: [],
            activeProcesses: [
                .init(
                    tool: .cursor,
                    sessionID: "6f7b9f8a-2bd0-48b4-a497-9801dd191d03",
                    workingDirectory: "/tmp/simple-agent-lab",
                    terminalTTY: "/dev/ttys003",
                    terminalApp: "Ghostty"
                ),
            ],
            now: now
        )

        #expect(merged.count == 1)
        #expect(merged.first?.id == "6f7b9f8a-2bd0-48b4-a497-9801dd191d03")
        #expect(merged.first?.tool == .cursor)
        #expect(merged.first?.attachmentState == .attached)
        #expect(merged.first?.jumpTarget?.terminalApp == "Ghostty")
        #expect(merged.first?.jumpTarget?.terminalTTY == "/dev/ttys003")
        #expect(merged.first?.cursorMetadata?.conversationId == "6f7b9f8a-2bd0-48b4-a497-9801dd191d03")
    }

    @Test
    func mergedWithSyntheticCursorSessionsSkipsSyntheticWhenHookSessionMatchesConversation() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        let existing = AgentSession(
            id: "6f7b9f8a-2bd0-48b4-a497-9801dd191d03",
            title: "Cursor · simple-agent-lab",
            tool: .cursor,
            origin: .live,
            attachmentState: .attached,
            phase: .running,
            summary: "Running",
            updatedAt: now,
            jumpTarget: JumpTarget(
                terminalApp: "Cursor",
                workspaceName: "simple-agent-lab",
                paneTitle: "Cursor 6f7b9f8a",
                workingDirectory: "/tmp/simple-agent-lab"
            ),
            cursorMetadata: CursorSessionMetadata(
                conversationId: "6f7b9f8a-2bd0-48b4-a497-9801dd191d03"
            )
        )

        let merged = model.monitoring.mergedWithSyntheticCursorSessions(
            existingSessions: [existing],
            activeProcesses: [
                .init(
                    tool: .cursor,
                    sessionID: "6f7b9f8a-2bd0-48b4-a497-9801dd191d03",
                    workingDirectory: "/tmp/simple-agent-lab",
                    terminalTTY: "/dev/ttys003",
                    terminalApp: "Ghostty"
                ),
            ],
            now: now
        )

        #expect(merged.map(\.id) == [existing.id])
    }

    @Test
    func mergedWithSyntheticCursorSessionsDeduplicatesRepeatedConversationProcesses() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)

        let merged = model.monitoring.mergedWithSyntheticCursorSessions(
            existingSessions: [],
            activeProcesses: [
                .init(
                    tool: .cursor,
                    sessionID: "6f7b9f8a-2bd0-48b4-a497-9801dd191d03",
                    workingDirectory: "/tmp/simple-agent-lab",
                    terminalTTY: "/dev/ttys003",
                    terminalApp: "Ghostty"
                ),
                .init(
                    tool: .cursor,
                    sessionID: "6f7b9f8a-2bd0-48b4-a497-9801dd191d03",
                    workingDirectory: "/tmp/simple-agent-lab",
                    terminalTTY: "/dev/ttys004",
                    terminalApp: "Ghostty"
                ),
            ],
            now: now
        )

        #expect(merged.map(\.id) == ["6f7b9f8a-2bd0-48b4-a497-9801dd191d03"])
    }


    /// Regression test: `measuredNotificationContentHeight` MUST be cleared when the
    /// surface changes to a different session, to avoid sizing the new card with stale
    /// measurements from the previous one.
    @Test
    @MainActor
    func approvalCardMeasuredHeightClearedWhenSurfaceSessionChanges() {
        let model = AppModel(sessionPersistenceEnabled: false)

        var sessionA = AgentSession(
            id: "approval-session-A",
            title: "Claude · proj-A",
            tool: .claudeCode,
            attachmentState: .attached,
            phase: .waitingForApproval,
            summary: "Approve edit A",
            updatedAt: .now,
            permissionRequest: PermissionRequest(
                title: "Edit",
                summary: "file_a.swift",
                affectedPath: "/tmp/file_a.swift"
            )
        )
        sessionA.isProcessAlive = true

        var sessionB = AgentSession(
            id: "approval-session-B",
            title: "Claude · proj-B",
            tool: .claudeCode,
            attachmentState: .attached,
            phase: .waitingForApproval,
            summary: "Approve edit B",
            updatedAt: .now,
            permissionRequest: PermissionRequest(
                title: "Edit",
                summary: "file_b.swift",
                affectedPath: "/tmp/file_b.swift"
            )
        )
        sessionB.isProcessAlive = true

        model.state = SessionState(sessions: [sessionA, sessionB])

        let surfaceA = IslandSurface.sessionList(actionableSessionID: "approval-session-A")
        model.notchStatus = .opened
        model.notchOpenReason = .notification
        model.islandSurface = surfaceA
        model.measuredNotificationContentHeight = 320

        model.notchClose()

        let surfaceB = IslandSurface.sessionList(actionableSessionID: "approval-session-B")
        model.notchOpen(reason: .notification, surface: surfaceB)

        #expect(
            model.measuredNotificationContentHeight == 0,
            "Switching to a different session's card must clear the stale measurement from the previous session to prevent wrong initial panel sizing."
        )
    }

    @Test
    @MainActor
    func notificationMeasuredHeightClearedWhenSameSessionCardContentChanges() {
        let model = AppModel(sessionPersistenceEnabled: false)
        model.isSoundMuted = true

        var session = AgentSession(
            id: "same-session",
            title: "Codex · proj",
            tool: .codex,
            attachmentState: .attached,
            phase: .waitingForApproval,
            summary: "Approve edit",
            updatedAt: .now,
            permissionRequest: PermissionRequest(
                title: "Edit",
                summary: "A longer approval card",
                affectedPath: "/tmp/long-file-name.swift"
            )
        )
        session.isProcessAlive = true
        session.phase = .completed
        session.permissionRequest = nil
        session.summary = "Done"
        model.state = SessionState(sessions: [session])

        let surface = IslandSurface.sessionList(actionableSessionID: "same-session")
        model.notchStatus = .opened
        model.notchOpenReason = .notification
        model.islandSurface = surface
        model.measuredNotificationContentHeight = 360

        model.overlay.presentNotificationSurface(surface)

        #expect(model.notchStatus == .opened)
        #expect(model.notchOpenReason == .notification)
        #expect(model.islandSurface == surface)
        #expect(model.activeIslandCardSession?.phase == .completed)
        #expect(
            model.measuredNotificationContentHeight == 0,
            "Replacing a notification with different content for the same session must discard the previous card's measured height."
        )
    }

    @Test
    @MainActor
    func hoveredNotificationCardIsNotReplacedByAnotherNotification() {
        let model = AppModel(sessionPersistenceEnabled: false)
        model.isSoundMuted = true

        var currentSession = AgentSession(
            id: "current-session",
            title: "Claude · current",
            tool: .claudeCode,
            attachmentState: .attached,
            phase: .waitingForApproval,
            summary: "Approve current edit",
            updatedAt: .now,
            permissionRequest: PermissionRequest(
                title: "Edit",
                summary: "current.swift",
                affectedPath: "/tmp/current.swift"
            )
        )
        currentSession.isProcessAlive = true

        var incomingSession = AgentSession(
            id: "incoming-session",
            title: "Codex · incoming",
            tool: .codex,
            attachmentState: .attached,
            phase: .running,
            summary: "Working",
            updatedAt: .now
        )
        incomingSession.isProcessAlive = true

        let currentSurface = IslandSurface.sessionList(actionableSessionID: "current-session")
        model.state = SessionState(sessions: [currentSession, incomingSession])
        model.notchStatus = .opened
        model.notchOpenReason = .notification
        model.islandSurface = currentSurface
        model.measuredNotificationContentHeight = 280

        model.notePointerInsideIslandSurface()

        model.applyTrackedEvent(
            .permissionRequested(PermissionRequested(
                sessionID: "incoming-session",
                request: PermissionRequest(
                    title: "Edit",
                    summary: "incoming.swift",
                    affectedPath: "/tmp/incoming.swift"
                ),
                timestamp: .now
            )),
            updateLastActionMessage: false,
            ingress: .bridge
        )

        #expect(model.state.session(id: "incoming-session")?.phase == .waitingForApproval)
        #expect(model.notchStatus == .opened)
        #expect(model.notchOpenReason == .notification)
        #expect(model.islandSurface == currentSurface)
        #expect(model.activeIslandCardSession?.id == "current-session")
        #expect(model.measuredNotificationContentHeight == 280)
    }

    @Test
    func recoveredSessionMatchesLiveGhosttyProcessByCWDWhenMultipleCandidatesExist() {
        let now = Date(timeIntervalSince1970: 2_000)
        let model = AppModel(sessionPersistenceEnabled: false)
        let recoveredSessions = [
            AgentSession(
                id: "e45d5e87-66d0-4f67-8399-6ebc02f3d453",
                title: "Claude · open-island",
                tool: .claudeCode,
                origin: .live,
                attachmentState: .stale,
                phase: .completed,
                summary: "Recovered transcript",
                updatedAt: now.addingTimeInterval(-10_800),
                jumpTarget: JumpTarget(
                    terminalApp: "Unknown",
                    workspaceName: "open-island",
                    paneTitle: "Claude e45d5e87",
                    workingDirectory: "/tmp/open-island"
                )
            ),
            AgentSession(
                id: "c9a48d05-c1f9-4e39-ab66-19edef0c2bc9",
                title: "Claude · open-island",
                tool: .claudeCode,
                origin: .live,
                attachmentState: .stale,
                phase: .completed,
                summary: "Recovered transcript",
                updatedAt: now.addingTimeInterval(-64_800),
                jumpTarget: JumpTarget(
                    terminalApp: "Unknown",
                    workspaceName: "open-island",
                    paneTitle: "Claude c9a48d05",
                    workingDirectory: "/tmp/open-island"
                )
            ),
        ]
        let activeProcesses: [ActiveProcessSnapshot] = [
            .init(
                tool: .claudeCode,
                sessionID: nil,
                workingDirectory: "/tmp/open-island",
                terminalTTY: "/dev/ttys002",
                terminalApp: "Ghostty"
            ),
        ]

        let merged = model.monitoring.mergedWithSyntheticClaudeSessions(
            existingSessions: recoveredSessions,
            activeProcesses: activeProcesses,
            now: now
        )

        // With relaxed CWD matching, recovered session matches the process
        // so no synthetic session is created.
        #expect(merged.count == 2)
        #expect(merged.allSatisfy { !$0.id.hasPrefix("claude-process:") })

        let probe = TerminalSessionAttachmentProbe()
        let resolutions = probe.sessionResolutions(
            for: merged,
            ghosttyAvailability: .unavailable(appIsRunning: true),
            terminalAvailability: .available([] as [TerminalSessionAttachmentProbe.TerminalTabSnapshot], appIsRunning: false),
            activeProcesses: activeProcesses,
            now: now
        )

        model.state = SessionState(sessions: merged)
        _ = model.state.reconcileAttachmentStates(resolutions.mapValues(\.attachmentState))
        _ = model.state.reconcileJumpTargets(
            resolutions.reduce(into: [String: JumpTarget]()) { partialResult, entry in
                if let correctedJumpTarget = entry.value.correctedJumpTarget {
                    partialResult[entry.key] = correctedJumpTarget
                }
            }
        )

        let claudeSessions = model.state.sessions.filter { $0.tool == .claudeCode }
        #expect(claudeSessions.count == 2)
    }

    private func listSession(id: String, phase: SessionPhase, updatedAt: Date) -> AgentSession {
        AgentSession(
            id: id,
            title: "Codex · \(id)",
            tool: .codex,
            origin: .live,
            attachmentState: .attached,
            phase: phase,
            summary: phase.displayName,
            updatedAt: updatedAt,
            jumpTarget: JumpTarget(
                terminalApp: "Ghostty",
                workspaceName: id,
                paneTitle: "codex ~/\(id)",
                workingDirectory: "/tmp/\(id)",
                terminalSessionID: "ghostty-\(id)"
            )
        )
    }

    private func placementDiagnostics(mode: OverlayPlacementMode) -> OverlayPlacementDiagnostics {
        OverlayPlacementDiagnostics(
            targetScreenID: mode == .notch ? "display-notch" : "display-topbar",
            targetScreenName: mode == .notch ? "Built-in Display" : "External Display",
            selectionSummary: "test",
            mode: mode,
            screenFrame: NSRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 944),
            safeAreaInsets: NSEdgeInsets(top: mode == .notch ? 37 : 0, left: 0, bottom: 0, right: 0),
            overlayFrame: NSRect(x: 400, y: 820, width: 700, height: 160)
        )
    }
}
