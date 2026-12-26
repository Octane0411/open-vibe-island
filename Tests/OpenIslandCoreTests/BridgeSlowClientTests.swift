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
struct BridgeSlowClientTests {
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
