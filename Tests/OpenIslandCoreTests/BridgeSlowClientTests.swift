import Darwin
import Dispatch
import Foundation
import Testing
@testable import OpenIslandCore

/// Pins the bridge against clients that stop reading (#777).
///
/// `BridgeServer` runs every client on one serial queue and writes with
/// `writeAll`, which retries until the peer reads. A hook helper writes its
/// whole command before it reads anything. When the server broadcast every
/// event to every client, a helper still writing a large command filled up
/// with events it never asked for, the server waited on it, the helper waited
/// on the server, and every other hook timed out.
///
/// 1. Events go only to clients registered as observers, so a connected client
///    that never registers and never reads does not block other hooks.
/// 2. An unregistered client receives `hello` and its own responses, nothing
///    else. A registered observer still receives events, which also pins that
///    the role set by `registerClient` survives the server's read loop.
/// 3. `BridgeCommandClient.send` gives up on a write the server never drains
///    and throws, instead of retrying past its timeout forever.
/// 4. A late observer recovers pending interactions and their session context,
///    without replaying resolved requests or duplicating existing cards.
/// 5. Response reads use the remaining command deadline, including time spent
///    writing, and non-response envelopes cannot renew that deadline.
struct BridgeSlowClientTests {
    @Test
    func slowlyDrainingPeerCannotExtendWriteDeadline() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let listener = try listenRaw(at: socketURL)
        defer { close(listener); unlink(socketURL.path) }
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { finished.signal() }
            var peer: Int32 = -1
            let end = Date().addingTimeInterval(4)
            while peer == -1 && Date() < end {
                peer = accept(listener, nil, nil)
                if peer == -1 { usleep(1_000) }
            }
            guard peer != -1 else { return }
            defer { close(peer) }
            try? makeSocketNonBlocking(peer)
            var bytes = [UInt8](repeating: 0, count: 4_096)
            while Date() < end {
                if read(peer, &bytes, bytes.count) == 0 { break }
                usleep(20_000)
            }
        }
        defer { #expect(finished.wait(timeout: .now() + 5) == .success) }
        let start = Date()
        do {
            _ = try BridgeCommandClient(socketURL: socketURL).send(
                .processClaudeHook(ClaudeHookPayload(
                    cwd: "/tmp", hookEventName: .userPromptSubmit,
                    sessionID: "draining", prompt: String(repeating: "x", count: 2_000_000)
                )), timeout: 0.5
            )
            Issue.record("Expected the slow write to time out")
        } catch {
            guard case .requestTimedOut = error as? BridgeTransportError else {
                Issue.record("Expected requestTimedOut, got \(error)")
                return
            }
        }
        #expect(Date().timeIntervalSince(start) < 1.2)
    }

    @Test
    func registrationRecoversHermesCompletionDespiteStaleSnapshot() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }
        let observer = try connectRawClient(to: socketURL)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        let client = BridgeCommandClient(socketURL: socketURL)
        for name: HermesHookEventName in [.onSessionStart, .preApprovalRequest, .postLLMCall, .onSessionEnd] {
            #expect(try client.send(.processHermesHook(HermesHookPayload(
                hookEventName: name, sessionID: "missed-hermes", cwd: "/tmp",
                extra: .object(["user_message": .string("Fix it"), "assistant_response": .string("Done"),
                                "command": .string("pwd")])
            ))) == .acknowledged)
        }
        server.updateStateSnapshot(SessionState())
        let registration = try BridgeCodec.encodeLine(.command(.registerClient(role: .observer)))
        try writeAll(registration, to: observer)
        let replay = try readThroughResponse(from: observer)
        var recovered = SessionState()
        var completions = 0
        var permissions = 0
        var sawMetadata = false
        for envelope in replay {
            guard case let .event(event) = envelope else { continue }
            if case .hermesSessionMetadataUpdated = event { sawMetadata = true }
            if case .permissionRequested = event { permissions += 1 }
            if case .sessionCompleted = event {
                #expect(sawMetadata)
                #expect(recovered.session(id: "missed-hermes")?.phase != .completed)
                completions += 1
            }
            recovered.apply(event)
        }
        #expect(completions == 1)
        #expect(permissions == 1)
        #expect(recovered.session(id: "missed-hermes")?.phase == .completed)
        #expect(recovered.session(id: "missed-hermes")?.hermesMetadata?.lastAssistantMessage == "Done")
        #expect(recovered.session(id: "missed-hermes")?.hermesMetadata?.lastUserPrompt == "Fix it")
        try writeAll(registration, to: observer)
        #expect(try readThroughResponse(from: observer) == [.response(.acknowledged)])
    }

    @Test(arguments: [false, true])
    func pendingReplayPreservesRepairedCodexTarget(snapshotHasRequest: Bool) throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }
        let helper = try connectRawClient(to: socketURL)
        defer { close(helper) }
        try writeAll(BridgeCodec.encodeLine(.command(.processCodexHook(CodexHookPayload(
            cwd: "/tmp", hookEventName: .permissionRequest, model: "test",
            permissionMode: .default, sessionID: "repaired",
            terminalApp: "Unknown", transcriptPath: nil
        )))), to: helper)
        let deadline = Date().addingTimeInterval(3)
        while server.sessionStateSnapshotForTests().session(id: "repaired")?.permissionRequest == nil,
              Date() < deadline { usleep(1_000) }
        let saved = try #require(server.sessionStateSnapshotForTests().session(id: "repaired"))
        let target = JumpTarget(terminalApp: "Codex.app", workspaceName: "tmp",
                                paneTitle: "repaired", workingDirectory: "/tmp", codexThreadID: "thread")
        var snapshot = SessionState()
        snapshot.apply(.sessionStarted(SessionStarted(
            sessionID: saved.id, title: saved.title, tool: .codex, summary: saved.summary,
            timestamp: .now, jumpTarget: target
        )))
        if snapshotHasRequest, let request = saved.permissionRequest {
            snapshot.apply(.permissionRequested(PermissionRequested(
                sessionID: saved.id, request: request, timestamp: .now
            )))
        }
        server.updateStateSnapshot(snapshot)
        let observer = try connectRawClient(to: socketURL)
        defer { close(observer) }
        try writeAll(BridgeCodec.encodeLine(.command(.registerClient(role: .observer))), to: observer)
        var recovered = SessionState()
        for envelope in try readThroughResponse(from: observer) {
            if case let .event(event) = envelope { recovered.apply(event) }
        }
        let session = try #require(recovered.session(id: saved.id))
        #expect(session.jumpTarget == target)
        #expect(session.isCodexAppSession)
        #expect(session.permissionRequest == saved.permissionRequest)
        #expect(session.phase == .waitingForApproval)
    }

    @Test
    func registrationBacklogOverflowDisconnectsOnlyUnregisteredClient() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }
        let observer = try connectRawClient(to: socketURL)
        defer { close(observer) }
        _ = try readThroughEnvelope(from: observer) { if case .hello = $0 { return true }; return false }
        let client = BridgeCommandClient(socketURL: socketURL)
        // Hermes caps each reply body at 20,000 characters. Send enough
        // distinct events to exceed the encoded backlog limit after that cap.
        for index in 0..<450 {
            #expect(try client.send(.processHermesHook(HermesHookPayload(
                hookEventName: .postLLMCall, sessionID: "overflow", cwd: "/tmp",
                extra: .object(["assistant_response": .string(String(index) + String(repeating: "x", count: 20_000))])
            )), timeout: 5) == .acknowledged)
        }
        var byte: UInt8 = 0
        #expect(read(observer, &byte, 1) == 0)
    }
    @Test
    func unregisteredClientThatStopsReadingDoesNotBlockOtherHooks() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        // Acts like a hook helper stopped partway through a large command:
        // it sends more than a socket buffer of an unfinished line, then
        // never reads. Closed before the server stops, which releases a
        // server stuck writing to it.
        let stalledClient = try connectRawClient(to: socketURL)
        defer { close(stalledClient) }
        let unfinishedCommand = Data(
            #"{"type":"command","command":{"type":"processClaudeHook","payload":{"prompt":""#.utf8
        ) + Data(repeating: UInt8(ascii: "x"), count: 16_384)
        try writeAll(unfinishedCommand, to: stalledClient)

        // Each prompt is far larger than the socket buffers and differs from
        // the last, so every hook broadcasts a large metadata update.
        let longPrompt = String(repeating: "p", count: 20_000)
        for index in 0..<3 {
            let response = try BridgeCommandClient(socketURL: socketURL).send(
                .processClaudeHook(
                    ClaudeHookPayload(
                        cwd: "/tmp/worktree",
                        hookEventName: .userPromptSubmit,
                        sessionID: "slow-client-session",
                        transcriptPath: "/tmp/slow-client-session.jsonl",
                        prompt: "\(longPrompt) \(index)"
                    )
                ),
                timeout: 5
            )
            #expect(response != nil)
        }
    }

    @Test
    func eventsReachObserversButNotUnregisteredClients() async throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = LocalBridgeClient(socketURL: socketURL)
        let stream = try observer.connect()
        defer { observer.disconnect() }

        let collector = ObservedEvents()
        let collectionTask = Task {
            do {
                for try await event in stream {
                    await collector.append(event)
                }
            } catch {}
        }
        defer { collectionTask.cancel() }

        try await observer.send(.registerClient(role: .observer))

        let bystander = try connectRawClient(to: socketURL)
        defer { close(bystander) }

        for sessionID in ["observed-session-1", "observed-session-2"] {
            _ = try BridgeCommandClient(socketURL: socketURL).send(
                .processClaudeHook(
                    ClaudeHookPayload(
                        cwd: "/tmp/worktree",
                        hookEventName: .userPromptSubmit,
                        sessionID: sessionID,
                        transcriptPath: "/tmp/\(sessionID).jsonl",
                        prompt: "Reply with exactly OK."
                    )
                ),
                timeout: 5
            )
        }

        // The server handles hooks in order, so once the observer sees the
        // second session start, every event of the first hook has been sent
        // to every client it was going to reach.
        var sawSecondSession = false
        for _ in 0..<100 {
            sawSecondSession = await collector.snapshot().contains { event in
                if case let .sessionStarted(payload) = event {
                    return payload.sessionID == "observed-session-2"
                }
                return false
            }
            if sawSecondSession {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(sawSecondSession, "the registered observer did not receive the second session's start")

        let received = try drainEnvelopes(from: bystander)
        let events = received.filter { envelope in
            if case .event = envelope {
                return true
            }
            return false
        }
        #expect(received.contains(.hello(BridgeHello())))
        #expect(events.isEmpty)
    }

    @Test(arguments: [false, true])
    func lateObserverRecoversPendingInteraction(isQuestion: Bool) throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let existingObserver = try connectRawClient(to: socketURL)
        defer { close(existingObserver) }
        let registration = try BridgeCodec.encodeLine(.command(.registerClient(role: .observer)))
        try writeAll(registration, to: existingObserver)
        _ = try readThroughResponse(from: existingObserver)

        // Connect before the hook, but deliberately delay registration until
        // the server has stored the interaction. This pins the startup race.
        let lateObserver = try connectRawClient(to: socketURL)
        defer { close(lateObserver) }
        let resolvedObserver = try connectRawClient(to: socketURL)
        defer { close(resolvedObserver) }
        _ = try readThroughEnvelope(from: resolvedObserver) {
            if case .hello = $0 { return true }
            return false
        }
        let helper = try connectRawClient(to: socketURL)
        defer { close(helper) }
        let sessionID = "late-observer-session"
        let toolInput: ClaudeHookJSONValue = isQuestion
            ? .object(["questions": .array([.object([
                "question": .string("Which environment?"),
                "header": .string("Env"),
                "options": .array([.object([
                    "label": .string("Staging"),
                    "description": .string("Use staging"),
                ])]),
                "multiSelect": .boolean(false),
            ])])])
            : .object(["command": .string("pwd")])
        let payload = ClaudeHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .permissionRequest,
            sessionID: sessionID,
            toolName: isQuestion ? "AskUserQuestion" : "Bash",
            toolInput: toolInput,
            toolUseID: "late-tool-use"
        )
        try writeAll(BridgeCodec.encodeLine(.command(.processClaudeHook(payload))), to: helper)
        let phase: SessionPhase = isQuestion ? .waitingForAnswer : .waitingForApproval
        let deadline = Date().addingTimeInterval(5)
        while server.sessionStateSnapshotForTests().session(id: sessionID)?.phase != phase,
              Date() < deadline {
            usleep(10_000)
        }
        let expected = try #require(server.sessionStateSnapshotForTests().session(id: sessionID))
        try #require(expected.phase == phase)

        // AppModel can push a snapshot that has not seen the missed event.
        // Pending hook records must retain enough context to recover it.
        server.updateStateSnapshot(SessionState())

        try writeAll(registration, to: lateObserver)
        let replay = try readThroughResponse(from: lateObserver)
        var recovered = SessionState()
        let events = replay.compactMap { envelope -> AgentEvent? in
            if case let .event(event) = envelope { return event }
            return nil
        }
        #expect(events.count == 2)
        for event in events { recovered.apply(event) }
        let session = try #require(recovered.session(id: sessionID))
        #expect(session.phase == phase)
        #expect(session.title == expected.title)
        #expect(session.tool == expected.tool)
        #expect(session.jumpTarget == expected.jumpTarget)
        #expect(session.claudeMetadata == expected.claudeMetadata)
        #expect(session.permissionRequest == expected.permissionRequest)
        #expect(session.questionPrompt == expected.questionPrompt)

        // Re-registering is a barrier for all prior events on this socket.
        // Catch-up must neither rebroadcast to existing observers nor repeat.
        try writeAll(registration, to: existingObserver)
        let existing = try readThroughResponse(from: existingObserver)
        #expect(existing.filter { envelope in
            if case .event(.permissionRequested) = envelope { return true }
            if case .event(.questionAsked) = envelope { return true }
            return false
        }.count == 1)
        try writeAll(registration, to: lateObserver)
        #expect(try readThroughResponse(from: lateObserver) == [.response(.acknowledged)])

        let resolution: BridgeCommand = isQuestion
            ? .answerQuestion(sessionID: sessionID, response: QuestionPromptResponse(
                answers: ["Which environment?": "Staging"]
            ))
            : .resolvePermission(sessionID: sessionID, resolution: .allowOnce())
        #expect(try BridgeCommandClient(socketURL: socketURL).send(resolution, timeout: 5) == .acknowledged)
        let reply = try readThroughResponse(from: helper)
        #expect(reply.count == 2)
        #expect(reply.first == .hello(BridgeHello()))
        guard case let .response(.claudeHookDirective(.permissionRequest(.allow(updatedInput, _)))) = reply.last else {
            Issue.record("Expected the recovered interaction to return an allow directive")
            return
        }
        if isQuestion {
            guard case let .object(input)? = updatedInput else {
                Issue.record("Expected updated question input")
                return
            }
            #expect(input["answers"] == .object(["Which environment?": .string("Staging")]))
        } else {
            #expect(updatedInput == toolInput)
        }

        // A reconnect after resolution must not resurrect the old card, even
        // if the app has not yet pushed its updated session snapshot.
        try writeAll(registration, to: resolvedObserver)
        let resolvedReplay = try readThroughResponse(from: resolvedObserver)
        #expect(!resolvedReplay.contains { envelope in
            if case .event(.permissionRequested) = envelope { return true }
            if case .event(.questionAsked) = envelope { return true }
            return false
        })
        let reconnect = try connectRawClient(to: socketURL)
        defer { close(reconnect) }
        try writeAll(registration, to: reconnect)
        #expect(try readThroughResponse(from: reconnect) == [
            .hello(BridgeHello()), .response(.acknowledged),
        ])
    }

    @Test(arguments: [false, true])
    func commandClientBoundsResponsePhase(afterSlowWrite: Bool) throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let listener = try listenRaw(at: socketURL)
        defer {
            close(listener)
            unlink(socketURL.path)
        }

        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { finished.signal() }
            var accepted: Int32 = -1
            let deadline = Date().addingTimeInterval(5)
            while accepted == -1, Date() < deadline {
                accepted = accept(listener, nil, nil)
                if accepted == -1 { usleep(1_000) }
            }
            guard accepted != -1 else {
                Issue.record("The fake server did not accept the command client")
                return
            }
            defer { close(accepted) }

            do {
                try disableSocketSigPipe(accepted)
                let flags = fcntl(accepted, F_GETFL)
                guard flags != -1, fcntl(accepted, F_SETFL, flags & ~O_NONBLOCK) != -1 else {
                    throw BridgeTransportError.systemCallFailed("fcntl", errno)
                }
                if afterSlowWrite {
                    // Consume most of the deadline before draining the large
                    // command, then leave the response read with little time.
                    usleep(750_000)
                }
                _ = try readThroughEnvelope(from: accepted) {
                    if case .command = $0 { return true }
                    return false
                }
                if afterSlowWrite {
                    usleep(1_500_000)
                } else {
                    // Non-response envelopes must not renew the read budget.
                    let greeting = try BridgeCodec.encodeLine(.hello(BridgeHello()))
                    for _ in 0..<25 {
                        do {
                            try writeAll(greeting, to: accepted)
                        } catch {
                            return // The timed-out client has closed its socket.
                        }
                        usleep(100_000)
                    }
                }
            } catch {
                Issue.record("Fake server failed: \(error)")
            }
        }
        defer {
            #expect(finished.wait(timeout: .now() + 6) == .success)
        }

        let command: BridgeCommand = afterSlowWrite
            ? .processClaudeHook(ClaudeHookPayload(
                cwd: "/tmp/worktree",
                hookEventName: .userPromptSubmit,
                sessionID: "slow-write-response",
                prompt: String(repeating: "x", count: 1_000_000)
            ))
            : .registerClient(role: .observer)
        let start = Date()
        do {
            _ = try BridgeCommandClient(socketURL: socketURL).send(command, timeout: 1)
            Issue.record("Expected the response phase to time out")
        } catch {
            guard case .responseTimedOut = error as? BridgeTransportError else {
                Issue.record("Expected responseTimedOut, got \(error)")
                return
            }
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 1.4, "send took \(elapsed) s against a 1 s timeout")
    }

    @Test
    func commandClientGivesUpOnAWriteTheServerNeverReads() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let listener = try listenRaw(at: socketURL)
        defer {
            close(listener)
            unlink(socketURL.path)
        }

        // A command far larger than the socket buffers, to a server that
        // accepts nothing and reads nothing.
        let command = BridgeCommand.processClaudeHook(
            ClaudeHookPayload(
                cwd: "/tmp/worktree",
                hookEventName: .userPromptSubmit,
                sessionID: "unread-session",
                prompt: String(repeating: "x", count: 1_000_000)
            )
        )

        let outcome = SendOutcome()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let start = Date()
            do {
                _ = try BridgeCommandClient(socketURL: socketURL).send(command, timeout: 1)
                outcome.record(nil, elapsed: Date().timeIntervalSince(start))
            } catch {
                outcome.record(error, elapsed: Date().timeIntervalSince(start))
            }
            finished.signal()
        }

        let gaveUp = finished.wait(timeout: .now() + 10) == .success
        if !gaveUp {
            // Release the stuck client so it does not spin after the test.
            let accepted = accept(listener, nil, nil)
            if accepted != -1 {
                close(accepted)
            }
            _ = finished.wait(timeout: .now() + 5)
        }

        #expect(gaveUp, "send kept writing long past its 1 second timeout")
        #expect(outcome.elapsed < 1.5, "send took \(outcome.elapsed) s against a 1 s timeout")
        guard case .requestTimedOut? = outcome.error as? BridgeTransportError else {
            Issue.record("Expected requestTimedOut, got \(String(describing: outcome.error))")
            return
        }
    }
}

/// Reads through the command acknowledgement with a bounded blocking read.
/// Registration acknowledges after catch-up, so it also acts as a barrier.
private func readThroughResponse(from fileDescriptor: Int32) throws -> [BridgeEnvelope] {
    try readThroughEnvelope(from: fileDescriptor) {
        if case .response = $0 { return true }
        return false
    }
}

private func readThroughEnvelope(
    from fileDescriptor: Int32,
    matching isComplete: (BridgeEnvelope) -> Bool
) throws -> [BridgeEnvelope] {
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    guard setsockopt(fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                     socklen_t(MemoryLayout<timeval>.size)) != -1 else {
        throw BridgeTransportError.systemCallFailed("setsockopt", errno)
    }
    var buffer = Data()
    var scanCursor = 0
    var envelopes: [BridgeEnvelope] = []
    var bytes = [UInt8](repeating: 0, count: 8_192)
    while true {
        let count = read(fileDescriptor, &bytes, bytes.count)
        guard count > 0 else {
            throw BridgeTransportError.systemCallFailed("read", errno)
        }
        buffer.append(bytes, count: count)
        let messages = try BridgeCodec.decodeLines(from: &buffer, scanCursor: &scanCursor)
        envelopes += messages
        if messages.contains(where: isComplete) {
            return envelopes
        }
    }
}

private actor ObservedEvents {
    private var events: [AgentEvent] = []

    func append(_ event: AgentEvent) {
        events.append(event)
    }

    func snapshot() -> [AgentEvent] {
        events
    }
}

private final class SendOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var storedError: Error?
    private var storedElapsed: TimeInterval = .infinity

    func record(_ error: Error?, elapsed: TimeInterval) {
        lock.withLock {
            storedError = error
            storedElapsed = elapsed
        }
    }

    var error: Error? {
        lock.withLock { storedError }
    }

    var elapsed: TimeInterval {
        lock.withLock { storedElapsed }
    }
}

private func connectRawClient(to socketURL: URL) throws -> Int32 {
    let fileDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fileDescriptor != -1 else {
        throw BridgeTransportError.systemCallFailed("socket", errno)
    }

    do {
        try disableSocketSigPipe(fileDescriptor)
        try withUnixSocketAddress(path: socketURL.path) { address, length in
            guard Darwin.connect(fileDescriptor, address, length) != -1 else {
                throw BridgeTransportError.systemCallFailed("connect", errno)
            }
        }
    } catch {
        close(fileDescriptor)
        throw error
    }

    return fileDescriptor
}

/// A listening socket that never accepts on its own. Non-blocking, so a
/// cleanup `accept` returns at once when nothing is waiting.
private func listenRaw(at socketURL: URL) throws -> Int32 {
    let fileDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fileDescriptor != -1 else {
        throw BridgeTransportError.systemCallFailed("socket", errno)
    }

    do {
        unlink(socketURL.path)
        try withUnixSocketAddress(path: socketURL.path) { address, length in
            guard bind(fileDescriptor, address, length) != -1 else {
                throw BridgeTransportError.systemCallFailed("bind", errno)
            }
        }
        guard listen(fileDescriptor, 4) != -1 else {
            throw BridgeTransportError.systemCallFailed("listen", errno)
        }
        try makeSocketNonBlocking(fileDescriptor)
    } catch {
        close(fileDescriptor)
        throw error
    }

    return fileDescriptor
}

/// Reads whatever is already waiting on the socket, without blocking.
private func drainEnvelopes(from fileDescriptor: Int32) throws -> [BridgeEnvelope] {
    try makeSocketNonBlocking(fileDescriptor)

    var buffer = Data()
    var scanCursor = 0
    var envelopes: [BridgeEnvelope] = []
    var localBuffer = [UInt8](repeating: 0, count: 8_192)

    while true {
        let bytesRead = read(fileDescriptor, &localBuffer, localBuffer.count)
        if bytesRead > 0 {
            buffer.append(localBuffer, count: bytesRead)
            envelopes += try BridgeCodec.decodeLines(from: &buffer, scanCursor: &scanCursor)
            continue
        }
        if bytesRead == -1 && (errno == EAGAIN || errno == EWOULDBLOCK) {
            return envelopes
        }
        if bytesRead == 0 {
            return envelopes
        }
        throw BridgeTransportError.systemCallFailed("read", errno)
    }
}
