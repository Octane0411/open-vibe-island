import Foundation
import Testing
@testable import OpenIslandCore

struct CodexSessionTrackingTests {
    @Test(arguments: ["start", "completion", "both"])
    func discoveryPreservesAnonymousEvidence(kind: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_793_581_200)
        let file = root.appendingPathComponent("rollout-anonymous.jsonl")
        var lines = [sessionMetaLine(sessionID: "anonymous-discovery", timestamp: "2026-11-02T01:00:00Z", cwd: "/tmp")]
        if kind != "completion" { lines.append(rolloutLine(timestamp: "2026-11-02T01:00:00Z", type: "event_msg", payload: ["type": "task_started"])) }
        if kind != "start" { lines.append(rolloutLine(timestamp: "2026-11-02T01:00:01Z", type: "event_msg", payload: ["type": "task_complete", "last_agent_message": "Done"])) }
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: start], ofItemAtPath: file.path)
        let record = try #require(CodexRolloutDiscovery(rootURL: root).discoverRecentSessions(now: start).first)
        let restored = try JSONDecoder().decode(CodexTrackedSessionRecord.self, from: JSONEncoder().encode(record))
        let evidence = try #require(restored.session.completionEvidence)
        #expect(evidence.codexTurnID == nil)
        #expect(evidence.codexTurnStartedAt == (kind == "completion" ? nil : start.timeIntervalSince1970))
        #expect(evidence.codexTurnCompletedAt == (kind == "start" ? nil : start.addingTimeInterval(1).timeIntervalSince1970))
    }

    @Test(arguments: ["task_started", "user_message"], [false, true])
    func anonymousBoundarySurvivesCompletionAndStartInOnePoll(kind: String, identifiedPreviousTurn: Bool) throws {
        for completesNewTurn in [false, true] {
            let start = Date(timeIntervalSince1970: 1_793_581_200)
            let previousID = identifiedPreviousTurn ? "A" : nil
            var snapshot = CodexRolloutSnapshot(summary: "Prompt: Same", phase: .running, updatedAt: start,
                turnID: previousID, turnStartedAt: start)
            let previous = snapshot
            CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:01Z", type: "event_msg",
                payload: ["type": "task_complete", "last_agent_message": "Prompt: Same"]), to: &snapshot)
            CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:02Z", type: "event_msg",
                payload: ["type": kind, "message": "Same"]), to: &snapshot)
            if completesNewTurn {
                CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:03Z", type: "event_msg",
                    payload: ["type": "task_complete", "last_agent_message": "B done"]), to: &snapshot)
            }
            var session = AgentSession(id: "anonymous-fold", title: "Codex", tool: .codex,
                phase: .completed, summary: "A done", updatedAt: start.addingTimeInterval(1))
            session.completionEvidence = SessionCompletionEvidence(activity: nil, codexTurnID: previousID,
                codexTurnStartedAt: start, codexTurnCompletedAt: start.addingTimeInterval(1))
            var state = SessionState(sessions: [session])
            var boundary: SessionActivityUpdated?
            for event in CodexRolloutReducer.events(from: previous, to: snapshot, sessionID: session.id, transcriptPath: "/tmp/anonymous-fold") {
                #expect(state.accepts(event))
                if case let .activityUpdated(payload) = event {
                    boundary = payload
                    #expect(payload.startsNewTurn == true)
                    #expect(state.acceptsRolloutActivity(payload))
                }
                state.apply(event)
            }
            #expect(state.session(id: session.id)?.phase == (completesNewTurn ? .completed : .running))
            #expect(state.session(id: session.id)?.completionEvidence?.codexTurnID == nil)
            #expect(state.session(id: session.id)?.completionEvidence?.codexTurnStartedAt == start.addingTimeInterval(2).timeIntervalSince1970)
            #expect(CodexRolloutReducer.events(from: snapshot, to: snapshot, sessionID: session.id, transcriptPath: "/tmp/anonymous-fold").isEmpty)
            if completesNewTurn {
                var duplicate = try #require(boundary)
                duplicate.timestamp = start.addingTimeInterval(4)
                #expect(!state.acceptsRolloutActivity(duplicate))
            }
        }
    }

    @Test(arguments: ["task_complete", "turn_aborted", "agent_message", "token_count"])
    func trailingRecordsPreserveProductionCompletionTime(kind: String) throws {
        let start = Date(timeIntervalSince1970: 1_793_581_200)
        var snapshot = CodexRolloutReducer.snapshot(for: [
            rolloutLine(timestamp: "2026-11-02T01:00:00Z", type: "event_msg", payload: ["type": "task_started", "turn_id": "A"]),
            rolloutLine(timestamp: "2026-11-02T01:00:01Z", type: "event_msg", payload: [
                "type": kind, "turn_id": "A", "message": "You've hit your usage limit.", "last_agent_message": "Done",
                "rate_limits": ["rate_limit_reached_type": "tokens"],
            ]),
            rolloutLine(timestamp: "2026-11-02T01:00:04Z", type: "event_msg", payload: ["type": "exec_command_end"]),
        ])
        #expect(snapshot.isCompleted)
        #expect(snapshot.turnCompletedAt == start.addingTimeInterval(1))
        #expect(snapshot.updatedAt == start.addingTimeInterval(4))
        var state = SessionState(sessions: [AgentSession(id: "production-completion", title: "Codex", tool: .codex,
            phase: .running, summary: "Working", updatedAt: start)])
        for event in CodexRolloutReducer.events(from: nil, to: snapshot, sessionID: "production-completion", transcriptPath: "/tmp/test") {
            var bytes = try BridgeCodec.encodeLine(.event(event))
            var cursor = 0
            for envelope in try BridgeCodec.decodeLines(from: &bytes, scanCursor: &cursor) {
                if case let .event(decoded) = envelope {
                    #expect(decoded == event)
                    state.apply(decoded)
                }
            }
        }
        #expect(state.session(id: "production-completion")?.completionEvidence?.codexTurnCompletedAt == start.addingTimeInterval(1).timeIntervalSince1970)
        #expect(state.session(id: "production-completion")?.updatedAt == start.addingTimeInterval(4))
        for boundary in ["user_message", "task_started"] {
            var resumed = snapshot
            CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:05Z", type: "event_msg",
                payload: ["type": boundary, "message": "Next", "turn_id": "B"]), to: &resumed)
            #expect(resumed.turnCompletedAt == nil)
            #expect(!resumed.isCompleted)
        }
        CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:06Z", type: "event_msg",
            payload: ["type": "task_complete", "turn_id": "B"]), to: &snapshot)
        #expect(snapshot.turnCompletedAt == start.addingTimeInterval(6))
    }

    @Test
    func changedCompletionTimeEmitsEvenWithUnchangedSummaryAndTurn() {
        let initial = CodexRolloutReducer.snapshot(for: [
            rolloutLine(timestamp: "2026-11-02T01:00:00Z", type: "event_msg", payload: ["type": "task_started", "turn_id": "A"]),
            rolloutLine(timestamp: "2026-11-02T01:00:01Z", type: "event_msg", payload: ["type": "task_complete", "turn_id": "A", "last_agent_message": "Done"]),
        ])
        var updated = initial
        CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:02Z", type: "event_msg",
            payload: ["type": "task_complete", "turn_id": "A", "last_agent_message": "Done"]), to: &updated)
        let events = CodexRolloutReducer.events(from: initial, to: updated, sessionID: "completed-clock", transcriptPath: "/tmp/test")
        #expect(events.contains {
            if case let .sessionCompleted(payload) = $0 { return payload.codexTurnCompletedAt == updated.turnCompletedAt }
            return false
        })
        #expect(CodexRolloutReducer.events(from: updated, to: updated, sessionID: "completed-clock", transcriptPath: "/tmp/test").isEmpty)
    }

    @Test(arguments: ["empty", "metadata", "partial"])
    func quietPollDoesNotManufactureActivity(contents: String) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let text = contents == "metadata"
            ? rolloutLine(timestamp: "2026-11-02T01:00:00Z", type: "session_meta", payload: ["id": "quiet"]) + "\n"
            : (contents == "partial" ? "{\"type\":\"event_msg\"" : "")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let watcher = CodexRolloutWatcher(pollInterval: 3_600)
        defer { watcher.stop() }
        let recorder = RolloutWireRecorder()
        watcher.eventHandler = { recorder.append($0) }
        let targets = [CodexRolloutWatchTarget(sessionID: "quiet", transcriptPath: file.path)]
        watcher.sync(targets: targets)
        let initial = recorder.events
        for _ in 0..<3 { watcher.sync(targets: targets) }
        #expect(recorder.events == initial)
        if contents != "metadata" { #expect(initial.isEmpty) }
    }

    @Test(arguments: [false, true])
    func boundaryReadFailureKeepsForwardCompletionAndRetries(shortRead: Bool) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let start = rolloutLine(timestamp: "2026-11-02T01:00:02Z", type: "event_msg", payload: ["type": "task_started", "turn_id": "B"])
        let padding = rolloutLine(timestamp: "2026-11-02T01:00:03Z", type: "event_msg", payload: ["type": "agent_message", "message": String(repeating: "x", count: 200_000)])
        let completed = rolloutLine(timestamp: "2026-11-02T01:00:04Z", type: "event_msg", payload: ["type": "task_complete", "turn_id": "B", "last_agent_message": "B done"])
        try ([start, padding, completed].joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        let reader = FailingBoundaryReader(shortRead: shortRead)
        let watcher = CodexRolloutWatcher(pollInterval: 3_600, initialReadLimit: 256,
            initialPromptBootstrapLimit: 128, boundaryReadLimit: 4 * 1_024 * 1_024,
            boundaryChunkReader: { try reader.read($0, offset: $1, count: $2) })
        defer { watcher.stop() }
        let recorder = RolloutWireRecorder()
        watcher.eventHandler = { recorder.append($0) }
        let targets = [CodexRolloutWatchTarget(sessionID: "read-failure", transcriptPath: file.path)]
        watcher.sync(targets: targets)
        #expect(recorder.events.contains { if case let .sessionCompleted(p) = $0 { return p.codexTurnID == "B" }; return false })
        #expect(!recorder.events.contains { if case let .activityUpdated(p) = $0 { return p.startsNewTurn == true }; return false })
        watcher.sync(targets: targets)
        let boundaries = recorder.events.compactMap { event -> SessionActivityUpdated? in
            if case let .activityUpdated(p) = event, p.startsNewTurn == true { return p }; return nil
        }
        #expect(boundaries.map(\.codexTurnID) == ["B"])
        #expect(boundaries.first?.codexTurnStartedAt == Date(timeIntervalSince1970: 1_793_581_202))
        #expect(reader.offsets.count >= 3)
        #expect(reader.offsets.first == reader.offsets.dropFirst(2).first)
        let recovered = recorder.events
        watcher.sync(targets: targets)
        #expect(recorder.events == recovered)
    }

    @Test(arguments: ["different", "unidentified", "missing", "invalid-time"])
    func tailRecoveryCannotBorrowAnotherBoundary(kind: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("rollout.jsonl")
        let old = rolloutLine(timestamp: "2026-11-02T01:00:00Z", type: "event_msg", payload: ["type": "task_started", "turn_id": "A"])
        let boundary = rolloutLine(timestamp: kind == "invalid-time" ? "invalid" : "2026-11-02T01:00:02Z",
            type: "event_msg", payload: kind == "unidentified" ? ["type": "task_started"] : ["type": "task_started", "turn_id": kind == "different" ? "C" : "B"])
        let padding = rolloutLine(timestamp: "2026-11-02T01:00:03Z", type: "event_msg", payload: ["type": "agent_message", "message": String(repeating: "x", count: 2_000)])
        let completion = rolloutLine(timestamp: "2026-11-02T01:00:04Z", type: "event_msg", payload: ["type": "task_complete", "turn_id": "B"])
        try ([old] + (kind == "missing" ? [] : [boundary]) + [padding, completion])
            .joined(separator: "\n").appending("\n").write(to: file, atomically: true, encoding: .utf8)
        let recorder = RolloutWireRecorder()
        let watcher = CodexRolloutWatcher(pollInterval: 3_600, initialReadLimit: 256, initialPromptBootstrapLimit: 128, boundaryReadLimit: 257)
        defer { watcher.stop() }
        watcher.eventHandler = { recorder.append($0) }
        for _ in 0..<20 { watcher.sync(targets: [CodexRolloutWatchTarget(sessionID: "missing-start", transcriptPath: file.path)]) }
        #expect(recorder.events.contains { if case .sessionCompleted = $0 { return true }; return false })
        #expect(!recorder.events.contains { if case let .activityUpdated(p) = $0 { return p.startsNewTurn == true }; return false })
        let start = Date(timeIntervalSince1970: 1_793_581_200)
        let recovered = try #require(recorder.events.compactMap { event -> SessionCompleted? in
            if case let .sessionCompleted(payload) = event { return payload }; return nil
        }.last)
        #expect(recovered.codexTurnStartedAt == nil)
        for delayedIdle in [false, true] {
            var state = SessionState(sessions: [AgentSession(id: "missing-start", title: "Codex", tool: .codex,
                phase: .running, summary: "A working", updatedAt: start)])
            let first = AgentEvent.sessionCompleted(SessionCompleted(sessionID: "missing-start", summary: "A done",
                timestamp: start.addingTimeInterval(1), codexTurnID: "A"))
            let deliveries = RolloutWireRecorder()
            let relay = WatchNotificationRelay(eventSink: { event in
                if case .sessionCompleted = event { deliveries.append(first) }
            })
            state.apply(first)
            relay.notifyEvent(first, session: state.session(id: "missing-start"))
            if delayedIdle {
                state.apply(.activityUpdated(SessionActivityUpdated(sessionID: "missing-start", summary: "Idle",
                    phase: .completed, timestamp: start.addingTimeInterval(5), isStatusObservation: true)))
            }
            #expect(state.accepts(.sessionCompleted(recovered)))
            #expect(state.isNewCompletion(recovered))
            state.apply(.sessionCompleted(recovered))
            relay.notifyEvent(.sessionCompleted(recovered), session: state.session(id: "missing-start"))
            #expect(state.session(id: "missing-start")?.completionEvidence?.codexTurnID == "B")
            #expect(state.session(id: "missing-start")?.updatedAt == start.addingTimeInterval(delayedIdle ? 5 : 4))
            #expect(deliveries.events.count == 2)
            #expect(!state.isNewCompletion(recovered))
            #expect(!state.accepts(first))
            let delayedOld = AgentEvent.sessionCompleted(SessionCompleted(sessionID: "missing-start", summary: "Old A",
                timestamp: start.addingTimeInterval(10), codexTurnID: "A", codexTurnCompletedAt: start.addingTimeInterval(1)))
            #expect(!state.accepts(delayedOld))
            for phase in [SessionPhase.running, .waitingForApproval] {
                var current = try #require(state.session(id: "missing-start"))
                current.phase = phase
                let active = SessionState(sessions: [current])
                let later = AgentEvent.sessionCompleted(SessionCompleted(sessionID: "missing-start", summary: "Unknown turn",
                    timestamp: start.addingTimeInterval(10), codexTurnID: "C"))
                #expect(!active.accepts(later))
            }
        }
    }

    @Test(arguments: [false, true])
    func tailBoundarySearchSurvivesPartialLinesAndReplacesObsoleteSearch(truncate: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("rollout.jsonl")
        let startedB = rolloutLine(timestamp: "2026-11-02T01:00:02Z", type: "event_msg", payload: ["type": "task_started", "turn_id": "B"])
        // A single oversized record must not grow search memory indefinitely.
        let padding = rolloutLine(timestamp: "2026-11-02T01:00:03Z", type: "event_msg", payload: ["type": "agent_message", "message": String(repeating: "x", count: 1_100_000)])
        let completedB = rolloutLine(timestamp: "2026-11-02T01:00:04Z", type: "event_msg", payload: ["type": "task_complete", "turn_id": "B"])
        let partial = "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\""
        try ([startedB, padding, completedB].joined(separator: "\n") + "\n" + partial).write(to: file, atomically: true, encoding: .utf8)
        let recorder = RolloutWireRecorder()
        let watcher = CodexRolloutWatcher(pollInterval: 3_600, initialReadLimit: 512, initialPromptBootstrapLimit: 128, boundaryReadLimit: 64 * 1_024)
        defer { watcher.stop() }
        watcher.eventHandler = { recorder.append($0) }
        let targets = [CodexRolloutWatchTarget(sessionID: "search-change", transcriptPath: file.path)]
        watcher.sync(targets: targets)
        if truncate {
            let startedC = rolloutLine(timestamp: "2026-11-02T01:00:06Z", type: "event_msg", payload: ["type": "task_started", "turn_id": "C"])
            let completedC = rolloutLine(timestamp: "2026-11-02T01:00:07Z", type: "event_msg", payload: ["type": "task_complete", "turn_id": "C"])
            try (startedC + "\n" + completedC + "\n").write(to: file, atomically: true, encoding: .utf8)
        }
        for _ in 0..<24 { watcher.sync(targets: targets) }
        let boundaries = recorder.events.compactMap { event -> SessionActivityUpdated? in
            if case let .activityUpdated(p) = event, p.startsNewTurn == true { return p }; return nil
        }
        #expect(boundaries.map(\.codexTurnID) == [truncate ? "C" : "B"])
        #expect(boundaries.first?.codexTurnStartedAt == Date(timeIntervalSince1970: 1_793_581_200 + (truncate ? 6 : 2)))
    }

    @Test(arguments: [false, true], [false, true])
    func tailBootstrapRecoversMatchingTurnBeforeCompletion(completedBeforeAttach: Bool, delayedStatus: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("rollout.jsonl")
        let start = Date(timeIntervalSince1970: 1_793_581_200)
        let started = rolloutLine(timestamp: "2026-11-02T01:00:02Z", type: "event_msg", payload: ["type": "task_started", "turn_id": "B"])
        let padding = rolloutLine(timestamp: "2026-11-02T01:00:03Z", type: "event_msg", payload: ["type": "agent_message", "message": String(repeating: "x", count: 200_000)])
        let activity = rolloutLine(timestamp: "2026-11-02T01:00:03Z", type: "event_msg", payload: ["type": "agent_message", "message": "B working"])
        let completed = rolloutLine(timestamp: "2026-11-02T01:00:04Z", type: "event_msg", payload: ["type": "task_complete", "turn_id": "B", "last_agent_message": "B done"])
        let lines = [started, padding, activity] + (completedBeforeAttach ? [completed] : [])
        try lines.joined(separator: "\n").appending("\n").write(to: file, atomically: true, encoding: .utf8)
        let recorder = RolloutWireRecorder()
        let watcher = CodexRolloutWatcher(pollInterval: 3_600, initialReadLimit: 512, initialPromptBootstrapLimit: 128,
                                          boundaryReadLimit: 64 * 1_024)
        defer { watcher.stop() }
        watcher.eventHandler = { recorder.append($0) }
        let targets = [CodexRolloutWatchTarget(sessionID: "tail-completion", transcriptPath: file.path)]
        watcher.sync(targets: targets)
        if !completedBeforeAttach {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((completed + "\n").utf8))
        }
        // Force several bounded polls with no timer or sleeps. Recovery must
        // continue even when no further bytes are appended after completion.
        for _ in 0..<8 { watcher.sync(targets: targets) }
        var state = SessionState(sessions: [AgentSession(id: "tail-completion", title: "Codex", tool: .codex,
            phase: .running, summary: "A working", updatedAt: start)])
        state.apply(.sessionCompleted(SessionCompleted(sessionID: "tail-completion", summary: "A done", timestamp: start.addingTimeInterval(1), codexTurnID: "A")))
        if delayedStatus {
            state.apply(.activityUpdated(SessionActivityUpdated(sessionID: "tail-completion", summary: "Idle", phase: .completed,
                timestamp: start.addingTimeInterval(5), isStatusObservation: true)))
        }
        let deliveries = RolloutWireRecorder()
        let relay = WatchNotificationRelay(eventSink: { event in
            if case .sessionCompleted = event { deliveries.append(.sessionCompleted(SessionCompleted(sessionID: "tail-completion", summary: "Delivered", timestamp: start))) }
        })
        let events = recorder.events
        let boundary = try #require(events.compactMap { event -> SessionActivityUpdated? in
            if case let .activityUpdated(payload) = event, payload.startsNewTurn == true { return payload }; return nil
        }.last)
        #expect(boundary.codexTurnID == "B")
        #expect(boundary.codexTurnStartedAt == start.addingTimeInterval(2))
        for _ in 0..<2 {
            for event in events {
                if state.accepts(event) {
                    if case let .activityUpdated(payload) = event, !state.acceptsRolloutActivity(payload) { continue }
                    state.apply(event)
                    relay.notifyEvent(event, session: state.session(id: "tail-completion"))
                } else {
                    state.applyRejectedEvent(event)
                    if case let .sessionCompleted(payload) = event { relay.notifyLateCompletion(payload, session: state.session(id: "tail-completion")) }
                }
            }
        }
        #expect(state.session(id: "tail-completion")?.completionEvidence?.codexTurnID == "B")
        #expect(state.session(id: "tail-completion")?.phase == .completed)
        #expect(state.session(id: "tail-completion")?.summary == (delayedStatus ? "Idle" : "B done"))
        #expect(deliveries.events.count == 1)
    }

    @Test
    func discoveredCompletedTurnRetainsEvidenceForDelayedNextBoundary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("rollout-evidence.jsonl")
        let start = Date(timeIntervalSince1970: 1_793_581_200)
        let lines = [
            sessionMetaLine(sessionID: "discovered-evidence", timestamp: "2026-11-02T01:00:00Z", cwd: "/tmp"),
            rolloutLine(timestamp: "2026-11-02T01:00:00Z", type: "event_msg", payload: ["type": "task_started", "turn_id": "A"]),
            rolloutLine(timestamp: "2026-11-02T01:00:01Z", type: "event_msg", payload: ["type": "task_complete", "turn_id": "A", "last_agent_message": "A done"]),
            rolloutLine(timestamp: "2026-11-02T01:00:04Z", type: "event_msg", payload: ["type": "exec_command_end"]),
        ]
        try lines.joined(separator: "\n").appending("\n").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: start], ofItemAtPath: file.path)
        let record = try #require(CodexRolloutDiscovery(rootURL: root).discoverRecentSessions(now: start).first)
        #expect(record.session.completionEvidence?.codexTurnStartedAt == start.timeIntervalSince1970)
        #expect(record.updatedAt == start.addingTimeInterval(4))
        #expect(record.session.completionEvidence?.codexTurnCompletedAt == start.addingTimeInterval(1).timeIntervalSince1970)
        var state = SessionState(sessions: [record.session])
        state.apply(.permissionRequested(PermissionRequested(sessionID: record.sessionID,
            request: PermissionRequest(title: "Tool", summary: "Approve", affectedPath: ""), timestamp: start.addingTimeInterval(3))))
        state.apply(.activityUpdated(SessionActivityUpdated(sessionID: record.sessionID, summary: "Idle", phase: .completed,
            timestamp: start.addingTimeInterval(5), isStatusObservation: true)))
        let boundary = AgentEvent.activityUpdated(SessionActivityUpdated(sessionID: record.sessionID, summary: "B started", phase: .running,
            timestamp: start.addingTimeInterval(4), codexTurnID: "B", startsNewTurn: true, codexTurnStartedAt: start.addingTimeInterval(2)))
        #expect(!state.accepts(boundary))
        state.applyRejectedEvent(boundary)
        #expect(state.session(id: record.sessionID)?.completionEvidence?.codexTurnID == "B")
        #expect(state.session(id: record.sessionID)?.completionEvidence?.activity == start.addingTimeInterval(3).timeIntervalSince1970)
        #expect(state.session(id: record.sessionID)?.summary == "Idle")
    }

    @Test(arguments: [false, true], [false, true])
    func completedTurnCanFollowAnotherTurnInOnePoll(splitPoll: Bool, interrupted: Bool) throws {
        let start = Date(timeIntervalSince1970: 1_793_581_200)
        var session = AgentSession(id: "folded", title: "Codex", tool: .codex,
                                   phase: .completed, summary: "Done", updatedAt: start)
        session.completionEvidence = SessionCompletionEvidence(activity: nil, codexTurnID: "A")
        var state = SessionState(sessions: [session])
        var snapshot = CodexRolloutSnapshot(summary: "Done", phase: .completed, updatedAt: start,
                                           isCompleted: true, turnID: "A")
        var previous = snapshot
        var events: [AgentEvent] = []
        CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:01Z", type: "event_msg",
                                                   payload: ["type": "task_started", "turn_id": "B"]), to: &snapshot)
        if splitPoll {
            events += CodexRolloutReducer.events(from: previous, to: snapshot, sessionID: session.id, transcriptPath: "/tmp/folded")
            previous = snapshot
        }
        CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:02Z", type: "event_msg",
                                                   payload: ["type": interrupted ? "turn_aborted" : "task_complete", "turn_id": "B", "last_agent_message": "Done"]), to: &snapshot)
        events += CodexRolloutReducer.events(from: previous, to: snapshot, sessionID: session.id, transcriptPath: "/tmp/folded")
        var sawBoundary = false
        for event in events {
            if case let .activityUpdated(payload) = event {
                sawBoundary = payload.phase == .running && payload.codexTurnID == "B" && payload.startsNewTurn == true
                #expect(payload.codexTurnStartedAt == start.addingTimeInterval(1))
            }
            if case .sessionCompleted = event { #expect(sawBoundary) }
            #expect(state.accepts(event))
            state.apply(event)
        }
        let completed = try #require(state.session(id: session.id))
        #expect(completed.phase == .completed)
        #expect(completed.completionEvidence?.codexTurnID == "B")
        #expect(completed.completionEvidence?.codexTurnStartedAt == start.addingTimeInterval(1).timeIntervalSince1970)
        #expect(completed.lastCompletionAt == snapshot.updatedAt)
        #expect(CodexRolloutReducer.events(from: snapshot, to: snapshot, sessionID: session.id, transcriptPath: "/tmp/folded").isEmpty)
        let stale = AgentEvent.sessionCompleted(SessionCompleted(sessionID: session.id, summary: "Old A",
                                                                 timestamp: start.addingTimeInterval(10), codexTurnID: "A"))
        #expect(!state.accepts(stale))
        state.apply(stale)
        #expect(state.session(id: session.id) == completed)
    }

    @Test(arguments: ["task_complete", "turn_aborted"])
    func completionCannotBorrowAnotherTurnsStart(type: String) {
        var snapshot = CodexRolloutReducer.snapshot(for: [rolloutLine(timestamp: "2026-11-02T01:00:01Z", type: "event_msg",
                                                                      payload: ["type": "task_started", "turn_id": "A"])])
        let previous = snapshot
        CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:02Z", type: "event_msg",
                                                   payload: ["type": type, "turn_id": "B"]), to: &snapshot)
        #expect(snapshot.turnStartedAt == nil)
        let events = CodexRolloutReducer.events(from: previous, to: snapshot, sessionID: "unobserved", transcriptPath: "/tmp/unobserved")
        #expect(!events.contains { if case .activityUpdated = $0 { return true }; return false })
    }

    @Test
    func sameTurnRunningSnapshotDoesNotInventANewBoundary() throws {
        let completed = CodexRolloutSnapshot(summary: "Done", phase: .completed, isCompleted: true, turnID: "A")
        let running = CodexRolloutSnapshot(summary: "Tool", phase: .running, turnID: "A")
        let event = try #require(CodexRolloutReducer.events(from: completed, to: running, sessionID: "same-turn", transcriptPath: "/tmp/same-turn").last)
        guard case let .activityUpdated(payload) = event else { Issue.record("Expected running activity"); return }
        #expect(payload.startsNewTurn != true)
    }

    @Test
    func rolloutCarriesTurnIdentityAndEmitsIdenticalSuccessiveResults() throws {
        var snapshot = CodexRolloutSnapshot()
        var previous: CodexRolloutSnapshot?
        for id in ["A", "B"] {
            CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:00Z", type: "event_msg", payload: [
                "type": "task_started", "turn_id": id
            ]), to: &snapshot)
            CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:01Z", type: "event_msg", payload: [
                "type": "user_message", "message": "Do it"
            ]), to: &snapshot)
            let activity = try #require(CodexRolloutReducer.events(from: nil, to: snapshot, sessionID: "turns", transcriptPath: "/tmp/rollout").last)
            guard case let .activityUpdated(payload) = activity else { Issue.record("Expected activity"); return }
            #expect(payload.codexTurnID == id)
            CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:02Z", type: "event_msg", payload: [
                "type": "task_complete", "turn_id": id, "last_agent_message": "Done"
            ]), to: &snapshot)
            let event = try #require(CodexRolloutReducer.events(from: previous, to: snapshot, sessionID: "turns", transcriptPath: "/tmp/rollout").last)
            guard case let .sessionCompleted(completion) = event else { Issue.record("Expected completion for each turn"); return }
            #expect(completion.codexTurnID == id)
            #expect(try JSONDecoder().decode(AgentEvent.self, from: JSONEncoder().encode(event)) == event)
            previous = snapshot
        }
        CodexRolloutReducer.apply(line: rolloutLine(timestamp: "2026-11-02T01:00:03Z", type: "event_msg", payload: [
            "type": "user_message", "message": "Legacy next prompt"
        ]), to: &snapshot)
        #expect(snapshot.turnID == nil)
    }
    @Test
    func desktopContextDoesNotReplaceRealPromptsAndQuestionRepliesRemainReadable() {
        let context = #"<external_codex_apps_open_page>{"page_id":null}</external_codex_apps_open_page>"#
        let reply = #"<send_user_message_question_reply>[{"questionItemId":"private-id","question":"Which view?","answer":"Board view"}]</send_user_message_question_reply>"#
        let snapshot = CodexRolloutReducer.snapshot(for: [
            rolloutLine(timestamp: "2026-11-02T01:00:00Z", type: "response_item", payload: [
                "type": "message", "role": "user", "content": [["type": "input_text", "text": context], ["type": "input_text", "text": "Build a task board"]]
            ]),
            rolloutLine(timestamp: "2026-11-02T01:00:01Z", type: "event_msg", payload: ["type": "user_message", "message": context]),
            rolloutLine(timestamp: "2026-11-02T01:00:02Z", type: "event_msg", payload: ["type": "user_message", "message": reply]),
        ])
        #expect(snapshot.initialUserPrompt == "Build a task board")
        #expect(snapshot.lastUserPrompt == "Board view")
        #expect(CodexRolloutReducer.userVisiblePromptSegment(from: context + "\nPlease fix jumping") == "Please fix jumping")
        let browserContext = #"<in-app-browser-context source="ambient-ui-state">Current tab metadata</in-app-browser-context>"#
        #expect(CodexRolloutReducer.userVisiblePromptSegment(from: browserContext) == nil)
        #expect(CodexRolloutReducer.userVisiblePromptSegment(from: browserContext + "\nRead this page") == "Read this page")
        let attachmentPrompt = "# Files mentioned by the user:\nScreenshot.png\n## My request:\nFix this session title"
        #expect(CodexRolloutReducer.userVisiblePromptSegment(from: attachmentPrompt) == "Fix this session title")
        #expect(CodexRolloutReducer.userVisiblePromptSegment(from: "<send_user_message_question_reply>truncated") == nil)
        #expect(CodexRolloutReducer.userVisiblePromptSegment(from: "Explain <external_codex_apps_open_page> in this example") != nil)

        let cached = CodexTrackedSessionRecord(sessionID: "cached", title: "Codex · project", summary: "Thinking", phase: .running, updatedAt: .now, codexMetadata: .init(initialUserPrompt: context, lastUserPrompt: reply))
        #expect(cached.restorableSession.initialUserPromptText == nil)
        #expect(cached.restorableSession.latestUserPromptText == "Board view")
    }

    @Test
    func codexSessionStoreRoundTripsTrackedSessions() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-tracking-\(UUID().uuidString)", isDirectory: true)
        let fileURL = rootURL.appendingPathComponent("session-terminals.json")
        let store = CodexSessionStore(fileURL: fileURL)

        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let records = [
            CodexTrackedSessionRecord(
                sessionID: "codex-session-1",
                title: "Codex · open-island",
                origin: .live,
                attachmentState: .attached,
                summary: "Inspecting rollout watcher.",
                phase: .running,
                updatedAt: Date(timeIntervalSince1970: 1_000),
                jumpTarget: JumpTarget(
                    terminalApp: "Ghostty",
                    workspaceName: "open-island",
                    paneTitle: "codex ~/Personal/open-island"
                ),
                codexMetadata: CodexSessionMetadata(
                    transcriptPath: "/tmp/rollout.jsonl",
                    initialUserPrompt: "Start by checking the rollout watcher.",
                    lastUserPrompt: "Check the rollout watcher state.",
                    lastAssistantMessage: "Inspecting rollout watcher.",
                    currentTool: "exec_command",
                    currentCommandPreview: "git status -sb"
                )
            )
        ]

        try store.save(records)
        let reloaded = try store.load()

        #expect(reloaded == records)
        #expect(reloaded.first?.session.codexMetadata?.transcriptPath == "/tmp/rollout.jsonl")
        #expect(reloaded.first?.session.codexMetadata?.initialUserPrompt == "Start by checking the rollout watcher.")
        #expect(reloaded.first?.session.codexMetadata?.lastUserPrompt == "Check the rollout watcher state.")
        #expect(reloaded.first?.session.origin == .live)
        #expect(reloaded.first?.session.attachmentState == .attached)
    }

    @Test
    func codexTrackedSessionRecordRejectsDemoAndLegacyMockSessions() {
        let liveRecord = CodexTrackedSessionRecord(
            sessionID: "codex-live-1",
            title: "Codex · live",
            origin: .live,
            attachmentState: .attached,
            summary: "Working",
            phase: .running,
            updatedAt: .now
        )
        let demoRecord = CodexTrackedSessionRecord(
            sessionID: "codex-demo-1",
            title: "Codex · demo",
            origin: .demo,
            attachmentState: .attached,
            summary: "Working",
            phase: .running,
            updatedAt: .now
        )
        let legacyMockRecord = CodexTrackedSessionRecord(
            sessionID: "codex-backend-server",
            title: "backend server",
            summary: "REST endpoints built. Tests are green.",
            phase: .completed,
            updatedAt: .now
        )
        let debugScenarioRecord = CodexTrackedSessionRecord(
            sessionID: "session-approval",
            title: "Codex · open-island",
            origin: .live,
            attachmentState: .attached,
            summary: "Approval needed",
            phase: .waitingForApproval,
            updatedAt: .now
        )

        #expect(liveRecord.shouldRestoreToLiveState)
        #expect(!demoRecord.shouldRestoreToLiveState)
        #expect(!legacyMockRecord.shouldRestoreToLiveState)
        #expect(!debugScenarioRecord.shouldRestoreToLiveState)
    }

    @Test
    func codexRestorableSessionAlwaysStartsStale() {
        let record = CodexTrackedSessionRecord(
            sessionID: "codex-live-1",
            title: "Codex · open-island",
            origin: .live,
            attachmentState: .attached,
            summary: "Working",
            phase: .running,
            updatedAt: .now
        )

        #expect(record.session.attachmentState == .attached)
        #expect(record.restorableSession.attachmentState == .stale)
    }

    @Test
    func codexSessionStoreLoadsLegacyRecordsWithoutAttachmentState() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-legacy-tracking-\(UUID().uuidString)", isDirectory: true)
        let fileURL = rootURL.appendingPathComponent("session-terminals.json")
        let store = CodexSessionStore(fileURL: fileURL)

        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let legacyJSON = """
        [
          {
            "codexMetadata" : {
              "currentTool" : "exec_command",
              "lastAssistantMessage" : "Inspecting rollout watcher.",
              "transcriptPath" : "/tmp/rollout.jsonl"
            },
            "origin" : "live",
            "phase" : "running",
            "sessionID" : "codex-session-legacy",
            "summary" : "Inspecting rollout watcher.",
            "title" : "Codex · open-island",
            "updatedAt" : "1970-01-01T00:16:40Z"
          }
        ]
        """
        try legacyJSON.write(to: fileURL, atomically: true, encoding: .utf8)

        let records = try store.load()

        #expect(records.count == 1)
        #expect(records.first?.attachmentState == .stale)
        #expect(records.first?.session.attachmentState == .stale)
    }

    @Test
    func codexRolloutReducerTracksPromptCommandAndCompletion() {
        let initialLines = [
            rolloutLine(
                timestamp: "2026-04-02T04:03:44.500Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Check the rollout watcher status.",
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:44.894Z",
                type: "response_item",
                payload: [
                    "type": "function_call",
                    "name": "exec_command",
                    "arguments": "{\"cmd\":\"git status -sb\"}",
                ]
            ),
        ]
        let initialSnapshot = CodexRolloutReducer.snapshot(for: initialLines)
        let initialEvents = CodexRolloutReducer.events(
            from: nil,
            to: initialSnapshot,
            sessionID: "codex-session-1",
            transcriptPath: "/tmp/rollout.jsonl"
        )

        #expect(initialSnapshot.initialUserPrompt == "Check the rollout watcher status.")
        #expect(initialSnapshot.lastUserPrompt == "Check the rollout watcher status.")
        #expect(initialSnapshot.currentTool == "exec_command")
        #expect(initialSnapshot.currentCommandPreview == "git status -sb")
        #expect(initialEvents.contains(where: { $0.trackedMetadataUpdate?.codexMetadata.initialUserPrompt == "Check the rollout watcher status." }))
        #expect(initialEvents.contains(where: { $0.trackedMetadataUpdate?.codexMetadata.lastUserPrompt == "Check the rollout watcher status." }))
        #expect(initialEvents.contains(where: { $0.trackedMetadataUpdate?.codexMetadata.currentCommandPreview == "git status -sb" }))
        #expect(initialEvents.contains(where: { $0.trackedActivityUpdate?.summary == "Running command." }))

        let finalSnapshot = CodexRolloutReducer.snapshot(
            for: initialLines + [
                rolloutLine(
                    timestamp: "2026-04-02T04:03:45.000Z",
                    type: "event_msg",
                    payload: [
                        "type": "agent_message",
                        "message": "Inspecting README and current hooks config.",
                    ]
                ),
                rolloutLine(
                    timestamp: "2026-04-02T04:03:46.000Z",
                    type: "event_msg",
                    payload: [
                        "type": "task_complete",
                        "last_agent_message": "Rollout watcher is wired and verified.",
                    ]
                ),
            ]
        )
        let finalEvents = CodexRolloutReducer.events(
            from: initialSnapshot,
            to: finalSnapshot,
            sessionID: "codex-session-1",
            transcriptPath: "/tmp/rollout.jsonl"
        )

        #expect(finalSnapshot.phase == .completed)
        #expect(finalSnapshot.currentTool == nil)
        #expect(finalSnapshot.currentCommandPreview == nil)
        #expect(finalEvents.contains(where: { $0.trackedSessionCompletion?.summary == "Rollout watcher is wired and verified." }))
        #expect(finalEvents.contains(where: { $0.trackedSessionCompletion?.isInterrupt != true }))
        #expect(finalEvents.contains(where: { $0.trackedMetadataUpdate?.codexMetadata.currentTool == nil }))
        #expect(finalEvents.contains(where: { $0.trackedMetadataUpdate?.codexMetadata.currentCommandPreview == nil }))
    }

    @Test
    func codexRolloutReducerAlignsCodexResponseItemStatuses() {
        var snapshot = CodexRolloutSnapshot()

        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:44.500Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Check the Codex statuses.",
                ]
            ),
            to: &snapshot
        )
        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "response_item",
                payload: [
                    "type": "reasoning",
                    "summary": [],
                ]
            ),
            to: &snapshot
        )

        #expect(snapshot.currentTool == nil)
        #expect(snapshot.currentCommandPreview == nil)
        #expect(snapshot.summary == "Thinking.")

        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:46.000Z",
                type: "response_item",
                payload: [
                    "type": "web_search_call",
                    "status": "completed",
                    "action": [
                        "type": "search",
                        "query": "Codex rollout ResponseItem",
                    ],
                ]
            ),
            to: &snapshot
        )

        #expect(snapshot.currentTool == "web_search")
        #expect(snapshot.currentCommandPreview == "Codex rollout ResponseItem")
        #expect(snapshot.summary == "Running web search.")

        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:47.000Z",
                type: "response_item",
                payload: [
                    "type": "function_call_output",
                    "call_id": "call-1",
                    "output": "done",
                ]
            ),
            to: &snapshot
        )

        #expect(snapshot.currentTool == nil)
        #expect(snapshot.currentCommandPreview == nil)
        #expect(snapshot.summary == "Thinking.")

        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:48.000Z",
                type: "response_item",
                payload: [
                    "type": "image_generation_call",
                    "id": "ig-1",
                    "status": "completed",
                    "revised_prompt": "A status diagram",
                    "result": "base64",
                ]
            ),
            to: &snapshot
        )

        #expect(snapshot.currentTool == "image_generation")
        #expect(snapshot.currentCommandPreview == "A status diagram")
        #expect(snapshot.summary == "Running image generation.")

        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:49.000Z",
                type: "response_item",
                payload: [
                    "type": "local_shell_call",
                    "status": "in_progress",
                    "action": [
                        "type": "exec",
                        "command": ["zsh", "-lc", "swift test --filter CodexSessionTrackingTests"],
                    ],
                ]
            ),
            to: &snapshot
        )

        #expect(snapshot.currentTool == "exec_command")
        #expect(snapshot.currentCommandPreview == "swift test --filter CodexSessionTrackingTests")
        #expect(snapshot.summary == "Running command.")

        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:50.000Z",
                type: "response_item",
                payload: [
                    "type": "tool_search_call",
                    "execution": "search docs",
                    "arguments": [
                        "query": "Codex EventMsg",
                    ],
                ]
            ),
            to: &snapshot
        )

        #expect(snapshot.currentTool == "tool_search")
        #expect(snapshot.currentCommandPreview == "search docs")
        #expect(snapshot.summary == "Running tool search.")
    }

    @Test
    func codexRolloutReducerAlignsCodexEventMessageStatuses() {
        var snapshot = CodexRolloutSnapshot()

        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:44.500Z",
                type: "event_msg",
                payload: [
                    "type": "exec_command_begin",
                    "command": ["zsh", "-lc", "git status -sb"],
                ]
            ),
            to: &snapshot
        )

        #expect(snapshot.currentTool == "exec_command")
        #expect(snapshot.currentCommandPreview == "git status -sb")
        #expect(snapshot.summary == "Running command.")

        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "event_msg",
                payload: [
                    "type": "exec_command_end",
                    "command": ["zsh", "-lc", "git status -sb"],
                    "stdout": "",
                    "stderr": "",
                    "exit_code": 0,
                    "status": "completed",
                ]
            ),
            to: &snapshot
        )

        #expect(snapshot.currentTool == nil)
        #expect(snapshot.currentCommandPreview == nil)
        #expect(snapshot.summary == "Thinking.")

        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:46.000Z",
                type: "event_msg",
                payload: [
                    "type": "terminal_interaction",
                    "stdin": "y\n",
                ]
            ),
            to: &snapshot
        )

        #expect(snapshot.currentTool == "write_stdin")
        #expect(snapshot.currentCommandPreview == "y")
        #expect(snapshot.summary == "Running input.")

        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:47.000Z",
                type: "event_msg",
                payload: [
                    "type": "patch_apply_begin",
                    "changes": [
                        "Sources/OpenIslandCore/CodexSessionTracking.swift": [:],
                    ],
                ]
            ),
            to: &snapshot
        )

        #expect(snapshot.currentTool == "apply_patch")
        #expect(snapshot.currentCommandPreview == "CodexSessionTracking.swift")
        #expect(snapshot.summary == "Running patch.")

        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:48.000Z",
                type: "event_msg",
                payload: [
                    "type": "patch_apply_end",
                    "success": true,
                    "changes": [
                        "Sources/OpenIslandCore/CodexSessionTracking.swift": [:],
                    ],
                    "status": "completed",
                ]
            ),
            to: &snapshot
        )

        #expect(snapshot.currentTool == nil)
        #expect(snapshot.summary == "Thinking.")

        CodexRolloutReducer.apply(
            line: rolloutLine(
                timestamp: "2026-04-02T04:03:49.000Z",
                type: "event_msg",
                payload: [
                    "type": "web_search_end",
                    "query": "Codex statuses",
                    "action": [
                        "type": "find_in_page",
                        "pattern": "ResponseItem",
                        "url": "https://github.com/openai/codex",
                    ],
                ]
            ),
            to: &snapshot
        )

        #expect(snapshot.currentTool == "web_search")
        #expect(snapshot.currentCommandPreview == "'ResponseItem' in https://github.com/openai/codex")
        #expect(snapshot.summary == "Running web search.")
    }

    @Test
    func codexRolloutReducerKeepsCompletionAfterTrailingToolEvents() {
        let snapshot = CodexRolloutReducer.snapshot(for: [
            rolloutLine(
                timestamp: "2026-04-02T04:03:44.500Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Finish this turn.",
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "event_msg",
                payload: [
                    "type": "task_complete",
                    "last_agent_message": "Final answer stays visible.",
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:46.000Z",
                type: "event_msg",
                payload: [
                    "type": "exec_command_end",
                    "command": ["zsh", "-lc", "git status -sb"],
                    "stdout": "",
                    "stderr": "",
                    "exit_code": 0,
                    "status": "completed",
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:47.000Z",
                type: "response_item",
                payload: [
                    "type": "function_call_output",
                    "call_id": "call-1",
                    "output": "done",
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:48.000Z",
                type: "event_msg",
                payload: [
                    "type": "patch_apply_end",
                    "success": true,
                    "changes": [:],
                    "status": "completed",
                ]
            ),
        ])

        #expect(snapshot.phase == .completed)
        #expect(snapshot.isCompleted)
        #expect(!snapshot.isInterrupted)
        #expect(snapshot.currentTool == nil)
        #expect(snapshot.currentCommandPreview == nil)
        #expect(snapshot.summary == "Final answer stays visible.")
        #expect(snapshot.updatedAt == Date(timeIntervalSince1970: 1_775_102_628))
    }

    @Test
    func codexRolloutReducerMarksTurnAbortedAsInterruptedCompletion() {
        let initialSnapshot = CodexRolloutReducer.snapshot(for: [
            rolloutLine(
                timestamp: "2026-04-02T04:03:44.500Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Inspect the completion notification behavior.",
                ]
            ),
        ])
        let interruptedSnapshot = CodexRolloutReducer.snapshot(for: [
            rolloutLine(
                timestamp: "2026-04-02T04:03:44.500Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Inspect the completion notification behavior.",
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "event_msg",
                payload: [
                    "type": "turn_aborted",
                    "reason": "interrupted",
                ]
            ),
        ])
        let events = CodexRolloutReducer.events(
            from: initialSnapshot,
            to: interruptedSnapshot,
            sessionID: "codex-session-1",
            transcriptPath: "/tmp/rollout.jsonl"
        )

        #expect(interruptedSnapshot.phase == .completed)
        #expect(interruptedSnapshot.isInterrupted)
        #expect(events.contains(where: {
            $0.trackedSessionCompletion?.summary == "Codex turn was interrupted."
                && $0.trackedSessionCompletion?.isInterrupt == true
        }))
    }

    @Test
    func codexRolloutReducerMarksUsageLimitMessageAsCompleted() {
        let initialSnapshot = CodexRolloutReducer.snapshot(for: [
            rolloutLine(
                timestamp: "2026-04-02T04:03:44.500Z",
                type: "event_msg",
                payload: [
                    "type": "agent_reasoning",
                ]
            ),
        ])
        let quotaSnapshot = CodexRolloutReducer.snapshot(for: [
            rolloutLine(
                timestamp: "2026-04-02T04:03:44.500Z",
                type: "event_msg",
                payload: [
                    "type": "agent_reasoning",
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "event_msg",
                payload: [
                    "type": "agent_message",
                    "message": "你已达到使用上限。升级套餐或充值额度以继续，或在 15:25 后重试。",
                ]
            ),
        ])
        let events = CodexRolloutReducer.events(
            from: initialSnapshot,
            to: quotaSnapshot,
            sessionID: "codex-session-quota",
            transcriptPath: "/tmp/rollout.jsonl"
        )

        #expect(quotaSnapshot.phase == .completed)
        #expect(quotaSnapshot.isCompleted)
        #expect(!quotaSnapshot.isInterrupted)
        #expect(events.contains(where: {
            $0.trackedSessionCompletion?.summary.contains("你已达到使用上限") == true
        }))
    }

    @Test
    func codexRolloutReducerDetectsEnglishUsageLimitMessages() {
        #expect(CodexRolloutReducer.isTerminalFailureMessage(
            "You've reached your usage limit. Try again later."
        ))
        #expect(!CodexRolloutReducer.isTerminalFailureMessage(
            "I'll inspect the Grafana panel next."
        ))
    }

    @Test
    func codexArchivedSessionIndexParsesRolloutFilenames() {
        let sessionID = CodexArchivedSessionIndex.sessionID(
            fromArchivedRolloutFilename: "rollout-2026-06-23T14-37-26-019ef332-b281-7292-874f-4cf8787fb4b8.jsonl"
        )
        #expect(sessionID == "019ef332-b281-7292-874f-4cf8787fb4b8")

        let futureSessionID = CodexArchivedSessionIndex.sessionID(
            fromArchivedRolloutFilename: "rollout-2026-08-15T12-00-00-01af0000-b281-7292-874f-4cf8787fb4b8.jsonl"
        )
        #expect(futureSessionID == "01af0000-b281-7292-874f-4cf8787fb4b8")
    }

    @Test
    func codexAppSessionReconcilerIgnoresRunningSessionsWithoutTranscriptPath() {
        let events = CodexAppSessionReconciler.stalledRunningEvents(for: [
            AgentSession(
                id: "codex-session-bootstrapping",
                title: "Codex · demo",
                tool: .codex,
                origin: .live,
                attachmentState: .attached,
                phase: .running,
                summary: "Thinking",
                updatedAt: .now,
                jumpTarget: JumpTarget(
                    terminalApp: "Codex.app",
                    workspaceName: "demo",
                    paneTitle: "Codex",
                    workingDirectory: "/tmp/demo",
                    codexThreadID: "codex-session-bootstrapping"
                )
            ),
        ])

        #expect(events.isEmpty)
    }

    @Test
    func codexAppSessionReconcilerEndsArchivedSessions() {
        let events = CodexAppSessionReconciler.reconciliationEvents(
            for: [
                AgentSession(
                    id: "019ef332-b281-7292-874f-4cf8787fb4b8",
                    title: "Codex · hacking-activity",
                    tool: .codex,
                    origin: .live,
                    attachmentState: .attached,
                    phase: .completed,
                    summary: "Turn stalled.",
                    updatedAt: .now,
                    jumpTarget: JumpTarget(
                        terminalApp: "Codex.app",
                        workspaceName: "hacking-activity",
                        paneTitle: "Codex",
                        workingDirectory: "/Users/admin/GoCode/hacking-activity",
                        codexThreadID: "019ef332-b281-7292-874f-4cf8787fb4b8"
                    )
                ),
            ],
            archivedSessionIDs: ["019ef332-b281-7292-874f-4cf8787fb4b8"]
        )

        #expect(events.count == 1)
        #expect(events.first?.trackedSessionCompletion?.isSessionEnd == true)
        #expect(events.first?.trackedSessionCompletion?.summary == "Codex thread archived.")
    }

    @Test
    func codexRolloutReducerMarksPrimaryRateLimitWhileAwaitingAgentResponse() {
        let initialSnapshot = CodexRolloutReducer.snapshot(for: [
            rolloutLine(
                timestamp: "2026-04-02T04:03:44.500Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Inspect the Grafana panel.",
                ]
            ),
        ])
        let limitedSnapshot = CodexRolloutReducer.snapshot(for: [
            rolloutLine(
                timestamp: "2026-04-02T04:03:44.500Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Inspect the Grafana panel.",
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "event_msg",
                payload: [
                    "type": "token_count",
                    "info": [
                        "rate_limits": [
                            "primary": [
                                "used_percent": 100.0,
                                "window_minutes": 300,
                            ],
                        ],
                    ],
                ]
            ),
        ])

        #expect(limitedSnapshot.phase == .completed)
        #expect(limitedSnapshot.summary == "Rate limit reached.")
        #expect(CodexAppSessionReconciler.stalledRunningEvents(for: [
            AgentSession(
                id: "codex-session-stalled",
                title: "Codex · demo",
                tool: .codex,
                origin: .live,
                attachmentState: .attached,
                phase: .running,
                summary: "Prompt: blocked turn",
                updatedAt: .now,
                jumpTarget: JumpTarget(
                    terminalApp: "Codex.app",
                    workspaceName: "demo",
                    paneTitle: "Codex",
                    workingDirectory: "/tmp/demo",
                    codexThreadID: "codex-session-stalled"
                ),
                codexMetadata: CodexSessionMetadata(
                    transcriptPath: "/tmp/missing-rollout.jsonl"
                )
            ),
        ], fileManager: MissingTranscriptFileManager()).count == 1)
    }

    @Test
    func codexRolloutReducerPreservesInitialPromptAcrossLaterPrompts() {
        let snapshot = CodexRolloutReducer.snapshot(for: [
            rolloutLine(
                timestamp: "2026-04-02T04:03:44.500Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Start with the island hover behavior.",
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:05:10.000Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Now make the overlay height fit the content.",
                ]
            ),
        ])

        #expect(snapshot.initialUserPrompt == "Start with the island hover behavior.")
        #expect(snapshot.lastUserPrompt == "Now make the overlay height fit the content.")
    }

    @Test
    func codexRolloutReducerTracksMessageResponsePromptsWithoutInjectedBlocks() {
        let snapshot = CodexRolloutReducer.snapshot(for: [
            rolloutLine(
                timestamp: "2026-04-02T14:37:27.780Z",
                type: "response_item",
                payload: [
                    "type": "message",
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": "<recommended_plugins>\nHere is a list of plugins that are available but not installed.\n</recommended_plugins>",
                        ],
                        [
                            "type": "input_text",
                            "text": "# AGENTS.md instructions\n\n<INSTRUCTIONS>\nRepository guide\n</INSTRUCTIONS>",
                        ],
                        [
                            "type": "input_text",
                            "text": "<environment_context>\n  <cwd>/tmp/repo</cwd>\n</environment_context>",
                        ],
                    ],
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T14:37:28.346Z",
                type: "response_item",
                payload: [
                    "type": "message",
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": "# Chrome tabs:\n- Current URL: https://arxiv.org/html/2603.28052v1\n\n## My request for Codex:\n读一下这篇论文 https://arxiv.org/html/2603.28052v1，然后对比一下 autoresearch 的实现。",
                        ],
                        [
                            "type": "input_text",
                            "text": "<image name=[Image #1] path=\"/tmp/paper.png\">",
                        ],
                        [
                            "type": "input_text",
                            "text": "</image>",
                        ],
                    ],
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T14:37:28.500Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "# Files mentioned by the user:\n\n## paper.png: /tmp/paper.png\n\n## My request for Codex:\n读一下这篇论文 https://arxiv.org/html/2603.28052v1，然后对比一下 autoresearch 的实现。",
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T14:37:34.441Z",
                type: "response_item",
                payload: [
                    "type": "message",
                    "role": "assistant",
                    "content": [
                        [
                            "type": "output_text",
                            "text": "我先读论文内容并在仓库里定位 autoresearch 相关实现，再把两边的机制做一版对照。",
                        ],
                    ],
                ]
            ),
        ])

        #expect(snapshot.initialUserPrompt == "读一下这篇论文 https://arxiv.org/html/2603.28052v1，然后对比一下 autoresearch 的实现。")
        #expect(snapshot.lastUserPrompt == "读一下这篇论文 https://arxiv.org/html/2603.28052v1，然后对比一下 autoresearch 的实现。")
        #expect(snapshot.lastAssistantMessage == "我先读论文内容并在仓库里定位 autoresearch 相关实现，再把两边的机制做一版对照。")
        #expect(snapshot.summary == "我先读论文内容并在仓库里定位 autoresearch 相关实现，再把两边的机制做一版对照。")
    }

    @Test
    func codexRolloutWatcherTracksAppendedLines() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-rollout-\(UUID().uuidString)", isDirectory: true)
        let rolloutURL = rootURL.appendingPathComponent("rollout.jsonl")
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try Data().write(to: rolloutURL)

        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let recorder = EventRecorder()
        let watcher = CodexRolloutWatcher(pollInterval: 0.05)
        watcher.eventHandler = { event in
            Task {
                await recorder.append(event)
            }
        }
        watcher.sync(targets: [
            CodexRolloutWatchTarget(
                sessionID: "codex-session-1",
                transcriptPath: rolloutURL.path
            )
        ])

        try appendRolloutLine(
            rolloutLine(
                timestamp: "2026-04-02T04:03:44.894Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Inspect the README.",
                ]
            ),
            to: rolloutURL
        )
        try appendRolloutLine(
            rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "event_msg",
                payload: [
                    "type": "task_started",
                ]
            ),
            to: rolloutURL
        )
        try appendRolloutLine(
            rolloutLine(
                timestamp: "2026-04-02T04:03:45.200Z",
                type: "response_item",
                payload: [
                    "type": "function_call",
                    "name": "exec_command",
                    "arguments": "{\"cmd\":\"git status -sb\"}",
                ]
            ),
            to: rolloutURL
        )

        try await Task.sleep(for: .milliseconds(200))

        try appendRolloutLine(
            rolloutLine(
                timestamp: "2026-04-02T04:03:46.000Z",
                type: "event_msg",
                payload: [
                    "type": "task_complete",
                    "last_agent_message": "Finished the rollout tracking slice.",
                ]
            ),
            to: rolloutURL
        )

        try await Task.sleep(for: .milliseconds(200))
        watcher.stop()

        let events = await recorder.snapshot()
        #expect(events.contains(where: { $0.trackedMetadataUpdate?.codexMetadata.lastUserPrompt == "Inspect the README." }))
        #expect(events.contains(where: { $0.trackedMetadataUpdate?.codexMetadata.currentTool == "exec_command" }))
        #expect(events.contains(where: { $0.trackedMetadataUpdate?.codexMetadata.currentCommandPreview == "git status -sb" }))
        #expect(events.contains(where: { $0.trackedSessionCompletion?.summary == "Finished the rollout tracking slice." }))
    }

    @Test
    func codexRolloutWatcherBootstrapsPromptMetadataFromHeadWhenTailMissesIt() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-rollout-head-bootstrap-\(UUID().uuidString)", isDirectory: true)
        let rolloutURL = rootURL.appendingPathComponent("rollout.jsonl")
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let fillerBeforeLatePrompt = (0..<8).map { index in
            rolloutLine(
                timestamp: String(format: "2026-04-02T14:37:%02d.000Z", 29 + index),
                type: "event_msg",
                payload: [
                    "type": "agent_message",
                    "message": "Filler analysis \(index): \(String(repeating: "segment-", count: 16))",
                ]
            )
        }
        let fillerAfterLatePrompt = (0..<8).map { index in
            rolloutLine(
                timestamp: String(format: "2026-04-02T14:38:%02d.000Z", 10 + index),
                type: "event_msg",
                payload: [
                    "type": "agent_message",
                    "message": "Post-user filler \(index): \(String(repeating: "segment-", count: 16))",
                ]
            )
        }

        let lines = [
            rolloutLine(
                timestamp: "2026-04-02T14:37:27.780Z",
                type: "response_item",
                payload: [
                    "type": "message",
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": "# AGENTS.md instructions for /tmp/repo\n\n<INSTRUCTIONS>\nRepository guide\n</INSTRUCTIONS>",
                        ],
                        [
                            "type": "input_text",
                            "text": "<environment_context>\n  <cwd>/tmp/repo</cwd>\n</environment_context>",
                        ],
                    ],
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T14:37:28.346Z",
                type: "response_item",
                payload: [
                    "type": "message",
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": "读一下这篇论文 https://arxiv.org/html/2603.28052v1，然后对比一下 autoresearch 的实现。",
                        ],
                    ],
                ]
            ),
        ] + fillerBeforeLatePrompt + [
            rolloutLine(
                timestamp: "2026-04-02T14:38:05.000Z",
                type: "response_item",
                payload: [
                    "type": "message",
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": "时间你看图对比吧 我说的不对",
                        ],
                    ],
                ]
            ),
        ] + fillerAfterLatePrompt + [
            rolloutLine(
                timestamp: "2026-04-02T14:38:30.000Z",
                type: "response_item",
                payload: [
                    "type": "message",
                    "role": "assistant",
                    "content": [
                        [
                            "type": "output_text",
                            "text": "我先读论文内容并在仓库里定位 autoresearch 相关实现，再把两边的机制做一版对照。",
                        ],
                    ],
                ]
            ),
        ]

        try lines.joined(separator: "\n").appending("\n").write(to: rolloutURL, atomically: true, encoding: .utf8)

        let recorder = EventRecorder()
        let watcher = CodexRolloutWatcher(
            pollInterval: 0.05,
            initialReadLimit: 512,
            initialPromptBootstrapLimit: 4_096
        )
        watcher.eventHandler = { event in
            Task {
                await recorder.append(event)
            }
        }
        watcher.sync(targets: [
            CodexRolloutWatchTarget(
                sessionID: "codex-session-head-bootstrap",
                transcriptPath: rolloutURL.path
            )
        ])

        try await Task.sleep(for: .milliseconds(200))
        watcher.stop()

        let events = await recorder.snapshot()
        #expect(events.contains(where: {
            $0.trackedMetadataUpdate?.codexMetadata.initialUserPrompt == "读一下这篇论文 https://arxiv.org/html/2603.28052v1，然后对比一下 autoresearch 的实现。"
        }))
        #expect(events.contains(where: {
            $0.trackedMetadataUpdate?.codexMetadata.lastUserPrompt == "时间你看图对比吧 我说的不对"
        }))
        #expect(events.contains(where: {
            $0.trackedActivityUpdate?.summary == "我先读论文内容并在仓库里定位 autoresearch 相关实现，再把两边的机制做一版对照。"
        }))
    }

    @Test
    func codexRolloutWatcherBootstrapsFromBoundedTailWindow() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-rollout-tail-\(UUID().uuidString)", isDirectory: true)
        let rolloutURL = rootURL.appendingPathComponent("rollout.jsonl")
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let oldMessage = String(repeating: "old-", count: 120)
        let oldLine = rolloutLine(
            timestamp: "2026-04-02T04:03:40.000Z",
            type: "event_msg",
            payload: [
                "type": "agent_message",
                "message": oldMessage,
            ]
        )
        let recentLine = rolloutLine(
            timestamp: "2026-04-02T04:03:45.000Z",
            type: "event_msg",
            payload: [
                "type": "agent_message",
                "message": "Tail bootstrap kept the watcher responsive.",
            ]
        )

        try [oldLine, recentLine]
            .joined(separator: "\n")
            .appending("\n")
            .write(to: rolloutURL, atomically: true, encoding: .utf8)

        let recorder = EventRecorder()
        let watcher = CodexRolloutWatcher(pollInterval: 0.05, initialReadLimit: 160)
        watcher.eventHandler = { event in
            Task {
                await recorder.append(event)
            }
        }
        watcher.sync(targets: [
            CodexRolloutWatchTarget(
                sessionID: "codex-session-tail",
                transcriptPath: rolloutURL.path
            )
        ])

        try await Task.sleep(for: .milliseconds(200))
        watcher.stop()

        let events = await recorder.snapshot()
        #expect(events.contains(where: { $0.trackedActivityUpdate?.summary == "Tail bootstrap kept the watcher responsive." }))
        #expect(!events.contains(where: { $0.trackedActivityUpdate?.summary == oldMessage }))
    }

    @Test
    func codexRolloutDiscoveryFindsRecentSessionsFromLocalRollouts() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-discovery-\(UUID().uuidString)", isDirectory: true)
        let recentDirectoryURL = rootURL.appendingPathComponent("2026/04/02", isDirectory: true)
        let staleDirectoryURL = rootURL.appendingPathComponent("2026/03/30", isDirectory: true)
        let recentRolloutURL = recentDirectoryURL.appendingPathComponent("rollout-recent.jsonl")
        let staleRolloutURL = staleDirectoryURL.appendingPathComponent("rollout-stale.jsonl")
        let now = Date(timeIntervalSince1970: 1_743_555_200)

        try FileManager.default.createDirectory(at: recentDirectoryURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staleDirectoryURL, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let recentLines = [
            sessionMetaLine(
                sessionID: "codex-session-1",
                timestamp: "2026-04-02T04:03:44.000Z",
                cwd: "/Users/wangruobing/Personal/open-island"
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "response_item",
                payload: [
                    "type": "function_call",
                    "name": "exec_command",
                    "arguments": "{\"cmd\":\"git status -sb\"}",
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:45.500Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Inspect the local rollout files.",
                ]
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:46.000Z",
                type: "event_msg",
                payload: [
                    "type": "agent_message",
                    "message": "Inspecting the local rollout files.",
                ]
            ),
        ]
        let staleLines = [
            sessionMetaLine(
                sessionID: "codex-session-stale",
                timestamp: "2026-03-30T04:03:44.000Z",
                cwd: "/Users/wangruobing/Personal/old-repo"
            ),
        ]

        try recentLines.joined(separator: "\n").appending("\n").write(to: recentRolloutURL, atomically: true, encoding: .utf8)
        try staleLines.joined(separator: "\n").appending("\n").write(to: staleRolloutURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: recentRolloutURL.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-172_800)], ofItemAtPath: staleRolloutURL.path)

        let discovery = CodexRolloutDiscovery(
            rootURL: rootURL,
            fileManager: .default,
            maxAge: 86_400,
            maxFiles: 10
        )

        let records = discovery.discoverRecentSessions(now: now)

        #expect(records.count == 1)
        #expect(records.first?.sessionID == "codex-session-1")
        #expect(records.first?.title == "Codex · open-island")
        #expect(records.first?.summary == "Inspecting the local rollout files.")
        #expect(records.first?.phase == .running)
        #expect(
            records.first?.codexMetadata?.transcriptPath.map {
                URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
            } == recentRolloutURL.resolvingSymlinksInPath().path
        )
        #expect(records.first?.codexMetadata?.lastAssistantMessage == "Inspecting the local rollout files.")
        #expect(records.first?.codexMetadata?.lastUserPrompt == "Inspect the local rollout files.")
        #expect(records.first?.codexMetadata?.currentTool == nil)
        #expect(records.first?.codexMetadata?.currentCommandPreview == nil)
        #expect(records.first?.origin == .live)
        #expect(records.first?.attachmentState == .stale)
    }

    @Test
    func codexRolloutDiscoveryIdentifiesDesktopOriginatorWithoutMisclassifyingCLI() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-desktop-origin-\(UUID().uuidString)", isDirectory: true)
        let rolloutDirectoryURL = rootURL.appendingPathComponent("2026/04/02", isDirectory: true)
        let desktopURL = rolloutDirectoryURL.appendingPathComponent("rollout-desktop.jsonl")
        let cliURL = rolloutDirectoryURL.appendingPathComponent("rollout-cli.jsonl")
        let now = Date(timeIntervalSince1970: 1_743_555_200)

        try FileManager.default.createDirectory(at: rolloutDirectoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        try sessionMetaLine(
            sessionID: "desktop-session",
            timestamp: "2026-04-02T04:03:44.000Z",
            cwd: "/Users/u/desktop-project",
            originator: "Codex Desktop",
            source: "vscode"
        ).appending("\n").write(to: desktopURL, atomically: true, encoding: .utf8)
        try sessionMetaLine(
            sessionID: "cli-session",
            timestamp: "2026-04-02T04:03:45.000Z",
            cwd: "/Users/u/cli-project"
        ).appending("\n").write(to: cliURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: desktopURL.path)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: cliURL.path)

        let records = CodexRolloutDiscovery(
            rootURL: rootURL,
            fileManager: .default,
            maxAge: 86_400,
            maxFiles: 10
        ).discoverRecentSessions(now: now)

        let desktop = records.first { $0.sessionID == "desktop-session" }
        let cli = records.first { $0.sessionID == "cli-session" }
        #expect(desktop?.jumpTarget?.terminalApp == "Codex.app")
        #expect(desktop?.jumpTarget?.codexThreadID == "desktop-session")
        #expect(desktop?.session.isCodexAppSession == true)
        #expect(cli?.jumpTarget == nil)
        #expect(cli?.session.isCodexAppSession == false)
    }

    @Test
    func codexRolloutDiscoveryStreamsRolloutsLargerThanReadChunk() throws {
        // Pins streaming behavior across read-chunk boundaries. The
        // discovery path used to slurp the whole rollout via
        // `String(contentsOf:)`, which on multi-MB files allocated
        // 2–3× file size every 10s and pushed the app toward swap.
        // The streamed reader must reassemble lines correctly when
        // the meaningful events sit beyond the first 64 KB chunk.
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-discovery-stream-\(UUID().uuidString)", isDirectory: true)
        let rolloutDirectoryURL = rootURL.appendingPathComponent("2026/04/02", isDirectory: true)
        let rolloutURL = rolloutDirectoryURL.appendingPathComponent("rollout-large.jsonl")
        let now = Date(timeIntervalSince1970: 1_743_555_200)

        try FileManager.default.createDirectory(at: rolloutDirectoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        var lines: [String] = [
            sessionMetaLine(
                sessionID: "codex-session-large",
                timestamp: "2026-04-02T04:03:44.000Z",
                cwd: "/Users/wangruobing/Personal/open-island"
            )
        ]
        // Pad with enough no-op `agent_message` lines to push the
        // meaningful events past the 64 KB read-chunk boundary so
        // the streaming loop must span at least two chunks.
        let padding = String(repeating: "x", count: 256)
        for index in 0..<800 {
            lines.append(rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "event_msg",
                payload: [
                    "type": "agent_message",
                    "message": "padding \(index) \(padding)",
                ]
            ))
        }
        lines.append(rolloutLine(
            timestamp: "2026-04-02T04:03:46.000Z",
            type: "event_msg",
            payload: [
                "type": "user_message",
                "message": "Inspect the large rollout.",
            ]
        ))
        lines.append(rolloutLine(
            timestamp: "2026-04-02T04:03:46.500Z",
            type: "event_msg",
            payload: [
                "type": "agent_message",
                "message": "Streamed the large rollout end-to-end.",
            ]
        ))

        let body = lines.joined(separator: "\n").appending("\n")
        try body.write(to: rolloutURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: rolloutURL.path)

        // Sanity-check the fixture genuinely exceeds the streaming
        // chunk size, otherwise this test wouldn't prove anything.
        let fileSize = (try FileManager.default.attributesOfItem(atPath: rolloutURL.path)[.size] as? Int) ?? 0
        #expect(fileSize > 64 * 1_024)

        let discovery = CodexRolloutDiscovery(
            rootURL: rootURL,
            fileManager: .default,
            maxAge: 86_400,
            maxFiles: 10
        )

        let records = discovery.discoverRecentSessions(now: now)

        #expect(records.count == 1)
        #expect(records.first?.sessionID == "codex-session-large")
        #expect(records.first?.summary == "Streamed the large rollout end-to-end.")
        #expect(records.first?.codexMetadata?.lastUserPrompt == "Inspect the large rollout.")
        #expect(records.first?.codexMetadata?.lastAssistantMessage == "Streamed the large rollout end-to-end.")
    }

    @Test
    func codexRolloutDiscoveryHandlesTrailingLineWithoutNewline() throws {
        // A rollout written by Codex while the process is mid-flush
        // can land on disk without a trailing newline. The streamed
        // reader must still surface the final line's content rather
        // than dropping it.
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-discovery-trailing-\(UUID().uuidString)", isDirectory: true)
        let rolloutDirectoryURL = rootURL.appendingPathComponent("2026/04/02", isDirectory: true)
        let rolloutURL = rolloutDirectoryURL.appendingPathComponent("rollout-trailing.jsonl")
        let now = Date(timeIntervalSince1970: 1_743_555_200)

        try FileManager.default.createDirectory(at: rolloutDirectoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let lines = [
            sessionMetaLine(
                sessionID: "codex-session-trailing",
                timestamp: "2026-04-02T04:03:44.000Z",
                cwd: "/Users/wangruobing/Personal/open-island"
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "event_msg",
                payload: [
                    "type": "agent_message",
                    "message": "Final line without newline.",
                ]
            ),
        ]

        // Deliberately omit the trailing "\n".
        try lines.joined(separator: "\n").write(to: rolloutURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: rolloutURL.path)

        let discovery = CodexRolloutDiscovery(
            rootURL: rootURL,
            fileManager: .default,
            maxAge: 86_400,
            maxFiles: 10
        )

        let records = discovery.discoverRecentSessions(now: now)

        #expect(records.count == 1)
        #expect(records.first?.sessionID == "codex-session-trailing")
        #expect(records.first?.codexMetadata?.lastAssistantMessage == "Final line without newline.")
    }

    @Test
    func codexRolloutDiscoveryFoldsAppendedLinesIncrementally() throws {
        // Pins the incremental re-scan path: a second discovery pass over a
        // grown rollout must only fold the appended bytes, and a trailing
        // partial line from the first pass must fold exactly once when a
        // later append completes it. If the cached offset drifted into the
        // partial line, the completed line would be parsed from mid-line
        // garbage and the final assistant message would be lost.
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-discovery-incr-\(UUID().uuidString)", isDirectory: true)
        let rolloutDirectoryURL = rootURL.appendingPathComponent("2026/04/02", isDirectory: true)
        let rolloutURL = rolloutDirectoryURL.appendingPathComponent("rollout-incremental.jsonl")
        let now = Date(timeIntervalSince1970: 1_743_555_200)

        try FileManager.default.createDirectory(at: rolloutDirectoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let completedLine = rolloutLine(
            timestamp: "2026-04-02T04:03:46.000Z",
            type: "event_msg",
            payload: [
                "type": "agent_message",
                "message": "Message completed across two scans.",
            ]
        )
        let splitIndex = completedLine.index(completedLine.startIndex, offsetBy: completedLine.count / 2)

        let firstChunk = [
            sessionMetaLine(
                sessionID: "codex-session-incremental",
                timestamp: "2026-04-02T04:03:44.000Z",
                cwd: "/Users/wangruobing/Personal/open-island"
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Start the incremental scan.",
                ]
            ),
        ].joined(separator: "\n").appending("\n").appending(String(completedLine[..<splitIndex]))

        try firstChunk.write(to: rolloutURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: rolloutURL.path)

        let discovery = CodexRolloutDiscovery(
            rootURL: rootURL,
            fileManager: .default,
            maxAge: 86_400,
            maxFiles: 10
        )

        let firstPass = discovery.discoverRecentSessions(now: now)
        #expect(firstPass.count == 1)
        #expect(firstPass.first?.codexMetadata?.lastUserPrompt == "Start the incremental scan.")

        let secondChunk = String(completedLine[splitIndex...]).appending("\n").appending(
            rolloutLine(
                timestamp: "2026-04-02T04:03:47.000Z",
                type: "event_msg",
                payload: [
                    "type": "user_message",
                    "message": "Appended after the first scan.",
                ]
            )
        ).appending("\n")

        let appendHandle = try FileHandle(forWritingTo: rolloutURL)
        try appendHandle.seekToEnd()
        try appendHandle.write(contentsOf: Data(secondChunk.utf8))
        try appendHandle.close()
        let later = now.addingTimeInterval(30)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: rolloutURL.path)

        let secondPass = discovery.discoverRecentSessions(now: later)
        let freshPass = CodexRolloutDiscovery(
            rootURL: rootURL,
            fileManager: .default,
            maxAge: 86_400,
            maxFiles: 10
        ).discoverRecentSessions(now: later)

        #expect(secondPass.count == 1)
        #expect(secondPass.first?.sessionID == "codex-session-incremental")
        #expect(secondPass.first?.codexMetadata?.lastAssistantMessage == "Message completed across two scans.")
        #expect(secondPass.first?.codexMetadata?.lastUserPrompt == "Appended after the first scan.")
        #expect(secondPass.first == freshPass.first)
    }

    @Test
    func codexRolloutDiscoveryReparsesTruncatedRollouts() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-discovery-trunc-\(UUID().uuidString)", isDirectory: true)
        let rolloutDirectoryURL = rootURL.appendingPathComponent("2026/04/02", isDirectory: true)
        let rolloutURL = rolloutDirectoryURL.appendingPathComponent("rollout-truncated.jsonl")
        let now = Date(timeIntervalSince1970: 1_743_555_200)

        try FileManager.default.createDirectory(at: rolloutDirectoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let longLines = [
            sessionMetaLine(
                sessionID: "codex-session-truncated",
                timestamp: "2026-04-02T04:03:44.000Z",
                cwd: "/Users/wangruobing/Personal/open-island"
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "event_msg",
                payload: [
                    "type": "agent_message",
                    "message": "Original content before truncation, padded to outsize the rewrite. \(String(repeating: "x", count: 512))",
                ]
            ),
        ]
        try longLines.joined(separator: "\n").appending("\n").write(to: rolloutURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: rolloutURL.path)

        let discovery = CodexRolloutDiscovery(
            rootURL: rootURL,
            fileManager: .default,
            maxAge: 86_400,
            maxFiles: 10
        )
        _ = discovery.discoverRecentSessions(now: now)

        let rewrittenLines = [
            sessionMetaLine(
                sessionID: "codex-session-truncated",
                timestamp: "2026-04-02T04:03:44.000Z",
                cwd: "/Users/wangruobing/Personal/open-island"
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:48.000Z",
                type: "event_msg",
                payload: [
                    "type": "agent_message",
                    "message": "Rewritten after truncation.",
                ]
            ),
        ]
        try rewrittenLines.joined(separator: "\n").appending("\n").write(to: rolloutURL, atomically: true, encoding: .utf8)
        let later = now.addingTimeInterval(30)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: rolloutURL.path)

        let records = discovery.discoverRecentSessions(now: later)

        #expect(records.count == 1)
        #expect(records.first?.codexMetadata?.lastAssistantMessage == "Rewritten after truncation.")
    }

    @Test
    func codexRolloutDiscoveryReparsesSameSizeRewrites() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-discovery-rewrite-\(UUID().uuidString)", isDirectory: true)
        let rolloutDirectoryURL = rootURL.appendingPathComponent("2026/04/02", isDirectory: true)
        let rolloutURL = rolloutDirectoryURL.appendingPathComponent("rollout-rewritten.jsonl")
        let now = Date(timeIntervalSince1970: 1_743_555_200)

        try FileManager.default.createDirectory(at: rolloutDirectoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let originalBody = [
            sessionMetaLine(
                sessionID: "codex-session-rewritten",
                timestamp: "2026-04-02T04:03:44.000Z",
                cwd: "/Users/wangruobing/Personal/open-island"
            ),
            rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "event_msg",
                payload: [
                    "type": "agent_message",
                    "message": "Original same-size content.",
                ]
            ),
        ].joined(separator: "\n").appending("\n")
        let replacementBody = originalBody.replacingOccurrences(
            of: "Original same-size content.",
            with: "Replaced same-size content."
        )
        #expect(originalBody.utf8.count == replacementBody.utf8.count)

        try originalBody.write(to: rolloutURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: rolloutURL.path)

        let discovery = CodexRolloutDiscovery(
            rootURL: rootURL,
            fileManager: .default,
            maxAge: 86_400,
            maxFiles: 10
        )
        let originalRecords = discovery.discoverRecentSessions(now: now)
        #expect(originalRecords.first?.codexMetadata?.lastAssistantMessage == "Original same-size content.")

        try replacementBody.write(to: rolloutURL, atomically: true, encoding: .utf8)
        let later = now.addingTimeInterval(30)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: rolloutURL.path)

        let rewrittenRecords = discovery.discoverRecentSessions(now: later)

        #expect(rewrittenRecords.count == 1)
        #expect(rewrittenRecords.first?.codexMetadata?.lastAssistantMessage == "Replaced same-size content.")
    }

    @Test
    func codexRolloutDiscoveryReadsOnlyAppendedBytesAfterWarmup() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-island-discovery-read-volume-\(UUID().uuidString)", isDirectory: true)
        let rolloutDirectoryURL = rootURL.appendingPathComponent("2026/04/02", isDirectory: true)
        let rolloutURL = rolloutDirectoryURL.appendingPathComponent("rollout-read-volume.jsonl")
        let now = Date(timeIntervalSince1970: 1_743_555_200)

        try FileManager.default.createDirectory(at: rolloutDirectoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        var initialLines = [
            sessionMetaLine(
                sessionID: "codex-session-read-volume",
                timestamp: "2026-04-02T04:03:44.000Z",
                cwd: "/Users/wangruobing/Personal/open-island"
            ),
        ]
        let padding = String(repeating: "x", count: 512)
        for index in 0..<200 {
            initialLines.append(rolloutLine(
                timestamp: "2026-04-02T04:03:45.000Z",
                type: "event_msg",
                payload: [
                    "type": "agent_message",
                    "message": "padding \(index) \(padding)",
                ]
            ))
        }
        let initialBody = initialLines.joined(separator: "\n").appending("\n")
        try initialBody.write(to: rolloutURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: rolloutURL.path)

        let discovery = CodexRolloutDiscovery(
            rootURL: rootURL,
            fileManager: .default,
            maxAge: 86_400,
            maxFiles: 10
        )

        _ = discovery.discoverRecentSessions(now: now)
        #expect(discovery.lastScanDiagnostics.bytesRead == initialBody.utf8.count)
        #expect(discovery.lastScanDiagnostics.parsedFileCount == 1)
        #expect(discovery.lastScanDiagnostics.cacheHitCount == 0)

        _ = discovery.discoverRecentSessions(now: now)
        #expect(discovery.lastScanDiagnostics.bytesRead == 0)
        #expect(discovery.lastScanDiagnostics.parsedFileCount == 0)
        #expect(discovery.lastScanDiagnostics.cacheHitCount == 1)

        let appendedLine = rolloutLine(
            timestamp: "2026-04-02T04:03:46.000Z",
            type: "event_msg",
            payload: [
                "type": "user_message",
                "message": "Only this appended line should be read.",
            ]
        ).appending("\n")
        let appendHandle = try FileHandle(forWritingTo: rolloutURL)
        try appendHandle.seekToEnd()
        try appendHandle.write(contentsOf: Data(appendedLine.utf8))
        try appendHandle.close()
        let later = now.addingTimeInterval(30)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: rolloutURL.path)

        let appendedRecords = discovery.discoverRecentSessions(now: later)

        #expect(discovery.lastScanDiagnostics.bytesRead == appendedLine.utf8.count)
        #expect(discovery.lastScanDiagnostics.parsedFileCount == 1)
        #expect(discovery.lastScanDiagnostics.cacheHitCount == 0)
        #expect(appendedRecords.first?.codexMetadata?.lastUserPrompt == "Only this appended line should be read.")
    }
}

private final class MissingTranscriptFileManager: FileManager, @unchecked Sendable {
    override func fileExists(atPath path: String) -> Bool {
        false
    }
}

private actor EventRecorder {
    private var events: [AgentEvent] = []

    func append(_ event: AgentEvent) {
        events.append(event)
    }

    func snapshot() -> [AgentEvent] {
        events
    }
}

private func appendRolloutLine(_ line: String, to fileURL: URL) throws {
    guard let data = "\(line)\n".data(using: .utf8) else {
        return
    }

    let handle = try FileHandle(forWritingTo: fileURL)
    defer {
        try? handle.close()
    }

    try handle.seekToEnd()
    try handle.write(contentsOf: data)
}

private func rolloutLine(
    timestamp: String,
    type: String,
    payload: [String: Any]
) -> String {
    let object: [String: Any] = [
        "timestamp": timestamp,
        "type": type,
        "payload": payload,
    ]
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

private func sessionMetaLine(
    sessionID: String,
    timestamp: String,
    cwd: String,
    originator: String = "codex-tui",
    source: String = "cli"
) -> String {
    rolloutLine(
        timestamp: timestamp,
        type: "session_meta",
        payload: [
            "id": sessionID,
            "timestamp": timestamp,
            "cwd": cwd,
            "originator": originator,
            "source": source,
        ]
    )
}

private final class FailingBoundaryReader: @unchecked Sendable {
    private let lock = NSLock()
    private var reads: [UInt64] = []
    private let shortRead: Bool
    init(shortRead: Bool) { self.shortRead = shortRead }
    var offsets: [UInt64] { lock.withLock { reads } }
    func read(_ handle: FileHandle, offset: UInt64, count: Int) throws -> Data {
        let shouldFail = lock.withLock {
            reads.append(offset)
            return reads.count == 2
        }
        if shouldFail {
            if shortRead { return Data() }
            throw CocoaError(.fileReadUnknown)
        }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: count) ?? Data()
    }
}

private final class RolloutWireRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [AgentEvent] = []
    func append(_ event: AgentEvent) { lock.withLock { recorded.append(event) } }
    var events: [AgentEvent] { lock.withLock { recorded } }
}

private extension AgentEvent {
    var trackedActivityUpdate: SessionActivityUpdated? {
        if case let .activityUpdated(payload) = self {
            payload
        } else {
            nil
        }
    }

    var trackedSessionCompletion: SessionCompleted? {
        if case let .sessionCompleted(payload) = self {
            payload
        } else {
            nil
        }
    }

    var trackedMetadataUpdate: SessionMetadataUpdated? {
        if case let .sessionMetadataUpdated(payload) = self {
            payload
        } else {
            nil
        }
    }
}
