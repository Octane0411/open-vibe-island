import Darwin
import Foundation
import Testing
@testable import OpenIslandCore

/// Pins the bridge against clients that stop reading (#777).
///
/// `BridgeServer` runs every client on one serial queue. It used to write
/// with `writeAll`, which retries until the peer reads, so one client that
/// stopped reading held the queue and no other hook got a reply. A hook
/// helper is such a client while it is still sending a command larger than
/// the socket buffer.
///
/// The server now keeps what a client's socket will not take and writes it
/// when the socket is writable again. A client more than `outputByteLimit`
/// behind is disconnected. Which clients receive events, and in what order,
/// is unchanged.
///
/// The tests bound their own socket reads, writes, and waits, so a server
/// that stops answering fails a test instead of hanging the run. The tests
/// run one at a time: several open dozens of sockets, and together they could
/// pass the default limit of 256 open files.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct BridgeSlowClientTests {
    // MARK: A client that stops reading

    @Test
    func stalledClientInTheMiddleOfACommandDoesNotBlockHooks() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        // Acts like a hook helper stopped partway through a large command: it
        // sends more than a socket buffer of an unfinished line and never
        // reads. Closed before the server stops, which releases a server
        // that is stuck writing to it.
        let stalled = try RawClient(connectingTo: socketURL)
        defer { stalled.close() }
        try stalled.write(
            Data(#"{"type":"command","command":{"type":"processClaudeHook","claudeHook":{"prompt":""#.utf8)
                + Data(repeating: UInt8(ascii: "x"), count: 16_384)
        )

        // Each prompt differs from the last, so every hook broadcasts a
        // metadata update several times the size of a socket buffer.
        for index in 0..<3 {
            try sendPrompt(to: socketURL, session: "stalled-helper", tag: "[hook-\(index)]", size: 20_000)
        }
    }

    @Test
    func stalledRegisteredObserverDoesNotBlockHooks() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let observer = try RawClient(connectingTo: socketURL)
        defer { observer.close() }
        try observer.send(.registerClient(role: .observer))
        _ = try observer.read(through: isResponse)
        // From here the observer reads nothing.

        for index in 0..<40 {
            try sendPrompt(to: socketURL, session: "stalled-observer", tag: "[hook-\(index)]", size: 20_000)
        }
    }

    @Test
    func helperInTheMiddleOfALargeCommandStillGetsItsReply() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let reference = try Recorder(connectingTo: socketURL)
        defer { reference.stop() }

        // The deadlock from the issue: a helper writes its whole command
        // before it reads, and the command is larger than a socket buffer.
        let helper = try RawClient(connectingTo: socketURL)
        defer { helper.close() }
        let command = try BridgeCodec.encodeLine(
            .command(promptCommand(session: "large-command", tag: "[large]", size: 200_000))
        )
        let half = command.count / 2
        try helper.write(command[..<half])

        for index in 0..<3 {
            try sendPrompt(to: socketURL, session: "other-session", tag: "[hook-\(index)]", size: 20_000)
        }

        try helper.write(command[half...])
        let received = try helper.read(through: isResponse)

        #expect(reference.wait(until: hasCompleted("[large]")))
        #expect(received.first == .hello(BridgeHello()))
        #expect(received.last == .response(.acknowledged))
        #expect(mismatch(agentEvents(in: received), reference.events) == nil)
    }

    @Test
    func clientThatReadsALittleThenStallsDoesNotBlockHooks() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let stalled = try RawClient(connectingTo: socketURL)
        defer { stalled.close() }
        for index in 0..<5 {
            try sendPrompt(to: socketURL, session: "partial-reader", tag: "[hook-\(index)]", size: 20_000)
        }

        // Everything the server has got into the socket so far. The socket is
        // full, so this cannot grow until the client reads.
        let deliveredBeforeReading = stalled.bytesRead + stalled.bytesWaiting()

        // Makes its socket writable again, with far less room than the
        // backlog needs, then reads nothing more.
        for _ in 0..<4 {
            _ = try stalled.readChunk(maxBytes: 2_048)
        }

        // Wait until the server has written more. No hook ran in between, and
        // a client with a backlog is only written to from its queue, so the
        // server is now writing from the queue. A server that waits there is
        // stuck, and the hooks below get no reply.
        #expect(eventually { stalled.bytesRead + stalled.bytesWaiting() > deliveredBeforeReading })

        for index in 0..<3 {
            try sendPrompt(to: socketURL, session: "partial-reader-after", tag: "[after-\(index)]")
        }
    }

    // MARK: Delivery is unchanged

    @Test
    func everyClientReceivesTheSameEventsInTheSameOrder() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let registered = try Recorder(connectingTo: socketURL)
        defer { registered.stop() }
        let registersHalfway = try Recorder(connectingTo: socketURL)
        defer { registersHalfway.stop() }
        let unregistered = try Recorder(connectingTo: socketURL)
        defer { unregistered.stop() }

        try registered.client.send(.registerClient(role: .observer))
        for index in 0..<30 {
            if index == 15 {
                try registersHalfway.client.send(.registerClient(role: .observer))
            }
            try sendPrompt(to: socketURL, session: "order-\(index % 2)", tag: "[hook-\(index)]", size: 2_000)
        }
        try sendPrompt(to: socketURL, session: "order-end", tag: "[end]")

        for recorder in [registered, registersHalfway, unregistered] {
            #expect(recorder.wait(until: hasCompleted("[end]")))
        }
        let expected = unregistered.events
        #expect(expected.count > 30)
        #expect(mismatch(registered.events, expected) == nil)
        #expect(mismatch(registersHalfway.events, expected) == nil)
    }

    @Test
    func largeEventArrivesIntact() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let reader = try Recorder(connectingTo: socketURL)
        defer { reader.stop() }

        // The event is far larger than a socket buffer, so the server writes
        // it in many pieces.
        try sendPrompt(to: socketURL, session: "large-event", tag: "[large]", size: 1_000_000)

        // Decoding megabytes of JSON in a debug build can take a while.
        #expect(reader.wait(timeout: 30, until: hasCompleted("[large]")))
        let prompt = promptText(tag: "[large]", size: 1_000_000)
        #expect(reader.events.contains { lastUserPrompt(in: $0) == prompt })
    }

    @Test
    func longBacklogOfSmallFramesArrivesIntact() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let reference = try Recorder(connectingTo: socketURL)
        defer { reference.stop() }
        let late = try RawClient(connectingTo: socketURL)
        defer { late.close() }

        // The late client reads nothing while several hundred frames queue
        // up for it, enough for the queue to compact itself as it drains.
        for index in 0..<200 {
            try sendPrompt(to: socketURL, session: "backlog-\(index % 3)", tag: "[hook-\(index)]", size: 500)
        }
        try sendPrompt(to: socketURL, session: "backlog-end", tag: "[end]")
        #expect(reference.wait(until: hasCompleted("[end]")))
        let expected = reference.events

        var received: [AgentEvent] = []
        while !hasCompleted("[end]")(received), let chunk = try late.readChunk() {
            received += agentEvents(in: chunk)
        }
        #expect(expected.count > 400)
        #expect(mismatch(received, expected) == nil)
    }

    // MARK: The output limit

    @Test
    func clientPastTheLimitIsDisconnectedAndOnlyThatClient() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, outputByteLimit: 256 * 1_024)
        try server.start()
        defer { server.stop() }

        let reader = try Recorder(connectingTo: socketURL)
        defer { reader.stop() }
        let stalled = try RawClient(connectingTo: socketURL)
        defer { stalled.close() }

        // A few small events fit in the stalled client's socket buffer. The
        // large ones that follow carry the session's first and latest
        // prompt, about 40 KB each, and add up to well over the limit.
        for index in 0..<3 {
            try sendPrompt(to: socketURL, session: "limit-small", tag: "[small-\(index)]")
        }
        for index in 0..<10 {
            let tag = "[large-\(index)]"
            try sendPrompt(to: socketURL, session: "limit-large", tag: tag, size: 20_000)
            // Let the reader catch up, so that only the stalled client can
            // fall past the limit.
            try #require(reader.wait(until: hasCompleted(tag)))
        }
        try sendPrompt(to: socketURL, session: "limit-end", tag: "[end]")

        #expect(reader.wait(until: hasCompleted("[end]")))
        #expect(!reader.hasEnded)
        let expected = reader.events

        // The stalled client gets what reached its socket before it was
        // dropped, then end of input. A read that times out instead means
        // the server never disconnected it.
        let leftover = agentEvents(in: try stalled.readToEnd())
        #expect(!leftover.isEmpty)
        #expect(leftover.count < expected.count)
        #expect(mismatch(leftover, expected, allowingPrefix: true) == nil)
    }

    @Test
    func readersAgreeOnOrderWhenApprovalOwnersAreDroppedAtTheLimit() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, outputByteLimit: 256 * 1_024)
        try server.start()
        defer { server.stop() }

        // Twelve readers and four clients to drop: in all but a few of the
        // orders the server can walk its clients in, some reader is served
        // before a dropped client and some reader after it.
        var readers: [Recorder] = []
        defer { readers.forEach { $0.stop() } }
        for _ in 0..<12 {
            readers.append(try Recorder(connectingTo: socketURL))
        }

        // Helpers that own a pending approval and never read. Removing one
        // makes the server broadcast that its approval is gone.
        var helpers: [RawClient] = []
        defer { helpers.forEach { $0.close() } }
        for index in 0..<4 {
            let helper = try RawClient(connectingTo: socketURL)
            helpers.append(helper)
            try helper.send(permissionCommand(session: "approval-\(index)"))
            #expect(readers[0].wait(until: { $0.contains(where: isPermissionRequest(for: "approval-\(index)")) }))
        }

        // One of these broadcasts takes the helpers past the limit. The
        // notices about their approvals must reach every reader after that
        // broadcast, not in the middle of it.
        for index in 0..<10 {
            let tag = "[large-\(index)]"
            try sendPrompt(to: socketURL, session: "order-limit", tag: tag, size: 20_000)
            for reader in readers {
                try #require(reader.wait(until: hasCompleted(tag)))
            }
        }
        try sendPrompt(to: socketURL, session: "order-end", tag: "[end]")

        #expect(readers[0].wait(until: hasCompleted("[end]")))
        let expected = readers[0].events
        for index in 0..<4 {
            #expect(expected.contains(where: isDisconnectNotice(for: "approval-\(index)")))
        }
        for (index, reader) in readers.enumerated() {
            #expect(reader.wait(until: hasCompleted("[end]")))
            #expect(!reader.hasEnded)
            #expect(mismatch(reader.events, expected) == nil, "reader \(index)")
        }
    }

    @Test
    func manyApprovalOwnersDroppedByOneBroadcastAreAllRemoved() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, outputByteLimit: 256 * 1_024)
        try server.start()
        defer { server.stop() }

        let reader = try Recorder(connectingTo: socketURL)
        defer { reader.stop() }

        // Every helper is sent the same bytes and reads none of them after
        // the greeting, so they all pass the limit in the same broadcast.
        let count = 64
        var helpers: [RawClient] = []
        defer { helpers.forEach { $0.close() } }
        for _ in 0..<count {
            let helper = try RawClient(connectingTo: socketURL)
            helpers.append(helper)
            // Waiting for the greeting lets the server accept this client
            // before the next one connects.
            _ = try helper.read(through: { $0 == .hello(BridgeHello()) })
        }
        for (index, helper) in helpers.enumerated() {
            try helper.send(permissionCommand(session: "approval-\(index)"))
        }
        #expect(reader.wait(until: { events in
            (0..<count).allSatisfy { index in events.contains(where: isPermissionRequest(for: "approval-\(index)")) }
        }))

        for index in 0..<10 {
            let tag = "[large-\(index)]"
            try sendPrompt(to: socketURL, session: "many-owners", tag: tag, size: 20_000)
            try #require(reader.wait(until: hasCompleted(tag)))
        }

        // Removing each one broadcasts a notice. The server must get through
        // all of them, however many there are, and end with only the reader.
        #expect(reader.wait(until: { events in
            (0..<count).allSatisfy { index in events.contains(where: isDisconnectNotice(for: "approval-\(index)")) }
        }))
        #expect(!reader.hasEnded)
        #expect(eventually { server.clientCountsForTests().connected == 1 })
    }

    /// A limit below zero counts as zero.
    @Test(arguments: [0, -1])
    func clientDroppedOutsideABroadcastIsRemovedAtOnce(limit: Int) throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, outputByteLimit: limit)
        try server.start()
        defer { server.stop() }

        // The client reads nothing. Each registration is acknowledged to it
        // alone, with no broadcast. Once its socket buffer is full, the next
        // acknowledgement is over the limit of zero.
        let client = try RawClient(connectingTo: socketURL)
        defer { client.close() }
        let registration = try BridgeCodec.encodeLine(.command(.registerClient(role: .observer)))
        var registrations = Data()
        for _ in 0..<1_000 {
            registrations.append(registration)
        }
        // The server may close the connection before this write is done.
        try? client.write(registrations)

        // End of input, with no broadcast to wait for. A read that times out
        // means the server kept the client.
        _ = try client.readToEnd()
        #expect(server.clientCountsForTests().connected == 0)
    }

    @Test
    func clientRemovedWhileItsOwnCommandIsHandledStaysRemoved() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, outputByteLimit: 64 * 1_024)
        try server.start()
        defer { server.stop() }

        // The client reads nothing, and its own command broadcasts an event
        // far past its limit. The server removes it while it is still
        // handling that command.
        let client = try RawClient(connectingTo: socketURL)
        defer { client.close() }
        try client.send(promptCommand(session: "own-removal", tag: "[own]", size: 200_000))
        _ = try client.readToEnd()

        // The read loop that was handling the command must not put the
        // client back.
        #expect(server.clientCountsForTests().connected == 0)
    }

    @Test
    func approvalOfAClientDroppedByItsOwnRequestIsReleased() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, outputByteLimit: 256 * 1_024)
        try server.start()
        defer { server.stop() }

        let reader = try Recorder(connectingTo: socketURL)
        defer { reader.stop() }

        // The helper reads nothing and is about 200 KB behind, within the
        // limit.
        let helper = try RawClient(connectingTo: socketURL)
        defer { helper.close() }
        for index in 0..<5 {
            let tag = "[hook-\(index)]"
            try sendPrompt(to: socketURL, session: "backlog", tag: tag, size: 20_000)
            // Let the reader catch up, so that only the helper is behind.
            try #require(reader.wait(until: hasCompleted(tag)))
        }
        #expect(eventually { server.clientCountsForTests().connected == 2 })

        // Its permission request starts a session whose first event is about
        // 100 KB. That fits for the reader and takes the helper past the
        // limit, so the helper is dropped before the request itself is
        // broadcast and before the server records it as the approval's owner.
        try helper.send(permissionCommand(session: "own-approval", promptSize: 50_000))

        #expect(reader.wait(until: { $0.contains(where: isPermissionRequest(for: "own-approval")) }))
        _ = try helper.readToEnd()

        // The approval must not be left waiting on a client that is gone.
        #expect(reader.wait(until: { $0.contains(where: isDisconnectNotice(for: "own-approval")) }))
        #expect(!reader.hasEnded)
        #expect(eventually { server.clientCountsForTests().connected == 1 })
    }

    @Test
    func slowReaderWithinTheLimitIsNotDisconnected() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, outputByteLimit: 4 * 1_024 * 1_024)
        try server.start()
        defer { server.stop() }

        let fast = try Recorder(connectingTo: socketURL)
        defer { fast.stop() }
        // Reads 8 KiB every 10 ms, so about 1 MB of events takes it more than
        // a second. It is always behind and always making progress.
        let slow = try Recorder(connectingTo: socketURL, chunkSize: 8_192, pause: 10_000)
        defer { slow.stop() }

        for index in 0..<25 {
            try sendPrompt(to: socketURL, session: "slow-reader", tag: "[hook-\(index)]", size: 20_000)
        }
        try sendPrompt(to: socketURL, session: "slow-reader-end", tag: "[end]")

        #expect(fast.wait(until: hasCompleted("[end]")))
        // The bound is far above the second or two this takes, because the
        // reader's many short sleeps stretch on a busy machine.
        #expect(slow.wait(timeout: 45, until: hasCompleted("[end]")))
        #expect(!slow.hasEnded)
        #expect(mismatch(slow.events, fast.events) == nil)
    }

    // MARK: A client that finishes sending

    @Test
    func clientThatFinishesSendingGetsItsReply() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let client = try RawClient(connectingTo: socketURL)
        defer { client.close() }
        try client.send(promptCommand(session: "half-closed", tag: "[only]"))
        client.finishSending()
        let received = try client.readToEnd()

        #expect(received.first == .hello(BridgeHello()))
        #expect(received.last == .response(.acknowledged))
        #expect(hasCompleted("[only]")(agentEvents(in: received)))

        try sendPrompt(to: socketURL, session: "after-half-close", tag: "[after]")
    }

    @Test
    func clientThatFinishesSendingWithABacklogGetsAllOfItThenItsReply() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, outputByteLimit: 4 * 1_024 * 1_024)
        try server.start()
        defer { server.stop() }

        let reference = try Recorder(connectingTo: socketURL)
        defer { reference.stop() }
        let client = try RawClient(connectingTo: socketURL)
        defer { client.close() }

        // The client reads nothing yet, so these queue up for it.
        for index in 0..<3 {
            try sendPrompt(to: socketURL, session: "other-session", tag: "[hook-\(index)]", size: 20_000)
        }

        // Its own command is handled while the backlog is still queued, so
        // the reply joins the end of the queue. Then it finishes sending.
        try client.send(promptCommand(session: "backlogged", tag: "[own]"))
        client.finishSending()
        let received = try client.readToEnd()

        #expect(reference.wait(until: hasCompleted("[own]")))
        #expect(received.first == .hello(BridgeHello()))
        #expect(received.last == .response(.acknowledged))
        #expect(mismatch(agentEvents(in: received), reference.events) == nil)

        try sendPrompt(to: socketURL, session: "after-half-close", tag: "[after]")
    }

    @Test
    func clientThatClosesWithABacklogIsRemoved() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let reference = try Recorder(connectingTo: socketURL)
        defer { reference.stop() }

        // A helper that owns a pending approval and never reads.
        let helper = try RawClient(connectingTo: socketURL)
        defer { helper.close() }
        try helper.send(permissionCommand(session: "approval"))
        #expect(reference.wait(until: { $0.contains(where: isPermissionRequest(for: "approval")) }))

        for index in 0..<3 {
            try sendPrompt(to: socketURL, session: "other-session", tag: "[hook-\(index)]", size: 20_000)
        }

        // With bytes still queued, the server cannot tell a closed client
        // from one that only finished sending until it writes again. It must
        // still notice, remove the client, and release its approval.
        helper.close()
        #expect(reference.wait(until: { $0.contains(where: isDisconnectNotice(for: "approval")) }))
    }

    @Test
    func stoppingTheServerClosesClientsThatStillHaveABacklog() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let backedUp = try RawClient(connectingTo: socketURL)
        defer { backedUp.close() }
        let closing = try RawClient(connectingTo: socketURL)
        defer { closing.close() }
        for index in 0..<3 {
            try sendPrompt(to: socketURL, session: "stop-backlog", tag: "[hook-\(index)]", size: 20_000)
        }
        closing.finishSending()
        try sendPrompt(to: socketURL, session: "stop-backlog", tag: "[after]", size: 20_000)

        // Both are still connected. The server has stopped reading from the
        // one that finished sending, so it costs nothing while it waits.
        #expect(eventually { server.clientCountsForTests() == (connected: 2, reading: 1) })

        server.stop()

        // Each read ends with end of input once the server has closed its
        // side. A read that times out means the descriptor was left open.
        _ = try backedUp.readToEnd()
        _ = try closing.readToEnd()
    }

    @Test
    func releasingTheServerWithoutStoppingItClosesItsClients() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        var server: BridgeServer? = BridgeServer(socketURL: socketURL)
        try server?.start()
        defer { server?.stop() }

        let client = try RawClient(connectingTo: socketURL)
        defer { client.close() }
        // The greeting shows the server has accepted the client.
        _ = try client.read(through: { $0 == .hello(BridgeHello()) })

        // The descriptor used to stay open when the server was already gone
        // by the time its read source was cancelled.
        server = nil
        _ = try client.readToEnd()
    }

    // MARK: A client that keeps reading

    @Test
    func helperWaitingOnAnApprovalIsNotDisturbedByBroadcasts() throws {
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL)
        try server.start()
        defer { server.stop() }

        let reference = try Recorder(connectingTo: socketURL)
        defer { reference.stop() }

        // A helper blocked on its permission reply. It reads the whole time,
        // so it must never be dropped.
        let waiting = Outcome<BridgeResponse?>()
        waiting.run {
            try BridgeCommandClient(socketURL: socketURL).send(permissionCommand(session: "approval"), timeout: 30)
        }
        #expect(reference.wait(until: { $0.contains(where: isPermissionRequest(for: "approval")) }))

        for index in 0..<100 {
            try sendPrompt(to: socketURL, session: "load-\(index % 2)", tag: "[hook-\(index)]", size: 50)
        }
        #expect(reference.wait(until: hasCompleted("[hook-99]")))
        #expect(reference.events.count >= 200)

        let resolved = try BridgeCommandClient(socketURL: socketURL).send(
            .resolvePermission(sessionID: "approval", resolution: .allowOnce()),
            timeout: ioTimeout
        )
        #expect(resolved == .acknowledged)

        guard case let .success(reply)? = waiting.wait(timeout: ioTimeout) else {
            Issue.record("the waiting helper did not receive its reply")
            return
        }
        guard case .claudeHookDirective? = reply else {
            Issue.record("expected a Claude directive, got \(String(describing: reply))")
            return
        }
    }

    // MARK: Randomized mix

    /// Twelve clients with behaviors drawn from the seed, under 150 hooks of
    /// random size. Whatever the interleaving: every hook is answered, a
    /// client that keeps reading sees the whole stream, and every other
    /// client sees a leading part of it with nothing missing, repeated, or
    /// out of order.
    @Test(arguments: [11, 23, 37, 41, 53] as [UInt64])
    func randomizedClientMixKeepsEveryStreamIntact(seed: UInt64) throws {
        var random = SplitMix64(seed: seed)
        let socketURL = BridgeSocketLocation.uniqueTestURL()
        let server = BridgeServer(socketURL: socketURL, outputByteLimit: 256 * 1_024)
        try server.start()
        defer { server.stop() }

        let reference = try Recorder(connectingTo: socketURL)
        defer { reference.stop() }

        let hookCount = 150
        var peers: [Peer] = []
        defer { peers.forEach { $0.close() } }
        for _ in 0..<12 {
            let behavior = try #require(Behavior.allCases.randomElement(using: &random))
            let actsAt = Int.random(in: 0..<hookCount, using: &random)
            peers.append(try Peer(behavior, actsAt: actsAt, connectingTo: socketURL))
        }
        let readers = [reference] + peers.filter(\.mustSeeEverything).compactMap(\.recorder)

        for index in 0..<hookCount {
            for peer in peers where peer.actsAt == index {
                try peer.act()
            }
            let tag = "[hook-\(index)]"
            try sendPrompt(
                to: socketURL,
                session: "random-\(Int.random(in: 0..<3, using: &random))",
                tag: tag,
                size: Int.random(in: 0...40_000, using: &random)
            )
            // Let the clients that must stay connected catch up before the
            // next hook. Otherwise a reader thread the scheduler held back
            // could fall past the limit and be dropped, which is correct
            // behavior but not what this test is about.
            for reader in readers {
                try #require(reader.wait(until: hasCompleted(tag)), "seed \(seed): a reader stalled at hook \(index)")
            }
        }
        try sendPrompt(to: socketURL, session: "random-end", tag: "[end]")

        #expect(reference.wait(until: hasCompleted("[end]")), "seed \(seed): the reference missed the end")
        #expect(!reference.hasEnded, "seed \(seed): the reference was disconnected")
        let expected = reference.events

        for (index, peer) in peers.enumerated() {
            let label = "seed \(seed), client \(index) (\(peer.behavior))"
            let received: [AgentEvent]
            if let recorder = peer.recorder {
                switch peer.behavior {
                case .reads, .registersLater:
                    #expect(recorder.wait(until: hasCompleted("[end]")), "\(label) missed the end")
                case .readsSlowly:
                    // Returns as soon as it has everything or was disconnected.
                    _ = recorder.wait(timeout: 20, until: hasCompleted("[end]"))
                case .finishesSending, .finishesSendingWhileBehind:
                    #expect(recorder.waitForEnd(timeout: 20), "\(label) was not disconnected")
                case .closes, .neverReads:
                    break
                }
                received = recorder.events
            } else {
                // A client that never read. It must have been dropped, so
                // reading it now ends instead of timing out.
                let leftover = try? peer.silent?.readToEnd()
                #expect(leftover != nil, "\(label) was not disconnected")
                received = agentEvents(in: leftover ?? [])
            }
            #expect(
                mismatch(received, expected, allowingPrefix: !peer.mustSeeEverything) == nil,
                "\(label)"
            )
        }
    }
}

// MARK: - Helpers

/// Longest any single read, write, or wait in this file may take, unless a
/// test asks for more. A passing test never waits this long, so the value
/// only has to be generous enough for a slow machine.
private let ioTimeout: TimeInterval = 10

/// A raw connection to the bridge. Reads and writes give up after
/// `ioTimeout` instead of blocking for good.
private final class RawClient: @unchecked Sendable {
    let fileDescriptor: Int32
    /// Bytes taken from the socket so far.
    private(set) var bytesRead = 0
    private var buffer = Data()
    private var scanCursor = 0
    private let closeLock = NSLock()
    private var isClosed = false

    init(connectingTo socketURL: URL) throws {
        fileDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fileDescriptor != -1 else {
            throw BridgeTransportError.systemCallFailed("socket", errno)
        }

        do {
            try disableSocketSigPipe(fileDescriptor)
            var timeout = timeval(tv_sec: Int(ioTimeout), tv_usec: 0)
            for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
                guard setsockopt(
                    fileDescriptor, SOL_SOCKET, option,
                    &timeout, socklen_t(MemoryLayout<timeval>.size)
                ) != -1 else {
                    throw BridgeTransportError.systemCallFailed("setsockopt", errno)
                }
            }
            try withUnixSocketAddress(path: socketURL.path) { address, length in
                guard Darwin.connect(fileDescriptor, address, length) != -1 else {
                    throw BridgeTransportError.systemCallFailed("connect", errno)
                }
            }
        } catch {
            Darwin.close(fileDescriptor)
            throw error
        }
    }

    func write(_ data: Data) throws {
        var remaining = data[...]
        while !remaining.isEmpty {
            let (written, code) = remaining.withUnsafeBytes { bytes -> (Int, Int32) in
                let written = Darwin.write(fileDescriptor, bytes.baseAddress, bytes.count)
                return (written, errno)
            }
            if written > 0 {
                remaining = remaining.dropFirst(written)
            } else if !(written == -1 && code == EINTR) {
                throw BridgeTransportError.systemCallFailed("write", code)
            }
        }
    }

    func send(_ command: BridgeCommand) throws {
        try write(BridgeCodec.encodeLine(.command(command)))
    }

    /// Closes the sending side only. The client can still read.
    func finishSending() {
        shutdown(fileDescriptor, SHUT_WR)
    }

    /// The envelopes completed by the next piece of input, or `nil` at end
    /// of input. Throws if nothing arrives within `ioTimeout`.
    func readChunk(maxBytes: Int = 65_536) throws -> [BridgeEnvelope]? {
        var bytes = [UInt8](repeating: 0, count: maxBytes)
        while true {
            let count = Darwin.read(fileDescriptor, &bytes, bytes.count)
            let code = errno
            if count > 0 {
                bytesRead += count
                buffer.append(bytes, count: count)
                return try BridgeCodec.decodeLines(from: &buffer, scanCursor: &scanCursor)
            }
            if count == 0 {
                return nil
            }
            if code != EINTR {
                throw BridgeTransportError.systemCallFailed("read", code)
            }
        }
    }

    /// Bytes the server has written that this client has not taken yet.
    func bytesWaiting() -> Int {
        var count: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fileDescriptor, SOL_SOCKET, SO_NREAD, &count, &length) != -1 else {
            return 0
        }
        return Int(count)
    }

    /// Reads until an envelope that `isLast` accepts has arrived. Returns
    /// everything read so far, which can include envelopes after that one.
    func read(through isLast: (BridgeEnvelope) -> Bool) throws -> [BridgeEnvelope] {
        var envelopes: [BridgeEnvelope] = []
        while true {
            guard let chunk = try readChunk() else {
                throw BridgeTransportError.notConnected
            }
            envelopes += chunk
            if chunk.contains(where: isLast) {
                return envelopes
            }
        }
    }

    /// Reads until the server closes the connection.
    func readToEnd() throws -> [BridgeEnvelope] {
        var envelopes: [BridgeEnvelope] = []
        while let chunk = try readChunk() {
            envelopes += chunk
        }
        return envelopes
    }

    func close() {
        closeLock.withLock {
            guard !isClosed else {
                return
            }
            isClosed = true
            Darwin.close(fileDescriptor)
        }
    }
}

/// Reads a client on its own thread, the way the app's observer does, and
/// records the events that arrive.
private final class Recorder: @unchecked Sendable {
    let client: RawClient
    private let lock = NSLock()
    private var recorded: [AgentEvent] = []
    private var ended = false
    private var stopped = false
    private let threadExited = DispatchSemaphore(value: 0)

    /// `chunkSize` and `pause` (microseconds between reads) make a slow reader.
    init(connectingTo socketURL: URL, chunkSize: Int = 65_536, pause: useconds_t = 0) throws {
        client = try RawClient(connectingTo: socketURL)
        Thread.detachNewThread { [self] in
            defer { threadExited.signal() }
            while true {
                do {
                    guard let envelopes = try client.readChunk(maxBytes: chunkSize) else {
                        break
                    }
                    let newEvents = agentEvents(in: envelopes)
                    lock.withLock { recorded += newEvents }
                } catch BridgeTransportError.systemCallFailed(_, EAGAIN) {
                    // Nothing arrived for `ioTimeout`. Keep waiting.
                    if lock.withLock({ stopped }) {
                        break
                    }
                } catch {
                    break
                }
                if pause > 0 {
                    usleep(pause)
                }
            }
            lock.withLock { ended = true }
        }
    }

    var events: [AgentEvent] {
        lock.withLock { recorded }
    }

    /// The connection was closed, or reading it failed.
    var hasEnded: Bool {
        lock.withLock { ended }
    }

    /// Waits until the recorded events satisfy `condition`. Gives up when
    /// the connection ends or `timeout` passes.
    func wait(timeout: TimeInterval = ioTimeout, until condition: ([AgentEvent]) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let (snapshot, isOver) = lock.withLock { (recorded, ended) }
            if condition(snapshot) {
                return true
            }
            if isOver || Date() >= deadline {
                return false
            }
            usleep(500)
        }
    }

    func waitForEnd(timeout: TimeInterval = ioTimeout) -> Bool {
        eventually(timeout: timeout) { hasEnded }
    }

    /// Stops reading and closes the connection. The descriptor is closed
    /// only after the reading thread has let go of it.
    func stop() {
        let alreadyStopped = lock.withLock { () -> Bool in
            defer { stopped = true }
            return stopped
        }
        guard !alreadyStopped else {
            return
        }
        shutdown(client.fileDescriptor, SHUT_RDWR)
        _ = threadExited.wait(timeout: .now() + ioTimeout + 1)
        client.close()
    }
}

/// Runs a blocking call on its own thread and hands back the result.
private final class Outcome<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, any Error>?
    private let finished = DispatchSemaphore(value: 0)

    func run(_ body: @escaping @Sendable () throws -> Value) {
        Thread.detachNewThread { [self] in
            let outcome = Result { try body() }
            lock.withLock { result = outcome }
            finished.signal()
        }
    }

    func wait(timeout: TimeInterval) -> Result<Value, any Error>? {
        guard finished.wait(timeout: .now() + timeout) == .success else {
            return nil
        }
        return lock.withLock { result }
    }
}

/// A small seeded generator, so a failing mix can be run again.
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

private enum Behavior: CaseIterable {
    case reads
    case readsSlowly
    case neverReads
    case registersLater
    case finishesSending
    /// Reads slowly, so it usually has bytes queued when it finishes sending.
    case finishesSendingWhileBehind
    case closes
}

/// One client of the randomized test.
private struct Peer {
    let behavior: Behavior
    /// The hook before which it registers, finishes sending, or closes.
    let actsAt: Int
    let recorder: Recorder?
    /// Set instead of `recorder` for a client that never reads.
    let silent: RawClient?

    init(_ behavior: Behavior, actsAt: Int, connectingTo socketURL: URL) throws {
        self.behavior = behavior
        self.actsAt = actsAt
        switch behavior {
        case .neverReads:
            recorder = nil
            silent = try RawClient(connectingTo: socketURL)
        case .readsSlowly, .finishesSendingWhileBehind:
            recorder = try Recorder(connectingTo: socketURL, chunkSize: 2_048, pause: 2_000)
            silent = nil
        default:
            recorder = try Recorder(connectingTo: socketURL)
            silent = nil
        }
    }

    /// It stays connected and reads at full speed, so it must receive every
    /// event. The others may be cut off and must hold a leading part.
    var mustSeeEverything: Bool {
        behavior == .reads || behavior == .registersLater
    }

    func act() throws {
        switch behavior {
        case .registersLater:
            try recorder?.client.send(.registerClient(role: .observer))
        case .finishesSending, .finishesSendingWhileBehind:
            recorder?.client.finishSending()
        case .closes:
            recorder?.stop()
        case .reads, .readsSlowly, .neverReads:
            break
        }
    }

    func close() {
        recorder?.stop()
        silent?.close()
    }
}

private func promptText(tag: String, size: Int) -> String {
    "\(tag) " + String(repeating: "p", count: size)
}

/// A Claude prompt hook. The session's metadata event carries the prompt in
/// full, so `size` sets how large the broadcast is. `tag` makes the prompt
/// unique, so every hook broadcasts, and marks the hook's last event.
private func promptCommand(session: String, tag: String, size: Int = 0) -> BridgeCommand {
    .processClaudeHook(
        ClaudeHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .userPromptSubmit,
            sessionID: session,
            transcriptPath: "/tmp/\(session).jsonl",
            prompt: promptText(tag: tag, size: size)
        )
    )
}

/// A Claude permission request. With `promptSize`, the session it starts
/// carries a prompt that large, so its first event is about twice that size.
private func permissionCommand(session: String, promptSize: Int? = nil) -> BridgeCommand {
    .processClaudeHook(
        ClaudeHookPayload(
            cwd: "/tmp/worktree",
            hookEventName: .permissionRequest,
            sessionID: session,
            toolName: "Bash",
            toolInput: .object(["command": .string("ls")]),
            toolUseID: "tool-use-1",
            prompt: promptSize.map { promptText(tag: "[request]", size: $0) }
        )
    )
}

/// Sends one prompt hook the way a hook helper does: it connects, writes its
/// whole command, then reads until its response. Expects the bridge to
/// answer within `ioTimeout` and throws when it does not, which ends the
/// test. Unlike `BridgeCommandClient`, its write gives up after `ioTimeout`
/// too, so a server that has stopped reading fails the test instead of
/// blocking it.
private func sendPrompt(
    to socketURL: URL,
    session: String,
    tag: String,
    size: Int = 0,
    sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let helper = try RawClient(connectingTo: socketURL)
    defer { helper.close() }
    try helper.send(promptCommand(session: session, tag: tag, size: size))
    let response = try helper.read(through: isResponse).last(where: isResponse)
    #expect(response == .response(.acknowledged), sourceLocation: sourceLocation)
}

private func agentEvents(in envelopes: [BridgeEnvelope]) -> [AgentEvent] {
    envelopes.compactMap { envelope in
        if case let .event(event) = envelope {
            return event
        }
        return nil
    }
}

private func isResponse(_ envelope: BridgeEnvelope) -> Bool {
    if case .response = envelope {
        return true
    }
    return false
}

/// True once the events include the last one broadcast for the prompt hook
/// tagged `tag`: its activity update, whose summary starts with the prompt.
private func hasCompleted(_ tag: String) -> ([AgentEvent]) -> Bool {
    { events in
        events.reversed().contains { event in
            if case let .activityUpdated(update) = event {
                return update.summary.contains(tag)
            }
            return false
        }
    }
}

private func isPermissionRequest(for session: String) -> (AgentEvent) -> Bool {
    { event in
        if case let .permissionRequested(request) = event {
            return request.sessionID == session
        }
        return false
    }
}

/// True for the event the server broadcasts when it removes a client that
/// owned the pending approval of `session`.
private func isDisconnectNotice(for session: String) -> (AgentEvent) -> Bool {
    { event in
        if case let .actionableStateResolved(resolved) = event {
            return resolved.sessionID == session && resolved.summary == "Hook process disconnected."
        }
        return false
    }
}

/// Polls `condition` until it holds or `timeout` passes.
private func eventually(timeout: TimeInterval = ioTimeout, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() >= deadline {
            return false
        }
        usleep(500)
    }
    return true
}

private func lastUserPrompt(in event: AgentEvent) -> String? {
    switch event {
    case let .sessionStarted(started):
        started.claudeMetadata?.lastUserPrompt
    case let .claudeSessionMetadataUpdated(update):
        update.claudeMetadata.lastUserPrompt
    default:
        nil
    }
}

/// `nil` when `actual` equals `expected`, or is a leading part of it when
/// `allowingPrefix` is set. Otherwise says where the two part. Returned as a
/// short string so a failure does not print megabytes of events.
private func mismatch(
    _ actual: [AgentEvent],
    _ expected: [AgentEvent],
    allowingPrefix: Bool = false
) -> String? {
    if actual.count > expected.count || (!allowingPrefix && actual.count != expected.count) {
        return "\(actual.count) events, expected \(allowingPrefix ? "at most " : "")\(expected.count)"
    }
    for (index, pair) in zip(actual, expected).enumerated() where pair.0 != pair.1 {
        return "event \(index) differs"
    }
    return nil
}
